#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
mkdir -p build/module-cache "$temp/alpha" "$temp/beta" "$temp/gamma"
xcrun swiftc -swift-version 5 -module-cache-path build/module-cache Sources/Git.swift Sources/FileDraft.swift Sources/FileListing.swift Sources/ClaudeHistory.swift Sources/WorktreePlan.swift Sources/Yerd.swift Sources/WorktreeEnvironment.swift Sources/Updater.swift Sources/MarkdownHTML.swift Sources/Cloudflare.swift Sources/SyntaxHighlight.swift Sources/TerminalText.swift Tests/CoreChecks.swift -o "$temp/core"
"$temp/core"
osascript -l JavaScript Tests/links.js 2>&1
xcrun clang -Wall Sources/PTY.c Tests/pty.c -o "$temp/pty"
cat > "$temp/claude-fixture" <<'FIXTURE'
#!/bin/sh
test -t 0 && test -t 1 || exit 99
test -z "${NO_COLOR+x}" && test "$TERM" = xterm-256color && test "$COLORTERM" = truecolor || exit 98
case ":$PATH:" in *":$HOME/Library/Application Support/io.yerd.Yerd/bin:"*) ;; *) exit 97 ;; esac
IFS= read -r word
printf '%s|%s|%s|%s\n' "$(basename "$PWD")" "$*" "$word" "$(stty size)"
exit 7
FIXTURE
chmod 755 "$temp/claude-fixture"
NO_COLOR=1 "$temp/pty" "$temp/claude-fixture" "$temp/alpha" "$temp/beta" "$temp/gamma"
