# Hiterminal

A macOS workspace for Git repositories and worktrees. Run Claude Code or shell sessions in tabs and split panes, edit local files, and inspect working changes from one window.

[Landing page and visual usage guide](https://hit-workspace.lucentpigeon4.chatgpt.site) (private preview)

## Build from source

Hiterminal is distributed as source code for developers. Building locally requires macOS 13 or later.

Install the Xcode Command Line Tools if needed:

```sh
xcode-select --install
```

Then clone, build, and open the app:

```sh
git clone https://github.com/kewcoder/hiterminal.git
cd hiterminal
./build.sh
open "build/Hiterminal.app"
```

The build targets the architecture of the Mac running the script and signs the app locally. You can drag the resulting app from `build` to **Applications**.

The local shell is available immediately. To use a Claude Code tab, install Claude Code separately and sign in. If Hiterminal cannot find the CLI, click **Choose executable…** in the terminal pane.

## Work with projects

Click **+** in the **Projects** sidebar and choose a Git repository or worktree folder. Click an entry to switch projects. Right-click an existing entry and choose **Open in New Window**, or use **File → Open Project in New Window…** to choose a folder. A separate window has its own terminal sessions. Use the toolbar sidebar button to show or hide **Projects**. To remove a sidebar entry, right-click it and choose **Remove from Projects**. Reopen the folder with **+** to add it back and resume its live sessions while the app is open.

Use **CLI**, **Diff**, and **Files** in the left toolbar to switch views. The selected tab is highlighted. Terminals keep running while Files or Diff is open and while you switch worktrees. Quitting the app ends its terminal processes. On restart, the app restores the last project, view, and file selection, and reopens each worktree's Claude Code tabs with their conversations (see [Continue Claude Code chats](#continue-claude-code-chats)). Shell tabs start fresh.

## Use the CLI view

A new worktree starts with a Claude Code tab. Click **+** in the terminal tab bar to add another Claude Code tab, or click the terminal icon to add a shell. Drag either control to a pane edge to create a split. Drag a tab or a pane's dotted handle to a highlighted edge to move the session. Drop it on the tab bar to reorder tabs or turn a pane into its own tab. Press **Esc** to cancel a drag. The active tab has an accent outline. Right-click a Claude Code or shell tab and choose **Rename Tab…** to change its label for the current session.

Click a pane to focus it and show its **Active** indicator. Right-click a tab and choose **Close Tab**, or right-click a split pane’s dotted handle and choose **Close Pane**. Use separate shells for dev servers, tests, and Git commands. After Claude exits, its scrollback stays visible and **Restart Claude** starts it again in the same conversation.

## Browse and edit Files

Search by name or relative path, including hidden and Git-ignored files such as `.env`. Click a file to open it beside the file list. The document-plus button opens or creates a file at a relative path whose parent directory exists.

The editor supports UTF-8 text files smaller than 8 MiB and preserves file permissions, BOMs, and line endings when saving. If the file changes on disk while you have edits, **Compare** shows the disk and draft versions. **Reload** asks before discarding the draft. Drafts stay in memory. Binary files and symbolic links display a status when opened.

## Inspect Working Changes

**Diff** shows staged and unstaged changes relative to HEAD, plus untracked files that Git does not ignore. Use the file picker to jump within the patch or the refresh button to reload it. The view also updates when the filesystem changes or the window becomes active. Large patches have display limits. Review pull requests on GitHub.

## Continue Claude Code chats

Each Claude Code tab runs its own conversation. Hiterminal starts it with `claude --session-id`, remembers the tabs of every worktree, and after you quit and reopen the app it resumes them with `claude --resume`. A tab you close is not reopened, but its conversation stays in the history.

Click the clock button in the terminal tab bar, or choose **Terminal → Claude Chat History…** (⌘Y), to list the worktree's past conversations, newest first. The list reads the transcripts Claude Code keeps in `~/.claude/projects/` (or `$CLAUDE_CONFIG_DIR/projects/`) and names each conversation by its `/rename` title, its generated title, or its first prompt. Choose one to resume it in a new tab; an open conversation is checked and choosing it switches to its tab.

A window opened with **Open in New Window** starts fresh Claude tabs and does not save them. Running `/clear` or `/resume` inside a tab starts or switches to another conversation; the tab still reopens the conversation it started with, and the others stay in the history.

## Give each worktree its own environment

Several agents can work in worktrees of the same repository and test the app side by side. Each worktree gets its own domain, `.env` values and processes; the database stays shared unless you choose otherwise. Hiterminal drives [Yerd](https://yerd.app) through its command line for local DNS, HTTPS and PHP, so install Yerd and run `sudo yerd elevate` once.

Add `hiterminal.toml` to the root of the repository's main checkout. It does not need to be committed: every worktree reads it from the main checkout.

```toml
[worktree]
domain = "app-{worktree}"                 # a worktree named feat-a is served at app-feat-a.test
copy = [".env"]                           # copied from the main checkout when missing
clone = ["vendor", "node_modules"]        # APFS clones, so they take no extra disk until changed
setup = ["php artisan config:clear"]      # runs in a visible tab after setup
idle_minutes = 30                         # processes of a worktree you left stop after this long

[worktree.env.".env"]
APP_URL = "https://{domain}.test"
SESSION_DOMAIN = ".{domain}.test"
REDIS_CACHE_PREFIX = "{worktree}:cache:"
REDIS_QUEUE_PREFIX = "{worktree}:queue:"

[worktree.database]                      # optional: offers "Own database" at setup
name = "app_{worktree_}"
create = "mysql -uroot -e 'CREATE DATABASE IF NOT EXISTS {database}'"
setup = "php artisan migrate --seed"
drop = "mysql -uroot -e 'DROP DATABASE IF EXISTS {database}'"
env = { ".env" = { DB_DATABASE = "{database}" } }

[site.app]
path = "public"
php = "8.4"
domains = ["*.{domain}"]

[process.queue]
run = "php artisan queue:work"

[process.vite]
run = "npm run dev -- --host 127.0.0.1 --port {port} --strictPort"
proxy = "{domain}-vite"                   # https://app-feat-a-vite.test
health = "/"
env = { NODE_ENV = "development" }
depends_on = ["queue"]
```

Templates fill `{worktree}` (the worktree folder as a DNS-safe name), `{worktree_}` (with underscores), `{domain}`, `{database}`, `{port}` (a free port for the process, or its fixed `port`) and `{port:name}`.

Open a linked worktree, choose **Sites** in the toolbar (⌘3), and click **Set Up Environment**. Hiterminal copies and clones the listed files, writes the `.env` values, links the Yerd sites and proxies, runs the setup commands in a visible tab, and starts the processes in their own tabs. It restarts a process that crashes, with a growing delay, checks `health` over HTTP, and stops the processes of a worktree you have not opened for `idle_minutes`; opening the worktree starts them again. Right-click a process to start, stop or restart it, show its log, or paste its recent output into the Claude Code tab.

**Sites** also lists every Yerd site with its URL, what it serves, and whether its upstream answers. **Remove Environment** unlinks the worktree's sites and proxies, stops its processes and drops its own database; the files in the worktree stay. When a worktree is deleted outside Hiterminal, its sites are unlinked the next time the app starts. The main checkout is never changed: it keeps its own Yerd setup.

The MCP server also offers `environment_status`, `read_process_log` and `restart_process`, so Claude Code can find its worktree's URLs and read a failing worker's output itself.

## Connect Claude Code to Chrome

Hiterminal starts Claude Code with `--chrome`. Run `/chrome` in the session to connect the official extension in your external Chrome browser. Claude Code handles sign-in and approvals. [Claude in Chrome documentation](https://code.claude.com/docs/en/chrome)

## Keyboard shortcuts

| Action | Shortcut |
| --- | --- |
| Open a project or worktree | ⌘O |
| New Claude Code tab | ⌘T |
| New shell tab | ⌥⌘T |
| Split right with a shell | ⌘D |
| Split below with a shell | ⇧⌘D |
| Close the active terminal | ⌘W |
| Toggle Diff | ⌘1 |
| Toggle Files | ⌘2 |
| Toggle Sites | ⌘3 |
| Claude chat history | ⌘Y |
| Save the current file | ⌘S |

## Use Hiterminal tools from Claude Code

Build and open the current Hiterminal app. From the Git worktree where you use Claude Code, register the local MCP server:

```sh
claude mcp add --scope local --transport stdio hiterminal -- \
  "/Applications/Hiterminal.app/Contents/MacOS/hiterminal" mcp
```

For a build you launch from the source tree, substitute the absolute path to that app's executable. Start a new Claude Code session, check `/mcp`, then try “Run `npm run dev` in a visible Hiterminal terminal.”

| Tool | Behavior |
| --- | --- |
| `run_in_terminal` | Starts a command in a visible shell tab at the worktree root and returns a terminal ID immediately. |
| `list_terminals` | Lists open command terminals created by MCP in the same worktree, with status and any exit code. |
| `read_terminal` | Reads recent output from a command terminal by ID, up to 500 lines and a 64 KiB retained transcript. |
| `environment_status` | Shows the worktree's domain, Yerd sites and proxies, database, and each process with its state, port, URL and health. |
| `read_process_log` | Reads recent output from one of the worktree's processes by name. |
| `restart_process` | Restarts one of the worktree's processes by name. |

Commands run under your local account using the app's normal shell. Claude Code manages tool approval. The MCP server uses stdio and a local, same-user macOS socket. Closing Claude Code leaves command terminals running in Hiterminal. Close the tab or use Ctrl+C in the pane to stop a running command.

To make the workflow explicit for Claude, add this to your project's `CLAUDE.md`:

> Use Hiterminal's `run_in_terminal` tool for dev servers, watch tasks, and commands I ask to run in a visible terminal. Check progress with `read_terminal` using the returned terminal ID.

## Run the tests

```sh
./test.sh
./window-test-build.sh
open -n -W build/WindowChecks.app
cat build/WindowChecks.log
```

Window tests require a macOS desktop session. They use a temporary repository, a fixture CLI process, and separate preferences.

Hiterminal uses AppKit, WebKit, the macOS PTY, and local Git. See the [bundled xterm.js license](Terminal/LICENSE-xterm.txt).
