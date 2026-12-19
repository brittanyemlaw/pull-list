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

assets=(build/Pull-List-arm64.zip build/Pull-List-arm64.zip.sha256)
if [[ -f build/appcast.xml ]]; then
  assets+=(build/appcast.xml)
elif [[ "$latest" == true && "$newest" != 0 ]]; then
  # Keep the stable feed URL working across manual-only releases.
  has_feed=$(gh release view "$newest" --json assets --jq 'any(.assets[]; .name == "appcast.xml")')
  if [[ "$has_feed" == true ]]; then
    gh release download "$newest" --pattern appcast.xml --dir build
    assets+=(build/appcast.xml)
  fi
fi
gh release create "$PULL_LIST_BUILD_NUMBER" --target "$GITHUB_SHA" \
  --title "Pull List $PULL_LIST_BUILD_NUMBER" --generate-notes --notes-file "$RUNNER_TEMP/notes" --latest="$latest" \
  "${assets[@]}"
