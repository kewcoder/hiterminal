# Hit Workspace

A macOS workspace for Git repositories and worktrees. Run Claude Code or shell sessions in tabs and split panes, edit local files, and inspect working changes from one window.

[Landing page and visual usage guide](https://hit-workspace.lucentpigeon4.chatgpt.site) (private preview)

## Build from source

Hit Workspace is distributed as source code for developers. Building locally requires macOS 13 or later.

Install the Xcode Command Line Tools if needed:

```sh
xcode-select --install
```

Then clone, build, and open the app:

```sh
git clone https://github.com/kewcoder/hit-workspace.git
cd hit-workspace
./build.sh
open "build/Hit Workspace.app"
```

The build targets the architecture of the Mac running the script and signs the app locally. You can drag the resulting app from `build` to **Applications**.

The local shell is available immediately. To use a Claude Code tab, install Claude Code separately and sign in. If Hit Workspace cannot find the CLI, click **Choose executable…** in the terminal pane.

## Work with projects

Click **+** in the **Projects** sidebar and choose a Git repository or worktree folder. Click an entry to switch projects. Right-click an existing entry and choose **Open in New Window**, or use **File → Open Project in New Window…** to choose a folder. A separate window has its own terminal sessions. Use the toolbar sidebar button to show or hide **Projects**.

Use **CLI**, **Diff**, and **Files** in the left toolbar to switch views. The selected tab is highlighted. Terminals keep running while Files or Diff is open and while you switch worktrees. Quitting the app ends its terminal processes. On restart, the app restores the last project, view, and file selection and starts fresh sessions.

## Use the CLI view

A new worktree starts with a Claude Code tab. Click **+** in the terminal tab bar to add another Claude Code tab, or click the terminal icon to add a shell. Drag either control to a pane edge to create a split. Drag a tab or a pane's dotted handle to a highlighted edge to move the session. Drop it on the tab bar to reorder tabs or turn a pane into its own tab. Press **Esc** to cancel a drag. The active tab has an accent outline. Right-click a Claude Code or shell tab and choose **Rename Tab…** to change its label for the current session.

Click a pane to focus it and show its **Active** indicator. Click **×** to close the pane. Use separate shells for dev servers, tests, and Git commands. After Claude exits, its scrollback stays visible and **Restart Claude** starts a fresh process.

## Browse and edit Files

Search by name or relative path, including hidden and Git-ignored files such as `.env`. Click a file to open it beside the file list. The document-plus button opens or creates a file at a relative path whose parent directory exists.

The editor supports UTF-8 text files smaller than 8 MiB and preserves file permissions, BOMs, and line endings when saving. If the file changes on disk while you have edits, **Compare** shows the disk and draft versions. **Reload** asks before discarding the draft. Drafts stay in memory. Binary files and symbolic links display a status when opened.

## Inspect Working Changes

**Diff** shows staged and unstaged changes relative to HEAD, plus untracked files that Git does not ignore. Use the file picker to jump within the patch or the refresh button to reload it. The view also updates when the filesystem changes or the window becomes active. Large patches have display limits. Review pull requests on GitHub.

## Connect Claude Code to Chrome

Hit Workspace starts Claude Code with `--chrome`. Run `/chrome` in the session to connect the official extension in your external Chrome browser. Claude Code handles sign-in and approvals. [Claude in Chrome documentation](https://code.claude.com/docs/en/chrome)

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
| Save the current file | ⌘S |

## Run the tests

```sh
./test.sh
./window-test-build.sh
open -n -W build/WindowChecks.app
cat build/WindowChecks.log
```

Window tests require a macOS desktop session. They use a temporary repository, a fixture CLI process, and separate preferences.

Hit Workspace uses AppKit, WebKit, the macOS PTY, and local Git. See the [bundled xterm.js license](Terminal/LICENSE-xterm.txt).
