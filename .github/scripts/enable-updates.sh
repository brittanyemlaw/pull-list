#!/bin/bash
set -euo pipefail

plist="$1/Contents/Info.plist"
[[ "${PULL_LIST_BUILD_NUMBER:-}" =~ ^[1-9][0-9]*$ ]]
test "$(plutil -extract CFBundleVersion raw "$plist")" = "$PULL_LIST_BUILD_NUMBER"
test -d "$1/Contents/Frameworks/Sparkle.framework"
plutil -insert SUFeedURL -string 'https://github.com/brittanyemlaw/pull-list/releases/latest/download/appcast.xml' "$plist"
plutil -insert SUPublicEDKey -string 'f7glpLQ7FQhDJIcsyM66BxOyjcpM8ckH6nEDTO77j1o=' "$plist"
plutil -insert SUEnableAutomaticChecks -bool YES "$plist"
plutil -insert SUAutomaticallyUpdate -bool YES "$plist"
plutil -insert SUVerifyUpdateBeforeExtraction -bool YES "$plist"
plutil -insert SURequireSignedFeed -bool YES "$plist"
plutil -insert SURequireFeedBundleIdentifier -bool YES "$plist"
plutil -insert SUSignedFeedFailureExpirationInterval -integer 0 "$plist"
