#!/bin/bash
# Build a separate GUI test runner. Launch its bundle in a macOS login session.
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
output="$PWD/build/WindowChecks.app"
ditto "build/Hit Workspace.app" "$output"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.ari.ClaudeWorkspace.WindowTests' "$output/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName Window Checks' "$output/Contents/Info.plist"
sources=()
for source in Sources/*.swift; do
  if [[ "$source" != Sources/main.swift ]]; then sources+=("$source"); fi
done
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" -module-cache-path build/module-cache \
  -import-objc-header Sources/PTY.h -framework AppKit -framework WebKit -framework CoreServices \
  "${sources[@]}" Tests/WindowChecks.swift build/PTY.o -o "$output/Contents/MacOS/hit-workspace"
codesign -fs - "$output"
echo "$output"
