import AppKit
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import ServiceManagement

// MARK: - Sleep blocking

/// While active, the Mac never sleeps: not when idle, not when the lid is closed.
/// The display is still free to turn off.
///
/// Two layers:
///  1. Basic, no password: power assertions plus the kernel's lid-close override.
///     macOS can still override this one, e.g. when a display is plugged in or
///     unplugged while the lid is closed.
///  2. Full block, admin password once: macOS's global sleep switch
///     (`pmset disablesleep`), which nothing overrides. Needs the rule at `rulePath`.
///     To remove it again: sudo rm /etc/sudoers.d/alwayson
final class SleepBlocker {
    static let rulePath = "/etc/sudoers.d/alwayson"

    private var assertions: [IOPMAssertionID] = []
    private var rootDomain: io_connect_t = 0
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var fullBlockFailed = false

    /// False if macOS refused the lid-close override on the last attempt.
    private(set) var lidOverrideOK = true

    /// True once the one-time admin rule is in place.
    var hasAdminRule: Bool { FileManager.default.fileExists(atPath: Self.rulePath) }

    /// True if the rule exists but macOS would not let us use it.
    var fullBlockBroken: Bool { hasAdminRule && fullBlockFailed }

    init() {
        // Moments when macOS is known to reset the lid-close override.
        let refresh: (Notification) -> Void = { [weak self] _ in self?.refresh() }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: refresh)
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: refresh)
    }

    func start() {
        guard timer == nil else { return }

        // Power assertions stop idle sleep. macOS drops them by itself if the app dies.
        hold(kIOPMAssertionTypePreventUserIdleSystemSleep)
        hold(kIOPMAssertionTypePreventSystemSleep)

        // Keep our timer punctual (no App Nap) while we are on duty.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Keeping the Mac awake")

        // The lid-close override is one kernel flag that the system power daemon also
        // writes to, and it clears the flag whenever its own reasons end. So we keep
        // putting it back, and re-check the full block while we are at it.
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        fullBlockFailed = false
        refresh()
    }

    func stop() {
        guard timer != nil else { return }
        timer?.invalidate()
        timer = nil
        assertions.forEach { IOPMAssertionRelease($0) }
        assertions.removeAll()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        _ = setLidSleep(disabled: false)
        lidOverrideOK = true
        setFullBlock(false)
    }

    /// Re-applies everything. Cheap when nothing has changed.
    func refresh() {
        guard timer != nil else { return }
        lidOverrideOK = setLidSleep(disabled: true)
        // With the full block on, macOS cannot even do its low-battery sleep and would
        // simply lose power. So below 5% on battery we step aside until it charges.
        setFullBlock(!batteryIsCritical())
    }

    // MARK: Basic layer

    private func hold(_ type: String) {
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "AlwaysOn: never sleep" as CFString, &id)
        if result == kIOReturnSuccess { assertions.append(id) }
    }

    /// Tells the kernel's power manager whether closing the lid should put the Mac to sleep.
    private func setLidSleep(disabled: Bool) -> Bool {
        if rootDomain == 0 {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
            guard service != 0 else { return false }
            defer { IOObjectRelease(service) }
            guard IOServiceOpen(service, mach_task_self_, 0, &rootDomain) == KERN_SUCCESS else {
                rootDomain = 0
                return false
            }
        }
        let setClamshellSleepState: UInt32 = 12 // kPMSetClamshellSleepState, IOKit/pwr_mgt/IOPMLibDefs.h
        var input: UInt64 = disabled ? 1 : 0
        var outputCount: UInt32 = 0
        let result = IOConnectCallScalarMethod(rootDomain, setClamshellSleepState, &input, 1, nil, &outputCount)
        if result != KERN_SUCCESS {
            IOServiceClose(rootDomain) // reconnect on the next attempt
            rootDomain = 0
        }
        return result == KERN_SUCCESS
    }

    // MARK: Full block

    /// Asks for the admin password once and installs a rule that allows exactly two
    /// commands without a password: `pmset -a disablesleep 0` and `... 1`.
    func installAdminRule() -> Bool {
        let rule = "#\(getuid()) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
        // Checked with visudo before it is put in place, so a bad rule can never break sudo.
        let shell = "t=$(/usr/bin/mktemp) && /usr/bin/printf '%s\\n' '\(rule)' > $t"
            + " && /usr/sbin/visudo -cf $t >/dev/null"
            + " && /usr/bin/install -m 0440 -o root -g wheel $t \(Self.rulePath)"
            + "; s=$?; /bin/rm -f $t; exit $s"
        let prompt = "Always On needs your password once so it can switch off sleep completely. "
            + "It adds a rule that lets it change that one macOS setting without asking again."
        let source = "do shell script \(quoted(shell)) with prompt \(quoted(prompt)) with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        fullBlockFailed = false
        refresh()
        return error == nil && hasAdminRule
    }

    private func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Flips macOS's global "sleep disabled" switch, if we are allowed to.
    private func setFullBlock(_ on: Bool) {
        guard hasAdminRule, !fullBlockFailed, sleepIsDisabled() != on else { return }
        let pmset = Process()
        pmset.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        pmset.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"]
        pmset.standardOutput = FileHandle.nullDevice
        pmset.standardError = FileHandle.nullDevice
        do {
            try pmset.run()
            pmset.waitUntilExit()
            fullBlockFailed = pmset.terminationStatus != 0
        } catch {
            fullBlockFailed = true
        }
    }

    private func sleepIsDisabled() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? Bool) ?? false
    }

    private func batteryIsCritical() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue(),
              providing as String == kIOPMBatteryPowerKey,
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return false }
        for source in sources {
            if let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
               let current = description[kIOPSCurrentCapacityKey] as? Int,
               let max = description[kIOPSMaxCapacityKey] as? Int, max > 0 {
                return current * 100 / max <= 5
            }
        }
        return false
    }
}

// MARK: - Menu bar

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let blocker = SleepBlocker()
    private var signalSources: [DispatchSourceSignal] = []

    /// Remembered across relaunches and reboots.
    private var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "enabled") }
        set { UserDefaults.standard.set(newValue, forKey: "enabled") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(clicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        // `kill`, logout and Ctrl-C should restore normal sleep too.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
        apply()
    }

    func applicationWillTerminate(_ notification: Notification) {
        blocker.stop()
    }

    /// Left click toggles. Right click (or Control-click) opens the small menu.
    @objc private func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
            return
        }
        enabled.toggle()
        apply()
        // Offer the full block the first time it is switched on, and never nag after that.
        if enabled && !blocker.hasAdminRule && !UserDefaults.standard.bool(forKey: "offeredFullBlock") {
            enableFullBlock()
        }
    }

    private func apply() {
        if enabled { blocker.start() } else { blocker.stop() }
        guard let button = statusItem.button else { return }
        button.image = NSImage(
            systemSymbolName: enabled ? "cup.and.saucer.fill" : "cup.and.saucer",
            accessibilityDescription: enabled ? "Always On: on" : "Always On: off")
        button.appearsDisabled = !enabled
        button.toolTip = enabled
            ? "Always On: this Mac will not sleep. Click to turn off."
            : "Always On is off: this Mac sleeps normally. Click to turn on."
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(disabledItem(enabled ? "Never Sleep: On" : "Never Sleep: Off"))
        if enabled && !blocker.lidOverrideOK {
            menu.addItem(disabledItem("⚠︎ macOS refused the lid-close override"))
        }
        if blocker.fullBlockBroken {
            menu.addItem(disabledItem("⚠︎ Full sleep block is not working"))
        }
        if !blocker.hasAdminRule {
            let setup = NSMenuItem(title: "Enable Full Sleep Block…", action: #selector(enableFullBlock), keyEquivalent: "")
            setup.target = self
            setup.toolTip = "Asks for your password once. Without it, macOS can still force sleep "
                + "when a display is plugged in or unplugged while the lid is closed."
            menu.addItem(setup)
        }
        menu.addItem(.separator())

        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Always On", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        // Attach the menu only for this one click so left click keeps toggling.
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func enableFullBlock() {
        UserDefaults.standard.set(true, forKey: "offeredFullBlock")
        NSApp.activate(ignoringOtherApps: true)
        _ = blocker.installAdminRule()
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "Couldn't change Launch at Login"
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
}

// MARK: - Entry point

// A second copy would fight the first one over the same switch.
if let bundleID = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
       .contains(where: { $0.processIdentifier != getpid() }) {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
app.run()
