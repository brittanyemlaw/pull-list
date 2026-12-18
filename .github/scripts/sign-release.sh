#!/bin/bash
set -euo pipefail

: "${DEVELOPER_ID_P12_BASE64:?Missing Developer ID certificate}"
: "${DEVELOPER_ID_PASSWORD:?Missing certificate password}"
: "${APPLE_ID:?Missing Apple ID}"
: "${APPLE_TEAM_ID:?Missing Apple team ID}"
: "${APPLE_APP_PASSWORD:?Missing app-specific password}"

cd build
app="Pull List.app"
archive="Pull-List-arm64.zip"
keychain="$RUNNER_TEMP/release.keychain-db"
certificate="$RUNNER_TEMP/developer-id.p12"
password=$(openssl rand -hex 32)
umask 077
security create-keychain -p "$password" "$keychain"
trap 'rm -f "$certificate"; security delete-keychain "$keychain"' EXIT
security unlock-keychain -p "$password" "$keychain"
printf '%s' "$DEVELOPER_ID_P12_BASE64" | base64 -D > "$certificate"
security import "$certificate" -k "$keychain" -P "$DEVELOPER_ID_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
identity=$(security find-identity -v -p codesigning "$keychain" |
  awk -v team="($APPLE_TEAM_ID)" '/"Developer ID Application: / && index($0, team) { print $2 }')
if [[ ! "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
  echo "Expected one valid Developer ID Application identity for the configured team" >&2
  exit 1
fi

codesign --force --keychain "$keychain" --sign "$identity" --options runtime --timestamp "$app"
codesign --verify --strict --verbose "$app"
ditto -c -k --keepParent "$app" "$RUNNER_TEMP/submission.zip"
xcrun notarytool submit "$RUNNER_TEMP/submission.zip" --wait --timeout 20m \
  --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD" \
  --output-format json | tee "$RUNNER_TEMP/notarization.json" | jq -e '.status == "Accepted"'
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose "$app"
ditto -c -k --keepParent "$app" "$archive"
shasum -a 256 "$archive" > "$archive.sha256"
