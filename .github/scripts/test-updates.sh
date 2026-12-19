#!/bin/bash
set -euo pipefail

# Exercise a packaged build with a throwaway key, without publishing anything.
root=$PWD
scripts="$root/.github/scripts"
tmp=$(mktemp -d)
trap 'rm -r "$tmp"' EXIT
cd "$tmp"
ln -s "$root/.build" .build
mkdir build
app="build/Pull List.app"
plist="$app/Contents/Info.plist"
ditto "$root/$app" "$app"
codesign --verify --deep --strict "$app"
if plutil -extract SUFeedURL raw "$plist" >/dev/null 2>&1; then
  echo "Unexpected updater in a manual build" >&2
  exit 1
fi
export PULL_LIST_BUILD_NUMBER=10 GITHUB_REPOSITORY=example/test GITHUB_SHA=test RUNNER_TEMP="$tmp"
plutil -replace CFBundleVersion -string 10 "$plist"
plutil -replace CFBundleShortVersionString -string 10.0.0 "$plist"
if [[ "${1:-}" == --menu ]]; then
  plutil -replace CFBundleIdentifier -string "com.emlawsoftware.pulllist.test-$(uuidgen)" "$plist"
  ditto "$app" manual.app
  codesign --force --sign - manual.app
fi
if PULL_LIST_BUILD_NUMBER=9 bash "$scripts/enable-updates.sh" "$app"; then
  echo "Accepted a mismatched build number" >&2
  exit 1
fi
bash "$scripts/enable-updates.sh" "$app"
keys=$(swift -e 'import CryptoKit
let key = Curve25519.Signing.PrivateKey()
print(key.rawRepresentation.base64EncodedString(), key.publicKey.rawRepresentation.base64EncodedString())')
export SPARKLE_PRIVATE_KEY="${keys% *}"
plutil -replace SUPublicEDKey -string "${keys#* }" "$plist"
bash "$scripts/sign-app.sh" "$app" --sign -
zip=build/Pull-List-arm64.zip
ditto -c -k --keepParent "$app" "$zip"
if SPARKLE_PRIVATE_KEY=$(openssl rand -base64 32) bash "$scripts/sign-update.sh" > mismatch.log 2>&1; then
  echo "Accepted a mismatched signing key" >&2
  exit 1
fi
test ! -e build/appcast.xml
bash "$scripts/sign-update.sh"
feed=build/appcast.xml
test "$(xmllint --xpath 'string(//item/*[local-name()="version"])' "$feed")" = 10
test "$(xmllint --xpath 'string(//item/*[local-name()="minimumSystemVersion"])' "$feed")" = 14.0
signature=$(xmllint --xpath 'string(//enclosure/@*[local-name()="edSignature"])' "$feed")
if [[ "${1:-}" == --menu ]]; then
  clang -dynamiclib -fobjc-arc -framework Cocoa -F "$app/Contents/Frameworks" -framework Sparkle \
    -Wl,-rpath,@executable_path/../Frameworks "$scripts/update-menu.m" -o menu.dylib
  python3 "$scripts/test-update-menu.py" "$app" "$feed"
fi
printf x >> "$zip"
if .build/artifacts/sparkle/Sparkle/bin/sign_update --ed-key-file - --verify "$zip" "$signature" \
    <<< "$SPARKLE_PRIVATE_KEY" > tamper.log 2>&1; then
  echo "Accepted an altered download" >&2
  exit 1
fi

git() { printf '%s\n' "refs/tags/11"; }
gh() {
  case "$1 $2" in
    "api --paginate") printf '9\n11\n' ;;
    "release view") test "$3" = 11; test -f previous.xml && echo true || echo false ;;
    "release download") test "$3" = 11; cp previous.xml "$7" ;;
    "release create") echo "$*" > published ;;
    "release upload") test -f published; echo "$*" > uploaded; cp "$4" previous.xml ;;
    *) exit 1 ;;
  esac
}
publish() ( source "$scripts/publish-release.sh" )
if PULL_LIST_BUILD_NUMBER=11 publish > duplicate.log 2>&1; then
  echo "Replaced an existing tag" >&2
  exit 1
fi
grep -q 'already exists' duplicate.log
echo '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item><sparkle:version>9</sparkle:version></item></channel></rss>' > previous.xml
publish
grep -q -- 'release create 10 .*--latest=false.*build/appcast.xml' published
grep -qx 'release upload 11 build/appcast.xml --clobber' uploaded
cmp previous.xml "$feed"
rm uploaded
PULL_LIST_BUILD_NUMBER=8 publish
grep -q -- '--latest=false' published
test ! -e uploaded
rm "$feed"
PULL_LIST_BUILD_NUMBER=12 publish
grep -q -- '--latest=true.*build/appcast.xml' published
cmp previous.xml "$feed"
echo "Verified signed updates, tamper rejection, release ordering and feed carry-forward."
