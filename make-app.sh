#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
ROOT="$(pwd)"

GIT_INDEX="${GIT_CONFIG_COUNT:-0}"
export "GIT_CONFIG_KEY_$GIT_INDEX=safe.bareRepository"
export "GIT_CONFIG_VALUE_$GIT_INDEX=all"
export GIT_CONFIG_COUNT=$((GIT_INDEX + 1))

INSTALL=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    *) echo "unknown option: $arg" >&2; exit 1 ;;
  esac
done

if [[ -n "${PULL_LIST_BUILD_NUMBER:-}" && ! "$PULL_LIST_BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]]; then
  echo "PULL_LIST_BUILD_NUMBER must be a positive integer" >&2
  exit 1
fi

MODULES=()
LOCATIONS=()
if [ -f plugins.txt ]; then
  while read -r module location _; do
    [ -z "${module:-}" ] && continue
    case "$module" in \#*) continue ;; esac
    if [ -z "${location:-}" ]; then
      echo "plugins.txt: $module has no location" >&2
      exit 1
    fi
    MODULES+=("$module")
    LOCATIONS+=("$location")
  done < plugins.txt
fi

if [ "${#MODULES[@]}" -eq 0 ]; then
  PACKAGE="$ROOT"
  PRODUCT="PullList"
else
  PACKAGE="$ROOT/build/assembly"
  PRODUCT="PullListApp"
  mkdir -p "$PACKAGE/Sources/PullListApp"

  CORE_URL="$(git -C "$ROOT" remote get-url origin 2>/dev/null || true)"
  if [ -n "$CORE_URL" ]; then
    CORE_ID="$(basename "$CORE_URL" .git)"
    deps="        .package(url: \"$CORE_URL\", branch: \"main\"),"$'\n'
  else
    CORE_ID="$(basename "$ROOT")"
    deps="        .package(path: \"$ROOT\"),"$'\n'
  fi
  products="                .product(name: \"PullListCore\", package: \"$CORE_ID\"),"$'\n'
  imports=""
  calls=""
  for i in "${!MODULES[@]}"; do
    module="${MODULES[$i]}"
    location="${LOCATIONS[$i]}"
    case "$location" in
      http://*|https://*|git@*)
        deps+="        .package(url: \"$location\", branch: \"main\"),"$'\n'
        ;;
      *)
        location="${location/#\~/$HOME}"
        case "$location" in /*) ;; *) location="$ROOT/$location" ;; esac
        location="$(cd "$location" && pwd)"
        deps+="        .package(path: \"$location\"),"$'\n'
        ;;
    esac
    identity="$(basename "$location" .git)"
    products+="                .product(name: \"$module\", package: \"$identity\"),"$'\n'
    imports+="import $module"$'\n'
    calls+="$module.pullListPlugins() + "
  done

  cat > "$PACKAGE/Package.swift" <<MANIFEST
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PullListApp",
    platforms: [.macOS(.v14)],
    dependencies: [
$deps    ],
    targets: [
        .executableTarget(
            name: "PullListApp",
            dependencies: [
$products            ]
        ),
    ]
)
MANIFEST

  cat > "$PACKAGE/Sources/PullListApp/PullListApp.swift" <<SOURCE
import SwiftUI
import PullListCore
$imports
@main
struct PullListApp: App {
    @NSApplicationDelegateAdaptor(PullListAppDelegate.self) var delegate

    init() {
        AppState.shared.install(${calls}[])
    }

    var body: some Scene { PullListWindow() }
}
SOURCE
  echo "plugins: ${MODULES[*]}"

  if [ -n "$CORE_URL" ] && [ ! -e "$PACKAGE/Packages/$CORE_ID" ]; then
    swift package --package-path "$PACKAGE" resolve
    swift package --package-path "$PACKAGE" edit "$CORE_ID" --path "$ROOT"
  fi
fi

swift build -c release --package-path "$PACKAGE" --product "$PRODUCT"
BIN="$(swift build -c release --package-path "$PACKAGE" --show-bin-path)/$PRODUCT"

APP="build/Pull List.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN" "$APP/Contents/MacOS/PullList"
if [[ "$PRODUCT" == PullList ]]; then
  mkdir -p "$APP/Contents/Frameworks"
  ditto "$(dirname "$BIN")/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
  cp .build/artifacts/sparkle/Sparkle/LICENSE "$APP/Contents/Resources/Sparkle-LICENSE"
fi

ICONSET="build/PullList.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
for px in 16 32 128 256 512; do
  sips -z $px $px Icon/icon-1024.png --out "$ICONSET/icon_${px}x${px}.png" >/dev/null
  sips -z $((px * 2)) $((px * 2)) Icon/icon-1024.png --out "$ICONSET/icon_${px}x${px}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Pull List</string>
  <key>CFBundleDisplayName</key><string>Pull List</string>
  <key>CFBundleExecutable</key><string>PullList</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>com.emlawsoftware.pulllist</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

if [[ -n "${PULL_LIST_BUILD_NUMBER:-}" ]]; then
  plutil -replace CFBundleVersion -string "$PULL_LIST_BUILD_NUMBER" "$APP/Contents/Info.plist"
  plutil -replace CFBundleShortVersionString -string "$PULL_LIST_BUILD_NUMBER.0.0" "$APP/Contents/Info.plist"
fi

SIGN_IDENTITY="${PULL_LIST_SIGN_IDENTITY:-Pull List Local Signing}"
if ! security find-certificate -c "$SIGN_IDENTITY" >/dev/null 2>&1; then
  SIGN_IDENTITY=-
fi
bash .github/scripts/sign-app.sh "$APP" --sign "$SIGN_IDENTITY"

echo "built $(pwd)/$APP"

if [ "$INSTALL" = 1 ]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/Pull List.app"
  cp -R "$APP" "$HOME/Applications/Pull List.app"
  echo "installed to ~/Applications/Pull List.app"
fi
