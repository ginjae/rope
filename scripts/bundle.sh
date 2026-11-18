#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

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
cp Resources/ssh-askpass "$APP/Contents/Resources/ssh-askpass"
chmod +x "$APP/Contents/Resources/ssh-askpass"
swift scripts/make-icon.swift Resources/AppIcon.png "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
touch "$APP"
echo "Built $APP"
