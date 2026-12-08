#!/bin/sh
# One-time setup for automatic releases. Run it on a Mac that has the Developer ID certificate.
#
# It stores what GitHub needs to sign and notarize a release as encrypted secrets of this
# repository: the Developer ID certificate with its private key, and an App Store Connect API
# key for notarization. Nothing is written into the repository itself.
#
#   ./scripts/setup-ci-secrets.sh           do it
#   ./scripts/setup-ci-secrets.sh --check   only show which certificate would be exported
#
# The notarization key is an App Store Connect API key of the same team as the certificate
# (https://appstoreconnect.apple.com/access/integrations/api). In a terminal the script asks
# for it. Without one (for example when started from another program), pass it in:
#   NOTARY_ISSUER_ID=...  required
#   NOTARY_KEY_PATH=...   default: the first ~/.appstoreconnect/private_keys/AuthKey_*.p8
#   NOTARY_KEY_ID=...     default: taken from the file name
set -e
cd "$(dirname "$0")/.."

command -v gh >/dev/null || { echo "Install the GitHub CLI first: https://cli.github.com"; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Exports exactly one identity (the Developer ID one), not the whole keychain.
cat > "$WORK/export.swift" <<'EOF'
import Foundation
import Security

let query: [String: Any] = [
    kSecClass as String: kSecClassIdentity,
    kSecMatchLimit as String: kSecMatchLimitAll,
    kSecReturnRef as String: true,
]
var found: CFTypeRef?
guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess,
      let identities = found as? [SecIdentity] else {
    FileHandle.standardError.write("No signing identities in the keychain.\n".data(using: .utf8)!)
    exit(1)
}
func name(_ identity: SecIdentity) -> String {
    var certificate: SecCertificate?
    SecIdentityCopyCertificate(identity, &certificate)
    return certificate.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? ""
}
let matches = identities.filter { name($0).hasPrefix("Developer ID Application") }
guard matches.count == 1 else {
    let text = "Expected exactly one Developer ID Application certificate, found \(matches.count).\n"
    FileHandle.standardError.write(text.data(using: .utf8)!)
    exit(1)
}
print("Certificate: \(name(matches[0]))")
guard let output = ProcessInfo.processInfo.environment["P12_OUT"],
      let password = ProcessInfo.processInfo.environment["P12_PASSWORD"] else { exit(0) } // --check

var parameters = SecItemImportExportKeyParameters()
parameters.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
parameters.passphrase = Unmanaged.passUnretained(password as CFString as CFTypeRef)
var data: CFData?
let status = SecItemExport(matches[0], .formatPKCS12, [], &parameters, &data)
guard status == errSecSuccess, let data else {
    let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
    FileHandle.standardError.write("Export failed: \(reason)\n".data(using: .utf8)!)
    exit(1)
}
try (data as Data).write(to: URL(fileURLWithPath: output))
EOF

if [ "$1" = "--check" ]; then
	swift "$WORK/export.swift"
	exit 0
fi

# Asks on the keyboard when there is one; otherwise the value has to come from the environment.
ask() { # ask VARIABLE "question" "default"
	eval "current=\${$1:-}"
	if [ -z "$current" ] && [ -t 0 ]; then
		printf "     %s%s: " "$2" "${3:+ [$3]}"
		read -r current
	fi
	current=${current:-$3}
	[ -n "$current" ] || { echo "Missing $1. Set it in the environment or run this in a terminal."; exit 1; }
	eval "$1=\$current"
}

# The notarization key comes first: if it is wrong, nothing has been exported or stored yet.
echo "1/2  Notarization key (App Store Connect API key of the same team as the certificate)"
ask NOTARY_KEY_PATH "Path to the .p8 file" "$(ls "$HOME"/.appstoreconnect/private_keys/AuthKey_*.p8 2>/dev/null | head -1)"
[ -f "$NOTARY_KEY_PATH" ] || { echo "No such file: $NOTARY_KEY_PATH"; exit 1; }
ask NOTARY_KEY_ID "Key ID" "$(basename "$NOTARY_KEY_PATH" .p8 | sed 's/^AuthKey_//')"
ask NOTARY_ISSUER_ID "Issuer ID" ""
echo "     Checking the key with Apple..."
xcrun notarytool history --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" >/dev/null
echo "     Apple accepts it."

echo
echo "2/2  Developer ID certificate. macOS will ask for your login password to export it."
PASSWORD=$(openssl rand -hex 24)
P12_OUT="$WORK/cert.p12" P12_PASSWORD="$PASSWORD" swift "$WORK/export.swift"

base64 -i "$WORK/cert.p12" | gh secret set DEVELOPER_ID_P12
gh secret set DEVELOPER_ID_P12_PASSWORD --body "$PASSWORD"
gh secret set NOTARY_KEY < "$NOTARY_KEY_PATH"
gh secret set NOTARY_KEY_ID --body "$NOTARY_KEY_ID"
gh secret set NOTARY_ISSUER_ID --body "$NOTARY_ISSUER_ID"

echo
echo "Done. The next merge into main is built, signed, notarized and released on GitHub."
echo "To try it now: gh workflow run release.yml"
