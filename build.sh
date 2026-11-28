#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
build="$PWD/build"
app="$build/Hiterminal.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources/Terminal" "$build/module-cache"
arch="$(uname -m)"
target="$arch-apple-macos13.0"
xcrun clang -target "$target" -O2 -Wall -c Sources/PTY.c -o "$build/PTY.o"
xcrun swiftc -swift-version 5 -target "$target" -O -module-cache-path "$build/module-cache" \
  -import-objc-header Sources/PTY.h Sources/*.swift "$build/PTY.o" -framework AppKit -framework WebKit \
  -framework CoreServices -o "$app/MacOS/hiterminal"
cp Resources/Info.plist "$app/Info.plist"
# Lets the app find its source checkout and tell whether it is behind it (Hiterminal > Check for Updates).
/usr/libexec/PlistBuddy -c "Add :HiterminalSourceRoot string $PWD" "$app/Info.plist"
/usr/libexec/PlistBuddy -c "Add :HiterminalCommit string $(git rev-parse HEAD 2>/dev/null || echo unknown)" "$app/Info.plist"
cp Resources/AppIcon.icns "$app/Resources/AppIcon.icns"
cp Terminal/* "$app/Resources/Terminal/"
codesign --force --sign - "$build/Hiterminal.app"
codesign --verify --strict "$build/Hiterminal.app"
echo "$build/Hiterminal.app"
