#!/bin/sh
# One-time setup for automatic releases. Run it on a Mac that has the Developer ID certificate.
#
# It stores what GitHub needs to sign and notarize a release as encrypted secrets of this
# repository: the Developer ID certificate with its private key, and an App Store Connect API
# key for notarization. Nothing is written into the repository itself.
#
#   ./scripts/setup-ci-secrets.sh           do it
#   ./scripts/setup-ci-secrets.sh --check   only show which certificate would be exported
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

echo "1/2  Developer ID certificate. macOS will ask for your login password to export it."
PASSWORD=$(openssl rand -hex 24)
P12_OUT="$WORK/cert.p12" P12_PASSWORD="$PASSWORD" swift "$WORK/export.swift"
base64 -i "$WORK/cert.p12" | gh secret set DEVELOPER_ID_P12
gh secret set DEVELOPER_ID_P12_PASSWORD --body "$PASSWORD"

echo
echo "2/2  Notarization key: an App Store Connect API key of the same team as the certificate."
echo "     Create one, or look up its IDs, at https://appstoreconnect.apple.com/access/integrations/api"
DEFAULT_KEY=$(ls "$HOME"/.appstoreconnect/private_keys/AuthKey_*.p8 2>/dev/null | head -1)
printf "     Path to the .p8 file [%s]: " "$DEFAULT_KEY"
read -r KEY
KEY=${KEY:-$DEFAULT_KEY}
[ -f "$KEY" ] || { echo "No such file: $KEY"; exit 1; }
DEFAULT_ID=$(basename "$KEY" .p8 | sed 's/^AuthKey_//')
printf "     Key ID [%s]: " "$DEFAULT_ID"
read -r KEY_ID
KEY_ID=${KEY_ID:-$DEFAULT_ID}
printf "     Issuer ID: "
read -r ISSUER_ID

echo "     Checking the key with Apple..."
xcrun notarytool history --key "$KEY" --key-id "$KEY_ID" --issuer "$ISSUER_ID" >/dev/null
gh secret set NOTARY_KEY < "$KEY"
gh secret set NOTARY_KEY_ID --body "$KEY_ID"
gh secret set NOTARY_ISSUER_ID --body "$ISSUER_ID"

echo
echo "Done. The next merge into main is built, signed, notarized and released on GitHub."
echo "To try it now: gh workflow run release.yml"
