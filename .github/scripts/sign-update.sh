#!/bin/bash
set -euo pipefail

: "${SPARKLE_PRIVATE_KEY:?Missing Sparkle signing key}"
tools=.build/artifacts/sparkle/Sparkle/bin
url="https://github.com/$GITHUB_REPOSITORY/releases/download/$PULL_LIST_BUILD_NUMBER/"
zip=Pull-List-arm64.zip
feed=build/appcast.xml
archives=$(mktemp -d)
trap 'rm -f "$archives/$zip" "$archives/appcast.xml"; rmdir "$archives"' EXIT
cp "build/$zip" "$archives/"
"$tools/generate_appcast" --ed-key-file - --download-url-prefix "$url" -o "$archives/appcast.xml" "$archives" <<< "$SPARKLE_PRIVATE_KEY"

# generate_appcast can warn but still write a feed when the embedded key doesn't match.
signature=$(xmllint --xpath "string(/rss/channel/item/enclosure[@url='$url$zip']/@*[local-name()='edSignature'])" "$archives/appcast.xml")
test -n "$signature" || { echo "Missing signed enclosure for $url$zip" >&2; exit 1; }
"$tools/sign_update" --ed-key-file - --verify "build/$zip" "$signature" <<< "$SPARKLE_PRIVATE_KEY"
"$tools/sign_update" --ed-key-file - --verify "$archives/appcast.xml" <<< "$SPARKLE_PRIVATE_KEY"
mv "$archives/appcast.xml" "$feed"
