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

Terminals and Claude Code start with Yerd's `php` and `composer` shims, `~/.local/bin`, `~/.bun/bin` and Homebrew on `PATH`, so tools such as a Laravel MCP server find PHP without a shell profile.

The local shell is available immediately. To use a Claude Code tab, install Claude Code separately and sign in. If Hiterminal cannot find the CLI, click **Choose executable…** in the terminal pane.

## Update

`build.sh` records the source checkout and commit in the app. At launch and every six hours, Hiterminal fetches that checkout and compares its branch with the upstream branch and with the running app. When there is something new, an **Update** button appears in the toolbar; **Hiterminal → Check for Updates…** checks right away.

**Update** lists the new commits, then runs `git pull --ff-only` and `./build.sh` in the background while you keep working. When the build is ready, Hiterminal asks to restart: it quits, a helper moves the old app to the Trash, puts the new build where the old one was, and opens it. Claude Code tabs resume their chats. A pull that cannot fast-forward, for example because the checkout has local commits, stops with the Git output and leaves everything as it was.

## Work with projects

Click **+** in the **Projects** sidebar and choose a Git repository or worktree folder. Click an entry to switch projects. A project's worktrees are listed under it. Use the toolbar sidebar button to show or hide **Projects**. Drag the sidebar's right edge to change its width, or double-click the edge to reset it.

Worktrees you are not looking at keep running. A spinner next to a worktree means its Claude Code tab is working. A dot means Claude Code stopped there, because it finished or needs your permission, and the Dock icon counts those worktrees. Opening the worktree clears the dot. A command that Claude Code runs through Hiterminal's MCP tools opens in its own worktree without switching the window.

To remove a sidebar entry, right-click it and choose **Remove from Projects**. Its terminals close, and a worktree with an environment also stops its processes and unlinks its Yerd sites and proxies. Hiterminal asks first when that stops something. The folder, its branch and its Claude Code chats stay, so you can add the folder back with **+**.

### Keep notes for a workspace

Click the note button at the right of the toolbar, or press ⌥⌘N, to show **Notes** beside the window. Each worktree has its own note, and the pane shows the note of the worktree you open. Notes save as you type and stay out of the repository, in `~/Library/Application Support/Hiterminal/notes/`. An emptied note is deleted. Drag the pane's left edge to change its width, or double-click the edge to reset it.

### Open a worktree in its own window

Right-click a project or worktree and choose **Open in New Window**. The worktree moves into that window with its running tabs and processes. A worktree is open in one window at a time: Projects marks it with a window icon, and clicking it brings its window forward. Close the window to move the worktree back to the main window, where its tabs keep running.

## Start a task in a new workspace

A branch belongs to a folder, so two agents on one folder share one branch: a `git checkout` in one tab moves the other agent too. Give each task its own workspace instead. Right-click a project and choose **New Workspace…**, or choose **File → New Workspace…** (⇧⌘N), and type the task, such as `Fix refund rounding`.

Hiterminal creates a branch named after the task (`fix-refund-rounding`) from the project's current branch, and a worktree for it in `<repository>-worktrees/fix-refund-rounding` next to the main checkout. An existing branch becomes the workspace instead of an error. Type the branch as it is, such as `feature/refunds`, to open it in `<repository>-worktrees/feature-refunds`. A branch only on `origin` is checked out tracking it. When a worktree already has the branch, or the task's folder already is a worktree, Hiterminal opens that worktree. A branch whose worktree folder was deleted is freed first. Only the branch checked out in the main checkout is refused, since a workspace needs its own branch. The workspace opens in the Projects sidebar with a Claude Code tab, and when the main checkout has `.yerd.toml` files and Yerd is installed, it gets its own environment straight away (see [Give each worktree its own environment](#give-each-worktree-its-own-environment)).

Claude Code can do the same with the `create_workspace` tool, for example when you ask it to start a separate task in `store-front` from `origin/main`. The new workspace joins Projects with its own Claude Code tab without switching the window, unless you ask Claude Code to open it.

### Change other repositories in the same task

A task often needs changes in more than one repository: the frontend in one, an endpoint in the backend in another. One Claude Code session does the whole task, but it never edits another repository's main checkout, which another task may be using. With [Hiterminal's MCP tools](#use-hiterminal-tools-from-claude-code) registered, Claude Code calls `create_task_worktree` with the repository's name, and Hiterminal:

- creates `backend-worktrees/fix-refund-rounding` on a branch named after the task, from the repository's default branch (`origin/HEAD`, else `main` or `master`), without tracking it, so a push cannot land on `main`. When the branch already exists, the worktree checks it out, and a task that asks again gets the same worktree.
- lists it under its project in Projects with a link icon, without a Claude Code tab and without switching the window, and gives it its own environment when the main checkout has `.yerd.toml` files.
- adds it to `permissions.additionalDirectories` in the task worktree's `.claude/settings.local.json`, which Claude Code reloads, so the session can read and edit it. Other settings in that file stay. When Git does not already ignore the file, Hiterminal adds it to the repository's `info/exclude`. Claude Code tabs also start with `CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1`, so the other repository's `CLAUDE.md` applies there.

The repository must be in Projects, and the session must run in a task's worktree rather than a main checkout, since the task's name comes from its folder. Two tasks with the same name in different repositories cannot share a worktree: if `backend-worktrees/fix-refund-rounding` belongs to another task, or has a Claude Code session of its own, Hiterminal refuses and says which.

While the task's session works, its other worktrees count as active, so their apps are not stopped for idle time. **Remove from Projects** on the task's worktree also removes its other worktrees from Projects, stops their processes and takes them out of `settings.local.json`. The folders and branches stay. Open one pull request per repository.

Use **CLI**, **Diff**, and **Files** in the left toolbar to switch views. The selected tab is highlighted. Terminals keep running while Files or Diff is open and while you switch worktrees. Quitting the app ends its terminal processes. On restart, the app restores the last project, view, and file selection, and reopens each worktree's Claude Code tabs with their conversations (see [Continue Claude Code chats](#continue-claude-code-chats)). Shell tabs start fresh.

## Use the CLI view

A new worktree starts with a Claude Code tab. Click **+** in the terminal tab bar to add another Claude Code tab, or click the terminal icon to add a shell. Drag either control to a pane edge to create a split. Drag a tab or a pane's dotted handle to a highlighted edge to move the session. Drop it on the tab bar to reorder tabs or turn a pane into its own tab. Press **Esc** to cancel a drag. The active tab has an accent outline. Right-click a Claude Code or shell tab and choose **Rename Tab…** to change its label for the current session. With many terminals open, click the tab-list button beside the history button, or choose **Terminal → Show Tabs on Top or Right** (⌥⌘L), to list the tabs on the right instead of in a row. Each entry shows what the tab runs and whether it is running or exited. Click one to show it, drag it to reorder, and drag the list's edge to resize it. The choice applies to every window and is kept.

Click a pane to focus it and show its **Active** indicator. Right-click a tab and choose **Close Tab**, or right-click a split pane’s dotted handle and choose **Close Pane**. Use separate shells for dev servers, tests, and Git commands. After Claude exits, its scrollback stays visible and **Restart Claude** starts it again in the same conversation.

Drop files from the Finder, or links, on a terminal to type their paths, escaped as in Terminal.app, so Claude Code can read or attach them. Web addresses in a terminal are links: hover one to underline it and click it to open it in your browser. This works for a long address that Claude Code breaks across rows, and for links a program marks itself. Only `http` and `https` links open. Terminals run with a UTF-8 locale when Hiterminal has none, so text that Claude Code copies, such as emoji and bullets, pastes correctly elsewhere.

## Browse and edit Files

Search by name or relative path, including hidden and Git-ignored files such as `.env`. Click a file to open it beside the file list. The document-plus button opens or creates a file at a relative path whose parent directory exists. Right-click a file or folder to reveal it in the Finder, copy its path, or move it to the Trash after confirming; its unsaved draft is discarded and it closes if it was open.

The editor supports UTF-8 text files smaller than 8 MiB and preserves file permissions, BOMs, and line endings when saving. If the file changes on disk while you have edits, **Compare** shows the disk and draft versions. **Reload** asks before discarding the draft. Drafts stay in memory. Binary files and symbolic links display a status when opened.

Markdown files (`.md`, `.markdown`) open rendered, with headings, lists, task lists, tables, code blocks and images from the worktree. Switch between **Preview** and **Edit** above the file, or press ⇧⌘V. The choice is kept per file while the app runs. A file with unsaved edits, or one that does not exist yet, opens in **Edit**. Links to other files in the worktree open them in Files, and web links open in your browser. The preview never runs scripts from the file.

## Inspect Working Changes

**Diff** shows staged and unstaged changes relative to HEAD, plus untracked files that Git does not ignore. The changed files are listed on the left, each with its status (M modified, U untracked, A added, D deleted, R renamed). Click a file to see its diff, or double-click it, or click **Open in Files**, to edit it in Files. Added and removed lines are shaded green and red across the view, and code in PHP, JavaScript, TypeScript, Vue, Rust, CSS, JSON and HTML is colored by its syntax. The refresh button reloads the changes, and the view also updates when the filesystem changes or the window becomes active. Large patches have display limits. Review pull requests on GitHub.

## Continue Claude Code chats

Each Claude Code tab runs its own conversation. Hiterminal starts it with `claude --session-id`, remembers the tabs of every worktree, and after you quit and reopen the app it resumes them with `claude --resume`. A tab you close is not reopened, but its conversation stays in the history.

Click the clock button in the terminal tab bar, or choose **Terminal → Claude Chat History…** (⌘Y), to list the worktree's past conversations, newest first. The list reads the transcripts Claude Code keeps in `~/.claude/projects/` (or `$CLAUDE_CONFIG_DIR/projects/`) and names each conversation by its `/rename` title, its generated title, or its first prompt. Choose one to resume it in a new tab; an open conversation is checked and choosing it switches to its tab.

Running `/clear` or `/resume` inside a tab starts or switches to another conversation; the tab still reopens the conversation it started with, and the others stay in the history.

## Give each worktree its own environment

Several agents can work in worktrees of the same repository and test the app side by side. Each worktree gets its own domains, `.env` values and app processes; the database stays shared. Hiterminal drives [Yerd](https://yerd.app) through its command line for local DNS, HTTPS and PHP, so install Yerd and run `sudo yerd elevate` once.

There is nothing to configure. Hiterminal reads the `.yerd.toml` files the main checkout already has (in its root and up to three folders down) and gives a worktree named `feat-a`:

| In the main checkout | In the worktree |
|---|---|
| A site `.yerd.toml` with `name = "app"` and `domains = ["*.app", "app-admin"]` | A Yerd site `app-feat-a` with `*.app-feat-a.test` and `app-admin-feat-a.test`, the same PHP version and HTTPS |
| A `.yerd.toml` with a `"/"` proxy rule, beside a `package.json` that has a `dev` script | The `dev` script running in its own tab with a free port in `PORT`, behind a Yerd proxy `<name>-feat-a.test` |
| Every `.env` file | Copied, with each main domain swapped for the worktree's: `https://api.app.test` becomes `https://api.app-feat-a.test`. In a proxied app's `.env`, a `…PORT` key set to the main port gets the new port |
| `vendor/` beside `composer.json`, `node_modules/` beside `package.json` | APFS clones, which take no extra disk until a file changes |

Open a linked worktree, choose **Sites** in the toolbar (⌘3), and click **Set Up Environment**. Files the worktree already has are kept. Hiterminal restarts an app that crashes, with a growing delay, checks that it answers on its port, and stops the apps of a worktree after 30 minutes in which you have not opened it and its Claude Code tabs have not worked. Opening the worktree, or a Claude Code call to one of Hiterminal's tools there, starts them again. Right-click a process to start, stop or restart it, show its log, or paste its recent output into the Claude Code tab.

What Hiterminal cannot work out from `.yerd.toml` stays yours to run in the worktree's shell: build steps (such as a frontend whose domain is compiled in), separate cache or queue prefixes, and apps that ignore `PORT`.

**Sites** also lists every Yerd site and whole-host proxy with its URL, what it serves, and whether its upstream answers. A site whose folder no longer exists shows **folder missing**. Right-click a site and choose **Remove Site…** to unlink it from Yerd, or click **Remove N Missing** to unlink every site whose folder is gone. Folders, files and databases stay, and a worktree environment that had the site forgets it. **Remove Environment** unlinks the worktree's sites and proxies and stops its processes; the files in the worktree stay. When a worktree is deleted outside Hiterminal, its sites are unlinked the next time the app starts. The main checkout is never changed.

The MCP server also offers `environment_status`, `read_process_log` and `restart_process`, so Claude Code can find its worktree's URLs and read a failing app's output itself.

## Share a worktree through a Cloudflare tunnel

**Sites** has a **Cloudflare Tunnel** section that runs one of your Cloudflare tunnels and shares the sites of the worktrees you connect to it. Hiterminal does not use `yerd tunnel`.

1. Install `cloudflared` (**Install** runs `brew install cloudflared` in a terminal) and click **Log In** (`cloudflared tunnel login`), then refresh.
2. Choose a tunnel, or **New Tunnel…** to create one. A tunnel created on another computer runs only where its credentials file is.
3. Enter the domain the tunnel serves, such as `example.com`. The domain must be on your Cloudflare account, with a proxied DNS record `*` → `<tunnel-id>.cfargotunnel.com`. Hiterminal tells you when `*.example.com` does not resolve.
4. Open a worktree with Yerd sites and click **Connect**. The tunnel starts if it is not running.

Each local host gets one name under the domain, so Cloudflare's free certificate covers it, wildcards included:

| Local | Public |
|---|---|
| `hitpay-feat-a.test` | `https://hitpay-feat-a.example.com` |
| `dashboard.hitpay-feat-a.test` (from `*.hitpay-feat-a.test`) | `https://dashboard--hitpay-feat-a.example.com` |

Some apps build a host at runtime from a base domain baked into their JavaScript, such as `'api.' + VITE_APP_DOMAIN`. Under one name per host that gives `api.hitpay-feat-a.example.com`, two levels down, which the free certificate does not cover. For such an app, tick **At example.com** next to **Connect**: the worktree's first Yerd site is then served at the domain itself, and its subdomains directly under it.

| Local | Public, at the domain itself |
|---|---|
| `hitpay-feat-a.test` | `https://example.com` |
| `api.hitpay-feat-a.test` | `https://api.example.com` |

One connected worktree can be at the domain at a time. Its other sites, and other worktrees, keep their `--` names. The domain itself also needs a proxied DNS record `@` → `<tunnel-id>.cfargotunnel.com`.

The tunnel's `*.example.com` rule goes to a small proxy in Hiterminal on 127.0.0.1. It sends each request to Yerd under the local host, and changes local hosts in redirects, cookies and text responses (HTML, JSON, JavaScript, CSS) to the public ones, so the worktree works through the tunnel without changing its `.env`. Cookies scoped to a site's domain are scoped to `example.com`, so worktrees connected at the same time can share a session cookie name. Hosts that no connected worktree serves get a 404.

Hiterminal writes the tunnel's config to `~/Library/Application Support/Hiterminal/tunnels/` and never changes `~/.cloudflared/config.yml`. When that file configures the same tunnel, its rules are kept. Its own rule for `*.example.com` becomes the fallback for hosts no worktree serves. If the tunnel already runs somewhere else, Hiterminal asks first, because Cloudflare would split requests between the two. The tunnel stops when Hiterminal quits and starts again with it. **Log** shows cloudflared's output. Anyone with a public URL can open the site, so disconnect a worktree when you are done.



Hiterminal starts Claude Code with `--chrome`. Run `/chrome` in the session to connect the official extension in your external Chrome browser. Claude Code handles sign-in and approvals. [Claude in Chrome documentation](https://code.claude.com/docs/en/chrome)

## Keyboard shortcuts

| Action | Shortcut |
| --- | --- |
| Open a project or worktree | ⌘O |
| New workspace for a task | ⇧⌘N |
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
| Show or hide Notes | ⌥⌘N |
| Switch a Markdown file between Preview and Edit | ⇧⌘V |

## Use Hiterminal tools from Claude Code

Build and open the current Hiterminal app, then register its MCP server once for your user:

```sh
claude mcp add --scope user --transport stdio hiterminal -- \
  "/Applications/Hiterminal.app/Contents/MacOS/hiterminal" mcp
```

User scope makes the tools available in every repository and in every worktree that New Workspace creates. Claude Code keys a `--scope local` server to the folder where you added it, so a new worktree would not see it. The tools always act on the worktree Claude Code runs in.

For a build you launch from the source tree, substitute the absolute path to that app's executable. Start a new Claude Code session, check `/mcp`, then try “Run `npm run dev` in a visible Hiterminal terminal.”

| Tool | Behavior |
| --- | --- |
| `run_in_terminal` | Starts a command in a visible shell tab at the worktree root and returns a terminal ID immediately. |
| `list_terminals` | Lists the worktree's terminal tabs with their kind (`claude`, `shell`, `command` from `run_in_terminal`, or `process` from the environment), status and exit code. |
| `read_terminal` | Reads recent output from a command terminal by ID, up to 500 lines and a 64 KiB retained transcript. |
| `environment_status` | Shows the worktree's domain, Yerd sites and proxies, database, and each process with its state, port, URL and health. |
| `read_process_log` | Reads recent output from one of the worktree's processes by name. |
| `restart_process` | Restarts one of the worktree's processes by name. |
| `close_terminal` | Closes a command terminal that `run_in_terminal` opened, stopping its command, and returns its last status and output. Claude Code tabs and the environment's processes stay. |
| `list_projects` | Lists the repositories in Projects, and the task's worktree in each one that has it. |
| `create_task_worktree` | Creates or reuses the task's worktree in another repository (see [Change other repositories in the same task](#change-other-repositories-in-the-same-task)) and returns its path. |
| `create_workspace` | Starts a separate task like **New Workspace…**: a branch and worktree named after `name`, in this repository or `repo`, from the main checkout's current branch or `base`. It joins Projects with its own Claude Code tab and environment; `open: true` also switches the window to it. |

Every tool except `list_projects`, `create_task_worktree` and `create_workspace` also takes an optional `repo`, the name or path of a repository in Projects, to act on the task's worktree there instead: for example, start the backend's tests in a visible terminal in `backend-worktrees/fix-refund-rounding`.

Commands run under your local account using the app's normal shell. Claude Code manages tool approval. The MCP server uses stdio and a local, same-user macOS socket. Closing Claude Code leaves command terminals running in Hiterminal. Close the tab or use Ctrl+C in the pane to stop a running command.

To make the workflow explicit for Claude, add this to your project's `CLAUDE.md`:

> Use Hiterminal's `run_in_terminal` tool for dev servers, watch tasks, and commands I ask to run in a visible terminal. Check progress with `read_terminal` using the returned terminal ID. Before changing another repository, call `create_task_worktree` and edit only the worktree it returns.

## Run the tests

```sh
./test.sh
./window-test-build.sh
open -n -W build/WindowChecks.app
cat build/WindowChecks.log
```

Window tests require a macOS desktop session. They use a temporary repository, a fixture CLI process, and separate preferences.

Hiterminal uses AppKit, WebKit, the macOS PTY, and local Git. See the [bundled xterm.js license](Terminal/LICENSE-xterm.txt).
