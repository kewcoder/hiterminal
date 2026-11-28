#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
build="$PWD/build"
app="$build/Hit Workspace.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources/Terminal" "$build/module-cache"
arch="$(uname -m)"
target="$arch-apple-macos13.0"
xcrun clang -target "$target" -O2 -Wall -c Sources/PTY.c -o "$build/PTY.o"
xcrun swiftc -swift-version 5 -target "$target" -O -module-cache-path "$build/module-cache" \
  -import-objc-header Sources/PTY.h Sources/*.swift "$build/PTY.o" -framework AppKit -framework WebKit \
  -framework CoreServices -o "$app/MacOS/hit-workspace"
cp Resources/Info.plist "$app/Info.plist"
cp Resources/AppIcon.icns "$app/Resources/AppIcon.icns"
cp Terminal/* "$app/Resources/Terminal/"
codesign --force --sign - "$build/Hit Workspace.app"
codesign --verify --strict "$build/Hit Workspace.app"
echo "$build/Hit Workspace.app"
