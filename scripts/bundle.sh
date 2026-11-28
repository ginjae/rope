#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# --install also installs the app (see install_app); other arguments go to swift build.
INSTALL=0
for arg in "$@"; do
  shift
  if [[ "$arg" == --install ]]; then INSTALL=1; else set -- "$@" "$arg"; fi
done

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
SDK_FLAGS=(-Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$SDK_PATH")
export CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
BUILD_FLAGS=(--disable-sandbox --cache-path "$PWD/.build/cache" --config-path "$PWD/.build/config" --security-path "$PWD/.build/security")
swift build -c release "${BUILD_FLAGS[@]}" "$@" "${SDK_FLAGS[@]}"
BIN_PATH="$(swift build -c release "${BUILD_FLAGS[@]}" "$@" "${SDK_FLAGS[@]}" --show-bin-path)"
APP="build/Rope.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_PATH/Rope" "$APP/Contents/MacOS/Rope"
cp Info.plist "$APP/Contents/Info.plist"
cp LICENSE "$APP/Contents/Resources/"
cp Resources/ssh-askpass "$APP/Contents/Resources/ssh-askpass"
chmod +x "$APP/Contents/Resources/ssh-askpass"
swift scripts/make-icon.swift Resources/AppIcon.png "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
touch "$APP"
echo "Built $APP"

# Replace the installed app and leave only that copy registered with Launch Services. Another copy
# with the same bundle ID (the one in build/, a backup, a test copy, or a deleted one still registered)
# can otherwise be the one macOS opens files with, or whose document types it uses. The app goes in
# INSTALL_DIR, else where it's already installed (~/Applications if only there), else /Applications.
install_app() {
  local lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  local name dir dest id executable
  name="$(basename "$APP")"
  dir="${INSTALL_DIR:-/Applications}"
  if [[ -z "${INSTALL_DIR:-}" && ! -e "$dir/$name" && -e "$HOME/Applications/$name" ]]; then
    dir="$HOME/Applications"
  fi
  dest="$dir/$name"
  id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")"
  executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")"
  mkdir -p "$dir"
  rm -rf "$dest"
  cp -R "$APP" "$dest"
  "$lsregister" -dump Bundle | awk -v id="$id" -v keep="$dest" '
    function flush() { if (same && path != "" && path != keep) print path; same = 0; path = "" }
    /^-+$/ { flush() }
    /^identifier:/ { same = ($2 == id) }
    /^path:/ { sub(/^path:[ \t]+/, ""); sub(/ \(0x[0-9a-f]+\)$/, ""); path = $0 }
    END { flush() }' | sort -u | while IFS= read -r copy; do
    "$lsregister" -u "$copy"
    echo "Unregistered $copy"
  done
  "$lsregister" -f "$dest"
  echo "Installed $dest"
  if pgrep -qx "$executable"; then
    echo "note: ${name%.app} is still running the previous build. Quit and reopen it to use this one."
  fi
}

if ((INSTALL)); then
  install_app
fi
