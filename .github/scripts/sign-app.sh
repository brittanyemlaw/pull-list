#!/bin/bash
set -euo pipefail

app=$1
shift
framework="$app/Contents/Frameworks/Sparkle.framework"
if [[ -d "$framework" ]]; then
  version="$framework/Versions/Current"
  codesign --force "$@" "$version/XPCServices/Installer.xpc"
  codesign --force "$@" --preserve-metadata=entitlements "$version/XPCServices/Downloader.xpc"
  codesign --force "$@" "$version/Autoupdate"
  codesign --force "$@" "$version/Updater.app"
  codesign --force "$@" "$framework"
fi
codesign --force "$@" "$app"
