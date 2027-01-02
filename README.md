# Cortland

![Cortland's Agents panel showing live agent status and per-agent context-usage bars](screenshot-agents-panel.png)

Cortland is a native macOS terminal made for AI agents.

Instead of treating Claude Code, Codex, and Pi like ordinary shell processes,
Cortland understands what they're doing: it tracks each agent's state live and
tells you when one needs you, watches context usage as a session approaches
its token limit, isolates parallel agents into their own git worktrees, puts
their edits through an inline diff review before they land, and exposes the
entire terminal through the `cortland-ctl` CLI, so agents can orchestrate
other agents.

It's also still a normal terminal (tabs, splits, session restore, a file
tree, a Changes panel), written in Swift and AppKit, not Electron. And every
opinionated bit (built-in editor vs. your own `$EDITOR`/nvim, sidebar
visibility, theme) is a config toggle, not a requirement.

> **Apple Silicon only.** Every release is an arm64-only build: it will not
> launch on an Intel Mac, and the in-app updater correctly reports "no update
> available" there rather than offering one that can't run. macOS 13 (Ventura)
> is the minimum OS on that hardware — an OS floor, not a claim of Intel
> support. A universal build is separate work
> (`swift build --arch arm64 --arch x86_64`).

## Install

```sh
curl -fsSL https://cortland.app/install.sh | sh
```

It downloads the latest release's DMG, checks its SHA-256 and Developer ID
signature, and installs Cortland.app in /Applications. Run it again to
upgrade, though the app also updates itself.

With Homebrew:

```sh
brew install --cask rodgtr1/cortland/cortland
```

Or download `Cortland.dmg` from the [latest
release](https://github.com/rodgtr1/cortland/releases/latest) and drag
Cortland to Applications. To build it yourself, see [Quick Start](#quick-start).

## Features

**Terminal**: SwiftTerm-powered emulation, auto-detected shell, cwd + git
branch in the tab title, Catppuccin Mocha/Latte themes (or drop in your own
JSON palette), tabs, up to 16 panes per tab, and optional session restore
(tabs/panes/cwd) across restarts. Agents [keep running when you
quit](#agents-keep-running-when-you-quit).

**Sidebar**: Files (with git status and a hidden-file toggle), Agents, Search,
Queue, and Changes (worktrees, uncommitted and branch changes, per-project checks,
pull requests, commit box, and merge/remove actions).

**Agent orchestration**: an Agents dashboard with live state per tab and a
per-agent context-usage bar (green → yellow → red as a session's context
window fills up); macOS notifications and dock bounces when an agent needs
input or finishes; and an approval desk that reviews agent file edits before
they land. Claude Code edits are intercepted by a PreToolUse hook and Pi
edits by the Cortland extension; both carry the edit to an inline diff card
in the Agents panel (approve, reject, or remember for the file, folder, or
session), and the desk's verdict answers the agent's own permission question,
so there is exactly one prompt, not two. The provider-neutral approval policy
maps ask, workspace auto, safety-reviewed auto, and full access onto each
agent's native controls; the two Auto modes auto-approve work **inside the
project directory only**, and full access is the one that removes the boundary
along with the prompts. Claude and Pi also support `auto_allow`/`always_ask`
glob overrides through the diff desk: an
`always_ask` path like `.env` parks at the desk even in fully autonomous
mode, and a rejection there holds. If Cortland isn't running, the gate stays
silent and the agent's normal prompting takes over; nothing breaks. Codex
edits keep Codex's own sandbox, reviewer, and in-terminal approvals; Codex
does not expose auto-applied edits to Cortland's path-specific diff desk.
One action spins up an isolated
git worktree, optionally launching an agent straight into it, so parallel
agents never fight over the same working tree.

**Work queue**: write down tasks, one at a time or as a stack, in the Queue
panel (`⌃⇧Q`). Cortland runs each in its own worktree, runs your checks, has
another agent review it, and brings it back for you to accept or send back. It
opens the pull request when you ask and tracks its CI. You can plan the work
with an agent, or say "add it to my queue" in a conversation; agents propose,
and you decide what runs. The panel shows the focused pane's repository, and its
expand button opens every repository with open work on one page, open pull
requests included, to answer, review and take each PR's next step from there.
Click a repository's name there to fold it to a short row for each piece of work.
`cortland-ctl queue` does the same from a script, and
`enabled = false` under `[queue]` turns it off. See the
[work queue docs](https://cortland.app/docs/features/work-queue/).

**Proof cards**: a delegated worker shows that its work does what you asked.
Cortland runs the commands and takes the website screenshots itself, and the
card says which parts it verified and which are only the agent's word. An agent
you work with directly sends proof when you ask: say "prove it". See the
[proof card docs](https://cortland.app/docs/features/proof-cards/).

**Session Recall**: `⌃⇧S` opens a searchable list of every Claude Code and
Codex session on the machine, across all repos, newest first: each row shows
a one-line title (the agent's own, or the session's first prompt),
the repo, and the session's age, and the selected session's last few exchanges
show beside the list. Enter resumes the selected session in a new
tab that is already sitting in the session's original directory, so
`claude --resume` and `codex resume` just work; `⌘↩` opens the whole
transcript, read-only, instead, for when you only need to re-read a conversation
(and copy from it) without resuming anything. A Deep toggle searches inside
transcript bodies (prompts, replies, and the commands the agent ran) for the
"I remember a phrase but not which session" case, entirely in memory. No
database and nothing leaves the machine: it reads the agents' own session
logs behind an incremental cache. Codex never writes a title, so its sessions
show their first prompt.

**Continue in Fresh Session**: when an agent's context is nearly full,
right-click its tab (or run "Continue in Fresh Session" from the command
palette) and Cortland asks the agent to write a handoff file to
`.cortland/handoffs/` in the pane's working directory, waits for it to finish,
then opens a new tab running a fresh Claude Code or Codex session that reads
the file and picks up from its next steps. The original tab stays open. If the
agent stops to ask you something instead, Cortland focuses its pane and opens
nothing. Set `prompt` under `[handoff]` in `config.toml` to change what the
agent is asked to write; a `{path}` token in it becomes the file path.

**Editor**: a built-in editor with tree-sitter syntax highlighting (Swift,
Go, Rust, Python, TypeScript/JavaScript/JSX/TSX, Markdown), or set
`file_open_mode = "terminal"` to open files in your own `$EDITOR`/nvim
instead; the built-in editor is opt-in, not the only option.

**Scriptable down to the socket**: the `cortland-ctl` CLI talks to a Unix
socket, so any agent or script, not just the ones running inside Cortland, can
list panes, split them, run commands, read output, and wait on agent status.
See [Pane Automation](#pane-automation-cortland-ctl).

**Quality of life**: quick open (`⌘P`) and a command palette (`⇧⌘P`),
paste an image straight into a terminal as a temp-file path, app-wide font
zoom, drag-to-reorder tabs, and `config.toml` changes that apply live with no
restart.

## Quick Start

Apple Silicon only — see the note above before downloading or building.

### Run from Source
```bash
swift build
.build/debug/Cortland
```

### Build the macOS App
```bash
# Build build/Cortland.app, build/Cortland.dmg, and build/Cortland.zip
./build-app.sh

# Install by opening the DMG and dragging Cortland to Applications
open build/Cortland.dmg

# Or install to Applications non-interactively
./install.sh
```

Upgrading later is those same two commands, and nothing else: see
[Upgrading](#upgrading).

Builds from the [Releases](https://github.com/rodgtr1/cortland/releases) page
are signed with a Developer ID and notarized, so they open on first launch with
no override. They are arm64 builds and run on Apple Silicon Macs only. A DMG you
build yourself is signed with whatever local identity you have, so macOS may ask
you to allow it under System Settings → Privacy & Security → "Open Anyway".

Then, one setup step:

- **Preferences → Agents**: auto-detects Claude Code, Codex, and Pi and
  hooks them into the Agents dashboard. This is the step that turns on the
  agent features Cortland is built around: without it, agent status falls
  back to less reliable text heuristics and the context-usage bar has no
  data. Safe to re-run.

It assumes the app is already installed, on an Apple Silicon Mac,
which is the only hardware these builds run on.

New bash and zsh panes load Cortland's shell integration by themselves: prompt
and command marks, cwd tracking, and your agent permissions for a `claude` or
`codex` you type. It changes none of your files. To turn it off, use
**Preferences → Terminal** (`integration = false` under `[shell]`). If an older
version added a line for it to `~/.zshrc`, you can delete that line.

## Preferences

### Editor

**Preferences → Editor → File Tree Opens** picks what happens when you open
a file from the sidebar:
- **Terminal Editor**: opens it with `$EDITOR` (falling back to `nvim`) right
  in the terminal pane.
- **Built-in Editor**: opens it in Cortland's own editor pane, with its own
  font/size, word-wrap, and tree-sitter syntax highlighting.

A separate checkbox toggles whether hidden (dot) files show up, dimmed, in
the file tree.

**Format Document.** `⇧⌥F`, the Format control in the pane's corner, or
"Format Document" in the command palette runs the buffer through the
formatter your project already uses and applies the result as one undoable
edit (the file is not saved). Cortland bundles no formatter. It looks for
Prettier (JS, TS, JSON, CSS, HTML, Markdown, YAML and friends) in the nearest
`node_modules/.bin` and then on your shell's `PATH`, and for `swift-format`,
`rustfmt`, `gofmt`, and `ruff` or `black` on your `PATH`. The tool runs from
the file's directory, so `.prettierrc`, `rustfmt.toml`, and `.swift-format`
apply as they do on the command line. Formatters run in a sandbox with no
network, and can't change files. When Prettier finds no config file
above the file, the document is still formatted with Prettier's defaults and
Cortland suggests adding a `.prettierrc` (once per launch).

Two more checkboxes shape how the built-in editor behaves around files that
change underneath it, which is routine when an agent in the next pane is
writing to them:

- **Reload open files when they change on disk** (`live_reload`, on by
  default): a pane with no unsaved edits follows the file, keeping its scroll
  position (or staying pinned to the bottom if that is where you were, so a
  note an agent is appending to keeps scrolling). A pane with unsaved edits
  shows a bar offering Reload or Keep Mine instead, and the save-time
  overwrite check still applies to whatever you keep. Off, the editor only
  notices the change when you save, as before.
- **Open Markdown files in read mode** (`markdown_read_mode`, off by default):
  `.md` files open in the editor like any other file, and `⇧⌘M` switches to
  the rendered view (headings, lists, quotes, code, links, local images,
  `[[wikilinks]]`) in a centered reading column and back. Links to
  neighbouring files open in the same pane. The buffer is shared between the
  two views, so switching to read shows unsaved edits and live reload
  re-renders as the file grows. On, Markdown opens rendered instead.

Unsaved edits to local files survive a crash: open the file again to recover
or discard them.

### Agents

**Preferences → Agents** has one row per supported agent (Claude Code, Codex,
Pi, Antigravity). Each row shows three separate facts: the agent's command on
`PATH`, its settings folder, and Cortland's hooks there (plus **Skills
missing**, with the names, when a skill Cortland installs is gone). Nothing
runs the agent or checks sign-in. **Install** (or **Reinstall**) is safe to
click more than once, and the row says what it did and when. **Remove…**
first shows what it will change and what stays, then takes out only what
Cortland wrote: its hook entries, Pi's extension, agy's `cortland` hook set,
and skill folders that still match the bundled copies. Your own hooks,
settings, linked or edited skills and an unmarked `delegate` or
`second-opinion` stay; if
anything runs a Cortland helper in a way Cortland didn't write, it refuses and
changes nothing. The first launch shows the same facts in a short setup
(Welcome, Connect your agents, Start working), which the command palette
reopens with **Show First-Run Setup**.

`Cortland doctor` (the app's binary, for example
`/Applications/Cortland.app/Contents/MacOS/Cortland doctor`) prints a
read-only report: build, install kind, cortlandd, renderer, each agent's CLI,
settings and hooks, Git and `gh`, as `ok`, `warn`, `FAIL`, `unavailable`,
`unknown` or `optional`. It opens no window and changes nothing, and it holds
no paths, names, keys or logs, so it's safe to paste into a bug report. It
exits 1 when any check is `FAIL`. **Preferences → About** shows the same
report with the renderer the window uses, and **Copy diagnostics** copies
exactly that text.
Installing wires that agent's own hook/extension system to a bundled status
helper so its state shows up live in the Agents dashboard and context-usage
bar:

- **Claude Code**: adds hooks to `~/.claude/settings.json` so prompt
  submission, tool use, permission requests, and session end/stop map to
  Cortland's busy/ready/done/idle states, plus a hook that reports token
  usage and cost, plus the edit gate: a PreToolUse hook on Edit/Write that
  routes each file edit through the approval desk and answers Claude's
  permission question with the reviewer's decision.
- **Codex**: enables `hooks = true` and adds equivalent `[[hooks.<event>]]`
  status blocks to `~/.codex/config.toml`. Cortland maps its four permission
  levels to Codex's sandbox, approval policy, and reviewer (`read-only`,
  `workspace-write`, `auto_review`, or `danger-full-access` as appropriate).
  Codex file edits are not routed through the approval desk because edits that
  are already allowed by its sandbox do not produce a permission event for the
  desk to answer. Codex permission prompts still surface as "Needs input" in
  the Agents panel.
- **Pi**: drops a TypeScript extension into `~/.pi/agent/extensions/` that
  reports status over OSC 666, forwards session transcripts for telemetry,
  and routes Pi's `edit`/`write` tools through the approval desk with the
  same fail-open contract as the Claude gate.

Approval behavior lives in the separate **Approvals** tab, not here. Four
modes, applied to the next agent launched in a pane:

| Mode | What it means |
|---|---|
| Ask before changes | Claude `default`, which prompts before edits; Codex runs read-only and asks before crossing that boundary. |
| Auto-approve edits inside the workspace | Auto-approval **inside the project directory only** — Claude `acceptEdits`, Codex `workspace-write` with `on-request` approval. Anything reaching outside the workspace still prompts. |
| Auto inside the workspace (safety-reviewed) | The same workspace-only autonomy, with boundary requests routed to the agent's own reviewer (Codex `auto_review`) instead of to you. |
| Full access (no prompts, no sandbox) | Claude `bypassPermissions`, Codex `danger-full-access` with approvals off. No boundary, no prompts. |

Auto is not "never asks again". Cortland's own pane-control socket sits at
`~/.config/cortland/cortland.sock`, outside any repo, so an agent reaching for
`cortland-ctl` is crossing the workspace boundary and can be asked about it —
once per session, and it is the sandbox working as configured. Full access is
the mode that prompts for nothing.

## Sandbox (experimental)

A sandboxed pane runs its shell and agents in macOS's Seatbelt
(`sandbox-exec`). Ordinary panes aren't sandboxed unless you turn on
**Preferences → Agents → Sandbox new panes by default** (`[sandbox] enabled =
true`); queue workers always are, unless their item says `sandbox: false`. With
it on, new tabs and splits start sandboxed, and a tab's right-click menu offers
**New Sandboxed Tab**, **Split Sandboxed Pane** and **Split Offline Sandboxed
Pane**. A sandboxed pane's header says **Sandboxed · open network**,
**Sandboxed · listed hosts** or **Sandboxed · offline**; click it to see where the
pane can write and what its network reaches. Panes already open stay as they are.
Sandboxed panes run only in `cortlandd`, Cortland's background service.

What it blocks:

- **Writing** anywhere but the pane's repository or worktree, temporary
  folders, caches, agent state (`~/.claude`, `~/.gemini` and the like) and your
  `extra_rw` folders. Outside a repository, the folder the pane starts in is
  writable instead (never your home folder or one above it).
- **Reading** the keychain and known credential paths, such as `~/.ssh`,
  `~/.aws`, `~/.gnupg` and `~/.config/gh` (unless you list one in `extra_rw` or
  `extra_ro`). Logins that git, Cargo, mise and npm save in a file of their own
  (such as `~/.config/git/credentials` and `~/.cargo/credentials.toml`) can't be
  read either. To allow one, name that file in `extra_ro` or `extra_rw`; naming
  the folder it's in isn't enough.
- **Your other projects' entries in `~/.claude.json`**, with their MCP servers.
  Claude Code gets a private copy with only this project's entry. What it
  changes there is discarded when the pane closes.
- **Your other projects' Claude Code, Codex, agy and Pi conversations** (see
  below).
- **Changing what runs later outside the sandbox**: git's config and hooks,
  and agents' settings, hooks and skills, are read-only.
- **Signals to programs outside**: an agent can't `kill` Cortland, your editor
  or another agent. It can stop what its own pane started, but not what another
  pane or the pane's checks did, even in the same folder.
- **Starting programs outside the sandbox**: an agent can't open apps or files
  in other apps, control them (Apple Events), run your shortcuts, or use
  `launchctl`. It can't change which app opens a type of file, nor any other
  preference, so an app you build and run there can't save its own. Web links
  open in your browser through Cortland, except from an offline pane. A pane
  limited to listed hosts can open only links to those.
- **The network**, only for an offline pane, or for all of them with **Allow
  network in sandboxed panes** off. With `allow_hosts`, all but [the hosts you
  list](#only-the-hosts-you-list). Cortland's own socket stays reachable.

What a sandboxed pane can still reach:

- **The rest of your files**, to read. The sandbox blocks the paths above and
  leaves everything else in your home folder readable, `.env` files included.
- **Agents' own folders** (`~/.claude`, `~/.gemini` and the like), with their
  logins. The older Gemini CLI doesn't keep conversations by project, so those of
  your other projects can be read. So can a few files that name your other
  projects without their content, and the memory your own Claude Code subagents
  keep for all projects (`~/.claude/agent-memory`).
- **Secrets in shell and tool settings.** Shell startup files are readable, so
  secrets exported in them are too. So are tools' settings files, such as
  `~/.config/git/config`, `~/.cargo/config.toml` and `~/.npmrc`, with any token
  written in them, and a token embedded in a git remote's URL.
- **Your user-level MCP servers.** The MCP servers you added for all projects
  (`claude mcp add --scope user`) stay in the pane's copy of `~/.claude.json`,
  with their `env` and headers, since you chose them for every project.
- **The network**, on by default, so an agent misled by something it reads
  could send out anything it can read. It also reaches services on this
  machine's localhost and your local network, such as databases, dev servers
  and Ollama. `allow_network = false` stops all of this, but a cloud agent then
  can't work.
- **Programs that run commands for whoever connects to their socket**, such as
  Docker or a `tmux` server you started: an agent can have one run something
  outside the sandbox, unless its pane is offline or limited to listed hosts.
- **The repository's other branches.** A linked worktree shares its
  repository's `.git`. Config and hooks there are read-only, but an agent can
  still change other branches. It can also write replacement refs, the old
  `.git/info/grafts` file and git's commit graph, which can make git show other
  commits than those a push sends. Cortland's own git and the queue's reviewer
  ignore all three, so a diff in Cortland shows the commit that ships, while git
  in your terminal still follows them.

Claude Code and Pi keep a folder of conversations for each directory they're
started in. A sandboxed pane has those of its workspace and the directories
inside it, and writes to the real ones, so Session Recall and `--resume` work as
they do outside:

- **In a linked worktree**, the main checkout's conversations stay hidden. Of
  its folder only Claude Code's memory is there, since that is where Claude Code
  keeps a worktree's memory.
- **When a folder could be another project's, it's hidden.** The names are
  ambiguous: `app-old` and `app/old` get the same one. What an agent writes in
  `app/old` then goes to the workspace's own folder. If another project's path
  gives exactly the workspace's name (`w/app` and `w-app`), the two share a folder.
  The pane then sees only the conversations in it that say they began in the
  workspace, and its own new ones. It doesn't see the other project's, even ones
  started later, or those that don't say where they began. Claude Code's memory in
  that folder is still shared. Cortland looks for such a project when the pane
  starts: if the first sign of one comes later, its conversations can be read until
  the pane is restarted.
- **An agent started in a directory with no conversations yet** has its
  transcript put in the real folder when it reports to Cortland, or at the
  latest when the pane closes. Until then it's under
  `~/Library/Application Support/Cortland/sandbox`.
- **The rest of what Claude Code keeps for all projects together** is private to
  the pane, starts empty and is discarded with it: file checkpoints, pasted text
  and images, plans, task lists, running sessions, editor connections, logs and
  usage reports. So `/rewind` in a resumed conversation can't restore files from
  before the pane started. Prompt history starts with this project's prompts,
  and those typed in the pane aren't added to it.

Codex and agy (Antigravity's CLI) keep every project's conversations together, so
sandboxed panes don't use `~/.codex` or `~/.gemini/antigravity-cli`. Each project
has folders of its own under
`~/Library/Application Support/Cortland/sandbox-agents`, shared by its sandboxed
panes, with links to your settings, instructions and skills, which are read-only. If
your conversations or logins there are links into another folder, as in dotfiles,
that folder is hidden too, and so is Session Recall's own list of your prompts:

- **Codex conversations** of the project can be resumed inside and outside. One
  begun in a sandboxed pane shows up in `~/.codex` when Codex reports to
  Cortland, or within a minute. Outside, resume it from Session Recall or by its
  id: `codex resume --last` doesn't know of it until it's been opened there once.
- **Codex's login** is copied in without the part that renews it. While a
  sandboxed pane is open, Cortland has your own Codex renew the login outside
  before it expires. Your trusted hooks run as they do outside, but Codex's shared
  background server doesn't start.
- **agy conversations** begun in a project's sandboxed panes can be resumed in
  its later ones, and outside once all of them have closed. Ones begun outside
  can't be resumed in a sandboxed pane. Session Recall says so when you pick one
  that can't be resumed. If agy outside has one open, new sandboxed panes start
  without the project's earlier ones, and say so.
- **agy's login** is copied in from your keychain, and the pane says so. If macOS
  refuses, or there's no login in it, the pane says that instead, and you sign in
  to agy once in a sandboxed pane of each project. That sign-in stays with the
  project's sandboxed panes. After you sign out outside, the copy is removed when
  the project's next sandboxed pane starts.
- **To type `agy` in a sandboxed pane**, you need Cortland's shell integration,
  which bash and zsh panes load unless it's off in **Preferences → Terminal**: it
  points agy at the project's folder. agy can't start there without it, or by its
  full path. Agents that Cortland starts don't need it.
- **Before their first use**, Cortland makes `~/.codex` and
  `~/.gemini/antigravity-cli`, empty, as a sandboxed pane can't. What you begin in
  one can then be resumed outside, and the older Gemini CLI can use `~/.gemini`.

Name a hidden folder in `extra_ro` or `extra_rw` to open it, for example
`~/.claude/projects`, `~/.claude/plans` or `~/.claude/history.jsonl`; naming
`~/.claude` isn't enough. With `~/.codex` or `~/.gemini/antigravity-cli` in
`extra_rw`, that agent uses the real folder, with every project's conversations.

`cortland-ctl pane sandbox-info` lists every path with a rule, and whether the
pane can write it (`rw`), only read it (`ro`) or neither (`none`).

Programs that use Apple's older TLS library can't open https inside. Sandboxed
Claude can't read the keychain, so run `/login` once in a sandboxed pane.

macOS can't start a sandbox inside another, so a tool that starts its own, as
SwiftPM does, fails there with `sandbox_apply: Operation not permitted`. Turn
that tool's sandbox off, or run it unsandboxed. For SwiftPM, Cortland does it:
in sandboxed panes and their checks, a `swift` first on `PATH` adds
`--disable-sandbox` to `swift build`, `test`, `run` and `package`. Pass the flag
yourself where that `swift` isn't found first: `/usr/bin/swift`, `xcrun swift`,
`swift-build` and the like run directly, and login shells started in the pane
(`zsh -l`, which some agents run commands in). In a pane's own shell it needs
Cortland's shell integration, which bash and zsh panes load unless it's off in
**Preferences → Terminal**.

Agent edits inside a sandboxed pane's repository apply without asking; turn
**Auto-approve edits in sandboxed panes** off (`auto_approve = false`) to review
them. To allow another folder, add it in
`~/.config/cortland/config.toml`, to `extra_rw` (read and write) or `extra_ro`
(read only):

```toml
[sandbox]
extra_rw = ["~/notes"]

[[sandbox.profile]]          # for one repository and its worktrees
path = "~/Repos/site"
extra_ro = ["~/shared-assets"]
```

It applies to panes started after you save.

### Only the hosts you list

By default a sandboxed pane has the whole network. To limit it, list the hosts
it may reach in `~/.config/cortland/config.toml`:

```toml
[sandbox]
allow_hosts = ["api.anthropic.com", "platform.claude.com", "registry.npmjs.org"]

[[sandbox.profile]]
path = "~/Repos/site"
allow_hosts = ["api.netlify.com"]    # these too, in this repository
```

- An entry is `example.com` (port 443), `example.com:8443`, or `*.example.com`
  for every name below it but not `example.com` itself. Addresses such as
  `10.0.0.1` aren't accepted. A bad entry allows nothing, and the pane says so.
- A profile's list adds to the one under `[sandbox]`. If only one of them has
  `allow_hosts`, that is the whole list. Without the key in either, nothing
  changes; an empty list (`[]`) allows no host. `allow_network = false` in either
  still means offline. Only this file sets the list, never a file in a project.
- It applies to panes started from then on, queue workers and checks included.
  A running pane keeps the list it started with, and its checks get the same one.
- macOS lets the pane connect to nothing but its own proxy, so this machine's
  localhost, your local network and everything unlisted are out of reach, also
  for a program that ignores the proxy settings. Nor can it listen, so a dev
  server or a test that opens a port on localhost doesn't start in it. If the
  proxy can't start, neither does the pane.
- What a sandboxed pane opens never reaches more than it does itself.

**A listed host can still receive data.** Anything the agent can read, it can
send to a host on the list: a package registry, a code host and a model's API all
take uploads. Cortland doesn't look inside the encrypted connection either, so a
listed host on a shared service (a CDN, say) may pass data to another site there.
List as few as you can, and avoid wide wildcards such as `*.googleapis.com`.

**What doesn't work.** Programs reach the hosts through an HTTPS proxy that
`HTTP_PROXY` and `HTTPS_PROXY` (and their lowercase forms) point to. Plain
`http://` addresses, SSH (so `git@github.com:` remotes), and programs that ignore
those variables get nothing. A proxy your own network needs isn't supported, and
Cortland doesn't start the site of such a pane's proof.

Hosts each agent needs:

| Agent | To work | To sign in | Optional |
|---|---|---|---|
| Claude Code | `api.anthropic.com`, `platform.claude.com` (renews the login) | `claude.ai` | `mcp-proxy.anthropic.com` (claude.ai connectors), `downloads.claude.ai` (updates, plugins) |
| Codex, ChatGPT login | `chatgpt.com`, `auth.openai.com` | `auth.openai.com` | `ab.chatgpt.com` (metrics) |
| Codex, API key | `api.openai.com` | | |
| Antigravity (`agy`), personal account | `daily-cloudcode-pa.googleapis.com`, `www.googleapis.com`, `oauth2.googleapis.com` (renews the login) | `accounts.google.com`, `antigravity.google` | `aicode.googleapis.com` |
| Pi | its provider's: `api.anthropic.com`, `api.openai.com`, `chatgpt.com` or `generativelanguage.googleapis.com` | Anthropic: `platform.claude.com`, `claude.ai`. OpenAI: `auth.openai.com`. Google: `accounts.google.com`, `oauth2.googleapis.com` | `pi.dev` (version check) |

Sign in before you limit a pane, as the sections above say for each agent: most
sign-ins end with the browser calling back to `localhost`, where such a pane can't
listen.
Agents change their hosts now and then. If one stops working after an update,
look at what its pane was refused.

**What was refused.** The label at the top of a sandboxed pane says how far its
network goes: open, listed hosts, or offline. Once a host is refused it says how
many were. Click it to see each host, its port, how often it was refused, and the
`allow_hosts` line that would allow it, to copy into `config.toml`. Nothing else
of a request is kept, and only the 50 hosts refused last. `cortland-ctl pane
sandbox-info` prints the same. An agent can read it, but only you can add a host,
and it counts for panes started after that.

## Keyboard Shortcuts

A few of the most-used ones; the full, always-current list is in the app
via `⌘K` ("Keyboard Shortcuts").

| Shortcut | Action |
|---|---|
| `⌘T` / `⌘W` | New tab / close tab |
| `⌘1`–`⌘9` | Switch to tab by number |
| `⌘D` / `⇧⌘D` | Split right / split down |
| `⌘[` / `⌘]` | Focus previous / next pane |
| `⇧⌘E` / `⇧⌘G` / `⇧⌘F` | Files / Changes / Search panel |
| `⌘P` / `⇧⌘P` | Quick open / command palette |
| `⇧⌘J` | Jump to the next agent that needs attention |
| `⇧⌘↩` / `⇧⌘⌫` | Approve / reject the oldest edit waiting for review |
| `⇧⌘M` | Markdown: switch an editor pane between reader and editor |
| `⇧⌥F` | Format the document in an editor pane with the project's formatter |
| `⌃⇧S` | Session Recall: find, preview, and resume past agent sessions |
| `⌘B` | Toggle sidebar |
| `⌘=` / `⌘-` / `⌘0` | Zoom in / out / reset |
| `⌘,` | Preferences |
| `` ⌃` `` | Toggle the arcade panel (opt-in, see below) |

## Extras

Optional modules, all off by default. Enable them in Preferences ▸ General
or per section in `~/.config/cortland/config.toml`.

**Arcade** (`[arcade] enabled = true`): a floating panel of mini-games for
the dead time while agents churn, in the spirit of Ghostty's and iTerm2's
quick-terminal windows. `` ⌃` `` toggles it; hiding pauses the game and
everything is remembered across toggles and app relaunches in
`~/.config/cortland/arcade.json`. Games are self-contained modules behind
an `ArcadeGame` protocol, with a picker in the panel. Use the always-visible
**How to Play** button or press **⌘?** for directions in any game. A handful
so far:

- **Blocks**: a falling-blocks classic. Ghost piece, hold, 7-bag, levels.
- **Depth Ladder**: an endless tower of picross-style deduction puzzles,
  built for 90-second check-ins between agent runs. Floors grow from 5x5
  to 15x15 as you descend; your permanent stat is your depth. Wrong fills
  cost one of three mistakes; a failed floor burns one of three daily
  lanterns, and at zero the tower goes dark until midnight. Every puzzle
  is generated solvable by pure line logic, never guessing.
- **Two Lines**: the opposite of a game — a palate cleanser. Each open
  shows one gentle prompt ("a sound you can hear right now") and a small
  text box; write a line or two, or don't. Each entry adds one quiet bend to
  a pair of lines that keeps evolving without a count or finish. Entries append to
  `~/.config/cortland/two-lines.md`, a plain markdown journal you own.
  No scores, no streaks, no fail state; drafts survive closing the panel.
- **The Grove**: a bonsai in text that grows very slowly in real time, one
  tick per three hours you are away, capped so a week off is a pleasant jump
  rather than a stranger. Open it to prune a branch, bend one a few degrees,
  plant a seed, or just look; it cannot die and there is no right shape.
  Three species as moods (pine, maple, willow); plantings and clearings are
  logged to `~/.config/cortland/grove.md`, a plain markdown file you own.
- **The Walk**: an endless procedural landscape strolled a few steps at a
  time, described in spare field-notebook prose. Space takes a step; biomes
  drift along a plausible map, weather shifts on a slow chain, and now and
  then there is a small finding: a gull's feather, a worn coin, a fox skull.
  No destination and no counter to fill. Findings and each new place accrue
  in `~/.config/cortland/the-walk.md`, a plain markdown journal you own.
- **Slow Cartography**: mapping a generated coastline by hand, a few pen
  strokes per visit. Drag to survey; the world is invisible until you draw
  it, so the chart is only ever what you have traced. Name a bay whatever you
  like, sketch in a hill, watch the shoreline emerge where land meets sea.
  The pen holds a little ink per visit and refills on open; nothing counts
  down. Export sheets to `~/.config/cortland/atlas.md`, an atlas you own.
- **The Pond**: cast a line, go back to your agents, reel in whenever you
  wander back. The waiting you were already doing is the only resource: the
  longer a line has been out, the stranger the pool of things that may be on
  it. Nothing is decided while you are away, so nothing can be missed; every
  reel-in lands something, even after ten seconds. No timer, no bar, no fish
  that gets away; the bobber just rides a little lower. Catch and release,
  with the keepsake in `~/.config/cortland/pond-almanac.md`, a plain markdown
  file you own.
- **Loom**: a small grid of thread fragments, each turnable in place. Turn
  them until every thread meets its neighbor and nothing frays into the void,
  and the panel resolves into closed, quiet loops. No clock, no par, no wrong
  move; any closed arrangement counts, and a half-turned panel keeps exactly
  as you left it. Each settled panel weaves one row of cloth into
  `~/.config/cortland/loom-tapestry.md`, a bolt per month, a plain markdown
  textile you own.
- **Night Sky**: one invented sky per evening, seeded so tonight is the same
  sky every time you look and tomorrow is a new one. Connect a few stars
  however you like, name the shape, and it settles onto the sky. Nothing is
  solved and nothing is scored: there is no right constellation, only the one
  you noticed. Watching the slow twinkle and linking nothing is a whole way to
  play, and a night you never opened is not a night you missed. Named shapes
  are sketched into `~/.config/cortland/star-almanac.md`, a plain markdown
  almanac you own.
- **Journal**: bounded writing prompts, the inverse of supervising an agent:
  notice, write, finish. Pick a door (clear my head, make something, reflect)
  and get one prompt with a size, which is a promise of closure rather than a
  target. The meter measures space used, never time; there is no clock, no
  minimum, and past the limit it just stops filling while your words keep
  landing. Writing nothing is a whole way to play, and a draft survives
  closing the panel. Entries append to `~/.config/cortland/journal/`, one
  plain markdown file per month that you own.

## Pane Automation (`cortland-ctl`)

Scripts and agents control Cortland through `cortland-ctl`, which talks to a
Unix socket. That socket is at
`~/.config/cortland/cortland.sock`, outside whatever repo an agent is working
in, so under either Auto approval mode a sandboxed agent may ask before
reaching it — the workspace boundary doing its job. Full access is the mode
with no boundary to cross.

```bash
# Discover panes and the caller's own pane
cortland-ctl pane list
cortland-ctl pane current

# Split and launch a process without changing UI focus
cortland-ctl pane split "$CORTLAND_PANE_ID" \
  --direction right --cwd "$PWD" --no-focus --exec claude

# Fan an agent out onto its own git worktree (created if needed)
cortland-ctl pane split "$CORTLAND_PANE_ID" \
  --worktree feature/login --no-focus --exec claude

# Control a pane, then block on it and read once (never poll in a loop)
cortland-ctl pane run "$PANE_ID" "Review the API error handling"
cortland-ctl wait agent-status "$PANE_ID" done --timeout 600000
cortland-ctl pane read "$PANE_ID" --source visible --lines 60

# Need history rather than a progress peek? Read the scrollback transcript, and
# pass the cursor it prints back as --since so the next read is only the delta.
# On a pane running an agent CLI or any other full-screen program, this is the
# scrollback from before it started plus the screen as it now stands
cortland-ctl pane read "$PANE_ID" --source recent --lines 200

# Subscribe to a live JSONL event stream: agent-state transitions,
# command completions, and edit-approval decisions
cortland-ctl events --follow
```

`pane split --worktree <branch>` resolves the git repo containing the source
pane, creates (or reuses) a worktree for that branch in a sibling
`<repo>.worktrees/<branch>` directory, and opens the new pane there.

### Claude/Codex Agent Status Hooks

Cortland can drive tab status indicators from Claude Code and Codex
lifecycle hooks, which is more reliable than parsing terminal text. Opt in
either from the app (**Preferences → Agents**, one button per agent) or, from a
source checkout, with:

```bash
scripts/install-agent-status-hooks
```

This builds `cortland-agent-status`, installs it to `~/.local/bin`, installs the
`cortland-panes` skill for each agent, and adds hooks to
`~/.claude/settings.json` and `~/.codex/config.toml` (`UserPromptSubmit` → busy,
`PermissionRequest` → ready, `Stop` → done). Restart open Claude Code/Codex
sessions after installing.

That is a one-time opt-in, and the only time you run it by hand. Keeping it
current afterwards is the upgrade path's job.

### Shipped skills

- **`cortland-panes`** (always installed with an agent integration): teaches
  the agent to open and read panes, run workers, and coordinate tasks through
  `cortland-ctl`.
- **`delegate`** (installed with each agent integration; turn off in
  Preferences → Agents or with `[skills] delegate = false`): hands a task to one worker agent in a split pane
  as a Cortland task, then independently reviews the diff and checks before
  accepting. Only runs when you ask; each delegation starts a second agent
  session. Cortland marks the copies it installs and never overwrites or
  removes a `delegate` skill directory you already have.
- **`second-opinion`** (installed with each agent integration; turn off in
  Preferences → Agents or with `[skills] second-opinion = false`): say "get a
  second opinion" and the agent hands its conclusion and the code behind it to
  another agent (a different model or CLI) in a split pane, reads back its
  verdict, and weighs each point itself. Only runs when you ask; each review
  starts a second agent session. Like `delegate`, Cortland never overwrites or
  removes a `second-opinion` skill directory you already have.

## Agents Keep Running When You Quit

Terminals run in `cortlandd`, a small background process that ships inside the
app. Quit Cortland, update it, or have it crash, and your agents and commands
keep working; the next launch reopens their panes with the output you missed.
Closing a pane or tab still ends what runs in it.

- **Idle shells end on quit.** A shell at its prompt ends, along with any
  background jobs it started (`npm run dev &`). Run what should keep going in
  the foreground.
- **Quitting asks** whether to keep or end what's running. Ending ends every
  session in `cortlandd`, workers with no pane included; to end just one,
  close its tab.
- **To make ending everything the default**, set `keep_running_on_quit = false`
  under `[sessions]` in `config.toml`.
- **End All Sessions**, in the command palette, ends every agent and command
  in `cortlandd`, after asking.
- **While Cortland is quit**, agents can still finish tasks together, and
  `cortland-ctl` works except for commands that need the window, such as
  reading a pane.

To turn it off and run terminals inside the app, start Cortland with
`CORTLAND_DAEMON_PANES=0` in its environment (`launchctl setenv
CORTLAND_DAEMON_PANES 0` sets it until you log out). A build run from `.build`
leaves it off unless that variable is `1`.

### Remote hosts

Cortland can open a window whose terminals and agents run on a Linux machine
you reach with `ssh`:

```sh
/Applications/Cortland.app/Contents/MacOS/Cortland --remote buildbox
```

Or choose **Connect to Remote Host** in the command palette, which lists the
hosts in `~/.ssh/config` and those in `config.toml`:

```toml
[[remote.hosts]]
name = "buildbox"
host = "alice@buildbox.local"
remote_bin = "/usr/bin/cortlandd"  # when it isn't on the host's PATH
```

`ssh` must connect without asking for anything. The host needs `cortlandd`, which
comes with Cortland for Linux. If a Linux host (x86_64 or aarch64) has none,
Cortland offers to install it: it asks first, then downloads it, checks it, and
puts it in `~/.local/share/cortland/remote/` there, and changes nothing else. It
needs no admin rights. Each install, update and removal is logged to
`~/Library/Logs/Cortland/remote-install.log` on the Mac. It never offers this for
a host with a `remote_bin`.

When the `cortlandd` that Cortland installed is older than the one it comes with,
a new window offers to update it. What runs on the host keeps running, and
**Not now** connects with the older one. **Always update on this host** sets
`always_update = true` for the host in `config.toml`, and later windows update it
without asking. Cortland never updates a `cortlandd` from a package, or one that
`remote_bin` names: it only says when that one is older.

To remove the `cortlandd` that Cortland installed, choose **Remove cortlandd
from** the host in the menu of its name beside the tabs, or in the command
palette. It says how many sessions run there and asks first, then stops them,
deletes `~/.local/share/cortland/remote/` on the host, and closes the window.

Each host has one window, with its own
icon in the Dock. Closing it leaves everything on the host running, whatever
`keep_running_on_quit` says, and opening it again brings back the tabs and
splits. Closing a pane or tab ends what runs in it.

If the connection drops, or the Mac sleeps, the window keeps its last screens
and reconnects by itself, then shows what was printed meanwhile. Until then it
ignores what you type, and approvals can't be answered. **Reconnect Now** in the
banner, or in the menu of the host's name beside the tabs, tries at once.

If a window on another computer has the host's sessions, the new window asks
before it takes them over. The other one is then paused: it keeps its last
screens and ignores what you type, until you choose **Take back here** there.
Nothing is stopped, and closing a paused window or its panes ends nothing on
the host.

Or choose **Attach alongside**, and both windows stay live on the same terminals
and agents. The window that last typed in or focused a pane sets its size. In
the other one the terminal keeps that size, and a badge under it says whose it
is. Beside the host's name you see how many windows are attached. A session that
another window starts is listed at the top of the Agents panel, with **Open
here**. Approvals show in every window, and the first answer counts. Closing a
tab ends its session for every window; closing a window leaves it to the others.
The host keeps the approval mode: a window shows it, and changes it only when
you do.

Panes, the Agents panel, notifications and edit approvals work as they do
locally. The Files, Search, Changes and Queue panels, the editor, Quick Open,
session recall, checks, and pasting or dropping images aren't available in a
remote window.

## Remote control

`cortland-api` lets an app on your phone, a homelab service, or a script
watch and drive Cortland over [Tailscale](https://tailscale.com). It's off by
default. It speaks the control socket's own protocol over HTTP, so there's no
second API to learn:

| Route | What it does |
|---|---|
| `POST /v1/command` | One control-socket request as JSON (`{"action":"agent_summary"}`); the reply is the socket's, unchanged. |
| `GET /v1/events` | Server-sent events: agent state changes, commands, edit approvals. Optional `pane_id` and `type` filters. |
| `GET /v1/health` | Whether Cortland is running. |

`agent_summary` is the call meant for a phone: each agent's state, session
title, repo and branch, last reply, and, while it's waiting, its question with
the numbered choices and what it's asking to run. Answer it with
`pane_send_key` or `pane_send_text`, and answer edit approvals with
`approval_list` and `approval_resolve`.

To turn it on, connect the Tailscale app, then switch on **Preferences →
Remote → Enable remote API**. The page shows the address once it's running,
and the command that prints the token. For Cortland in `/Applications`:

```sh
/Applications/Cortland.app/Contents/MacOS/cortland-api --print-token
```

Then, from another device on your tailnet (from the Mac itself it's refused),
with the token it printed:

```sh
curl -H "Authorization: Bearer <token>" http://<your-mac>.<tailnet>.ts.net:8443/v1/health
```

The address is plain `http://`: Tailscale encrypts everything between your
devices, and the API listens only on the Mac's Tailscale address, never on your
local network.

**Any device signed in to Tailscale as you that has the token can run
commands, which includes starting programs on this Mac, so keep those devices
locked.**

A request has to pass all of these:

- **Where it came from.** Not this Mac: its own addresses, the Tailscale one
  included, are refused. A sandboxed pane can reach your Mac's Tailscale
  address, and Tailscale would vouch for it as you; this refuses it.
- **Login.** Cortland asks Tailscale who is calling (`tailscale whois`). The
  login must be one of `[remote] allowed_logins`, by default the one this Mac
  is signed in with. Tagged devices are refused.
- **Origin.** Browser requests must come from an origin in
  `[remote] allowed_origins`. CORS preflights (`OPTIONS`) need no token, and
  allow the `Authorization` header.
- **Device token.** `Authorization: Bearer <token>`, compared in constant
  time. The token is kept in `~/Library/Application Support/Cortland/api-token`
  (mode `0600`), a folder no sandboxed pane can read. The same command with
  `--rotate-token` in place of `--print-token` replaces it, which unpairs every
  device at once.

Every command is logged to `~/Library/Logs/Cortland/api.log`.

The switch adds a launchd agent,
`~/Library/LaunchAgents/app.cortland.terminal.api.plist`, that starts
`cortland-api` when you log in and keeps it running while Cortland is quit.
Switching it off stops it and removes that file, so do that before you delete
Cortland. The Mac has to be awake: nothing can reach it while it's asleep.

## Upgrading

Two paths, each complete on its own:

- **From source**: `./build-app.sh && ./install.sh`. Having installed the app,
  `install.sh` refreshes the integration you already have: the `~/.local/bin`
  helpers, the `cortland-panes` skill, and the hook entries. It does that by
  re-running `scripts/install-agent-status-hooks` for you, against the app bundle
  it just installed, so there is no second release build. If you never opted in,
  it changes nothing and prints the one line telling you how.
  A build you made yourself is never replaced by an automatic update.
  It is offered a release only when that release's version number is higher than
  its own.
- **Installed .app**: launch it. On launch Cortland replaces any `~/.local/bin`
  helper that differs from the one this build ships (atomically, so a hook firing
  mid-swap never sees a partial binary), re-syncs the installed `cortland-panes`
  skill the same way, and adds any hook entry the contract has gained since you
  installed.

What Cortland will not do on launch is create something you never installed. A
helper you don't have is not written; a skills directory you don't have is not
created; an agent whose config never mentioned Cortland is not edited. The one
file that is yours rather than ours, `settings.json` or `config.toml`, is touched
only when an integration is already there and is missing part of the current hook
contract; a current one is never opened for writing. The corollary, stated
plainly: delete a single Cortland hook entry and the next launch puts it back,
because on disk that is indistinguishable from an install predating the entry.
Removing the integration, meaning all of Cortland's entries, is the way to opt
out, and that does stick.

Running from source with `swift run` deliberately skips all of this: a working
tree is a moving target, and a feature branch would otherwise overwrite your
installed helpers with whatever is on it. Re-run `./install.sh` (or
`scripts/install-agent-status-hooks`) after pulling instead.

If a pane's hook is still running a helper older than the app's wire protocol,
Cortland says so once in that pane, and logs it to
`~/Library/Logs/Cortland/Cortland.log`. The report is still honored: a stale
helper is a warning, never a rejection.

## Configuration

Cortland loads `~/.config/cortland/config.toml`, created with defaults on
first launch. Changes apply live; no restart needed.

```toml
[theme]
name = "catppuccin-mocha"    # catppuccin-mocha | catppuccin-latte | auto (follow macOS)

[font]
family = "Menlo"
size = 13
bold_is_bright = true

[cursor]
shape = "block"              # block | ibeam | underline
blink = true

[window]
padding = 8
opacity = 0.9
enable_blur = true

[approval]
mode = "ask"                 # ask | auto | review | bypass; auto/review are workspace-only
                             # auto-approval, bypass removes the boundary
auto_allow = []              # Claude/Pi desk: silently approve matches, even under ask
                             # or outside the project under auto/review
always_ask = []              # Claude/Pi desk: always review matches, e.g. [".env"]
worktree_auto_approve = false # Claude/Pi desk: approve edits inside the pane's worktree

[behavior]
scrollback_lines = 10000     # -1 for unlimited
scroll_on_output = false
scroll_on_keystroke = true
allow_hyperlinks = true
clipboard_write = true       # let programs copy to the clipboard (OSC 52)
mouse_autohide = true
audible_bell = false
restore_session = false      # true: reopen every tab and split at launch
confirm_close = true         # ask before Cmd+W / Shift+Cmd+W closes a tab or pane

[sessions]
keep_running_on_quit = true  # quitting leaves agents and commands running

[shell]
program = ""                 # empty = your login shell
args = []                    # for that shell, in panes with no command of their own
default_cwd = "~"            # where a new tab starts with no pane to take a folder from
integration = true           # load Cortland's shell integration into bash and zsh panes

[diff]
context_lines = 3            # unchanged lines around each change in an agent's edit
# font_size = 13             # changes pane diff text; unset follows [editor] font_size

[editor]
file_open_mode = "terminal"  # terminal ($EDITOR/nvim) | builtin (Cortland's editor pane)
font_family = ""
word_wrap = true
font_size = 13
show_hidden_files = false
live_reload = true           # follow files an agent rewrites; ask before dropping unsaved edits
markdown_read_mode = false   # true opens .md rendered; ⇧⌘M toggles either way

[sidebar]
font_size = 13               # text in the sidebar panels, 10-24

[remote]
enabled = false              # the remote API, for your other devices on Tailscale
allowed_logins = []          # Tailscale logins let in; empty = this Mac's own
allowed_origins = []         # web pages let in, e.g. ["https://homelab.example.ts.net"]
```

Drop custom theme palettes (same JSON schema as the built-ins) into
`~/.config/cortland/themes/`.

## Requirements

- An Apple Silicon Mac. Releases are arm64-only and do not run on Intel; the
  `LSMinimumSystemVersion` of 13.0 below is the OS floor, not an architecture.
- macOS 13.0+ (Ventura)
- Swift 6.2+ toolchain (Xcode 26+) to build from source

## Dependencies

- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm): terminal emulation
- [TOMLKit](https://github.com/LebJe/TOMLKit): config file parsing
- [SwiftTreeSitter](https://github.com/ChimeHQ/SwiftTreeSitter) + per-language
  tree-sitter grammars: editor syntax highlighting

## License

Copyright 2026 Travis Rodgers. [Apache License 2.0](LICENSE).
