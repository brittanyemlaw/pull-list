#!/bin/bash
set -euo pipefail

tags=$(git ls-remote --refs --tags origin)
if grep -q "refs/tags/$PULL_LIST_BUILD_NUMBER$" <<< "$tags"; then
  echo "::error::Tag $PULL_LIST_BUILD_NUMBER already exists. Refusing to replace an existing build."
  exit 1
fi
# A delayed run or a rerun must not move Latest back to an older build.
newest=$(gh api --paginate "repos/$GITHUB_REPOSITORY/releases" \
  --jq '.[] | select(.draft == false and .prerelease == false) | .tag_name' |
  awk '/^[0-9]+$/ && $1+0 > n { n=$1+0 } END { print n+0 }')
latest=true
if (( newest > PULL_LIST_BUILD_NUMBER )); then latest=false; fi

download_feed() {
  has_feed=$(gh release view "$newest" --json assets --jq 'any(.assets[]; .name == "appcast.xml")')
  if [[ "$has_feed" == true ]]; then
    gh release download "$newest" --pattern appcast.xml --output "$1" --clobber
  fi
}

assets=(build/Pull-List-arm64.zip build/Pull-List-arm64.zip.sha256)
promote=false
if [[ -f build/appcast.xml ]]; then
  assets+=(build/appcast.xml)
  if [[ "$latest" == false ]]; then
    # Latest may be a manual release carrying an older signed build.
    download_feed build/previous.xml
    version=0
    if [[ "$has_feed" == true ]]; then
      version=$(xmllint --xpath 'string(/rss/channel/item/*[local-name()="version"])' build/previous.xml)
      [[ "$version" =~ ^[0-9]+$ ]] || { echo "::error::Invalid appcast build number: $version"; exit 1; }
    fi
    if (( version < PULL_LIST_BUILD_NUMBER )); then promote=true; fi
  fi
elif [[ "$latest" == true && "$newest" != 0 ]]; then
  download_feed build/appcast.xml
  if [[ "$has_feed" == true ]]; then assets+=(build/appcast.xml); fi
fi
gh release create "$PULL_LIST_BUILD_NUMBER" --target "$GITHUB_SHA" \
  --title "Pull List $PULL_LIST_BUILD_NUMBER" --generate-notes --notes-file "$RUNNER_TEMP/notes" --latest="$latest" \
  "${assets[@]}"
if [[ "$promote" == true ]]; then
  gh release upload "$newest" build/appcast.xml --clobber
fi
