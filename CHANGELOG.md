# Changelog

## Unreleased

## 1.1.1 (2026-12-25)

### New features

- **Preferences > Agents has a switch for the work queue.**

### Changed

- **⇧⌘J goes to the pane of the agent that needs you**, not only to its tab.

### Fixes

- **Continue in Fresh Session now sends its prompt to Codex**, instead of leaving it in its box.
- **Blue buttons in the queue**, such as + Add and Start runner, are the same size as the gray buttons beside them and no longer crowd the text next to them.

## 1.1.0 (2026-12-24)

### New features

- **Answer a queue worker's question in its item's drawer**, beneath the question, instead of in a dialog. When the lead or Ask an agent drafts a reply, the drawer shows who was asked, their advice in full, and the draft already in the answer box for you to edit and send. What you type stays while the queue updates. **Get a second opinion** asks another agent.
- **A second-opinion skill ships with each agent.** Say "get a second opinion" and another agent in a split pane reviews the conclusion. Turn it off in Preferences > Agents.
- **Mark each part of a proof fine or not fine**, with a note, in the proof window. Send it back tells the agent which parts to fix and which are fine. The window also links to the proof as the agent sent it and to each command's full output.
- **Fix with an agent** on a Queue card whose pull request conflicts with its target or fails CI opens an agent on the pull request's branch in a new tab, to fix it with you. It replaces Fix conflicts and Repair PR. When someone else pushed to the branch, Preview update shows what's there before Update PR pushes.
- **Re-run CI** on a Queue card whose check failed, or whose checks GitHub cancelled or never ran, so a flaky failure doesn't need a fix.
- **Update branch** on a Queue card whose pull request is behind its base.
- **Resume** on a queue item that timed out lets its worker carry on where it stopped.
- **One Open button** for a queue item shows its worker and reviewer together in a tab, also on a double-click. It opens headless workers too.
- **Queue cards show more**: each item's and stack's short id, such as "q9z7u", and the pull request's number, such as "PR #37 open", on every card and row that has one.
- **The Queue draws a dashed line from an item to its fixes**, and from a fix to its own fixes. The key in the full tab shows it.
- **Notifications for the queue.** With notifications for agents that need input on, Cortland tells you when a queue item needs you, such as a worker's question or a review, and when a stack or item is ready for its PR or has a fix to push. Clicking one shows the worker's pane or the queue.
- **A queue item's `budget_usd`** stops its worker once its estimated cost reaches it, and the item goes to review.
- **Restarts bring back more.** Split tabs come back with the same arrangement and sizes, and files open in the editor come back in their place in the split.
- **Sidebar text size.** `[sidebar] font_size` (10 to 24, default 13), or Preferences → Editor → Sidebar Text Size, sizes the text in the Files, Search, Agents, Changes and Queue panels. It applies right away.
- **"Prove it" sends a proof card in Codex too**, when you work with it directly, as it does in Claude Code.
- **More `config.toml` settings work**: `[shell]` (`program`, `args`, `default_cwd`), `[diff] context_lines`, the `[cursor]` settings, `audible_bell`, `mouse_autohide`, `allow_hyperlinks` and `scroll_on_keystroke`. They apply to open panes.

### Changed

- **New output no longer pulls you to the bottom** of a pane while you're scrolled up. Set `scroll_on_output = true` to go back to that.
- **The terminal bell is silent** unless you set `audible_bell = true`, and typing hides the pointer until you move the mouse unless you set `mouse_autohide = false`.
- **Auto asks before an agent edits a file outside its project.** List folders in `auto_allow` to leave them out of that. The approval card in the Agents panel says why it's asking and which folder the file is in, and Approve and remember… replaces the remember menu.
- **Finished queue runs are removed 14 days after they finish**, with their reports and evidence but not their branches. Set `retain_days = 0` under `[queue]` to keep them.
- **Agents no longer ask you to approve files they write while building proof**, and keep those files out of your repository.
- **Proof from a worker whose pane has closed** stays on its lead's row in the Agents panel, named for the worker and the task.
- **View/Edit Raw Config** in Preferences opens `config.toml` in a new tab or the built-in editor, instead of typing a command into the active pane.
- **When files change while checks run and the checks fail**, Cortland asks you to run them again instead of sending the failures to the agent.
- **Time a queue worker spends waiting its turn to run checks** no longer counts toward the item's timeout.

### Fixes

- **Quitting and choosing to keep sessions running now keeps them.** Before, macOS ended them a few seconds after the app quit.
- **Fixed a rare crash** when closing several terminal panes at once.
- **Text sent to Codex is sent**, instead of being left in its box: review comments, editor selections, `cortland-ctl pane run` and agent mail.
- **Changing a setting in Preferences** keeps your comments, and settings Preferences doesn't show, in `config.toml`.
- **A `config.toml` that leaves out keys or sections loads**, with defaults for the rest, and whole numbers such as `opacity = 1` load too. A setting of the wrong type is ignored on its own instead of the whole file.
- **Splitting a pane in an open tab** uses your latest `config.toml`.
- **A home folder that's a git checkout** no longer makes Auto ask about every edit in the folders under it.
- **A queue worker stopped by an API error**, such as a lost connection, shows as blocked with the error instead of running forever. A question that starts with "API error" goes to its lead like any other.
- **Preview update and Update PR work** when someone else pushed to the branch, and queue pushes wait up to 30 minutes for a slow pre-push hook.
- **After you accept a fix with Update PR**, a commit you later make on that branch is no longer shown as part of the fix.
- **`cortlandd` refuses Update branch** while a fix is under way or the pull request is being published, and a fix while the branch is being updated.
- **A Queue tab left open drops a card whose PR merged**, even when your main had the merge first. Updating a branch on github.com no longer reads as changed outside Cortland.
- **A queue item's lists keep entries** that contain a comma or " # " when saved.
- **When a stack can't be fully saved** to the queue, such as on a full disk, none of it is added.
- **An agent's report or a system reminder that quotes "prove it"** no longer tells your agent to send a proof card.
- **A lead reads proof with no checklist as "needs_a_look"**, not "verified".
- **A proof's text check never reads a password field**, and checking the value of something that isn't a form field fails at once with the reason.
- **Unstaging works** in a repository with no commits yet.
- **Pi loads Cortland's queue skill** without a warning, and agents see the whole description of the panes skill.
- **Blue buttons in the queue and Agents panels** are the same size as the gray buttons beside them, with their text centered.

## 1.0.0 (2026-12-20)

### New features

- **The work queue (⌃⇧Q).** Write down tasks, one at a time or as a stack, and Cortland runs each in its own worktree, runs your checks, has another agent review it, and brings it back for you to accept or send back. It opens the pull request when you ask and tracks its CI. The panel opens in the sidebar or as a full tab. `[queue] enabled = false` turns it off.
- **Plan work for the queue with an agent**, or say "add it to my queue" in a conversation. Agents propose, and you decide what runs. `cortland-ctl queue` does the same from a script.
- **Proof cards.** A delegated worker shows that its work does what you asked. Cortland runs its commands and takes its website screenshots itself, and says which parts it verified. Claude Code, when you work with it directly, sends proof when you ask: say "prove it". Codex gets this in a later update.
- **The risky change alarm** warns you when an agent's changes include a leaked key, an edited git hook or CI file, a new install script, or weakened tests. `[alarm] enabled = false` turns it off.
- **Headless workers.** `cortland-ctl task spawn --headless` runs a worker with no pane. It has a row in the Agents panel: click it to look in, or keep it as a tab.
- **Evidence in the queue.** A queue item's details show the screenshots, logs and other files its worker saved to show its work.
- **Guided first run.** A short checklist finds your agents and connects them. **Show First-Run Setup** in the command palette opens it again.
- **`Cortland doctor`** and Preferences → About → Copy diagnostics give a report that's safe to paste into an issue.
- **Remove an agent's hooks** from Preferences → Agents, with a preview of what changes.
- **Accept or reject the oldest waiting edit** from the keyboard, with ⇧⌘↩ and ⇧⌘⌫.
- **The editor opens images** as pictures.
- **Later updates can keep your sessions running.** From 1.0 on, a new version's `cortlandd` takes over the running sessions. Sessions started in 0.14.0 or earlier can't be handed over.

### Changed

- **`restore_session` is now off by default.** Sessions still running come back either way. Set it to `true` to reopen every tab and split.
- **Checks don't run again** when no file or command has changed since they last passed.
- **Session Recall goes to a session that's still running** instead of resuming a copy.
- **The quit dialog** says which agents are working, idle, or need you.
- **Stop All Sessions** is now End All Sessions.
- **The Queue is easier to read**: sections have room, each card has one main button, and loose items are laid out like tracks.

### Removed

- **`cortland-mcp`.** Use `cortland-ctl` instead.
- **The commit message generator.**

### Fixes

- **Shifted punctuation** types correctly in programs that use the Kitty keyboard protocol.
- **Closing a tab or pane with its X** respects `confirm_close`.
- **Reports, questions and messages from workers** reach the lead agent once.
- **Messages from other agents** wait while an agent is asking you something, instead of answering it.
- **An agent running inside another agent's pane** no longer changes that pane's status.
- **Editing a file marked skip-worktree or assume-unchanged** no longer reuses an old passing check.
- **Tabs with splits** come back split when their sessions are reopened after `cortlandd` stops.
- **A changes pane whose folder was removed** says so, instead of showing git's error.

## 0.14.0 (2026-12-08)

### New features

- **Tasks keep going when Cortland quits.** Tasks, messages between agents, and worktree commands now run in `cortlandd`, so a lead and its workers can finish a task with the app closed. Workers stay linked to their lead when it reopens, and open tasks come back if `cortlandd` restarts.
- **`cortland-ctl` works while Cortland is closed**, except for commands that need the window, such as reading a pane. Agent status and edit approvals carry on too, with the new `cortland-ctl approval list`, `accept`, and `reject`.
- **One Changes panel (⇧⌘G)** replaces Git and Worktrees. Pick a worktree to see its files, commits, checks, and pull request, and to commit, merge, or remove it. It follows the focused pane until you pick one.
- **A worktree without its own `.cortland/verify.toml`** uses the main checkout's.
- **Session Recall shows the last thing you asked** on each row, searches it, and lists the sessions you used most recently first.
- **Quitting asks whether to keep or end your sessions** when agents or commands are running: Cancel, Quit and End Sessions, or Quit and Keep Sessions. `keep_running_on_quit` picks the default. It now asks about idle agents too, unless `confirm_close` is off.
- **Session Recall previews the selected session** beside the list: its last four exchanges. The panel is bigger to fit it; make it narrow and the list has it to itself.
- **The session transcript (⌘↩) follows the selection** beside the list, opens at the end, and leaves the keyboard in the list. ⌘↩ again closes it.

### License

- **Cortland is now licensed under Apache 2.0.** Releases up to 0.13.0 stay MIT.

### Fixes

- **A message from another agent waits for a prompt you haven't sent**, even if you quit and reopen Cortland.
- **The Pull button works when both sides have new commits.** It merges unless your git config says otherwise.
- **Clicking a file in the Changes panel** shows that file, instead of leaving the changes pane on This turn.
- **Committing with nothing staged** says so, instead of reporting a failed commit.
- **The Changes panel** no longer wastes space on checks and buttons.
- **A task worker's checks wait until it reports**, instead of running after each of its turns and holding up its own builds. Workers are told to build and test with `cortland-ctl verify --wait`.
- **Open PR never pushes to the base branch.** A branch made from `origin/main` could push its commits to `main`.
- **An agent in a worktree inside its repository's folder** no longer counts as the main checkout's.
- **Long paths in the changes pane's file list** stay on one line in a narrow pane, instead of wrapping over the next row.
- **The changes pane's top buttons** move to a second row when the pane is narrow, instead of overlapping each other and the close button.

## 0.13.0 (2026-12-06)

### Fixes

- **Closing a pane ends a program that ignores the hangup**: one running in front of a shell kept running unseen once the shell had exited.
- **A terminal opened just as an idle `cortlandd` exits** now starts a new one, instead of running in the app and ending when Cortland quits.

### Removed

- **The Hosts panel is gone**, and with it ⇧⌘H. Run `ssh` in a terminal instead.

## 0.12.0 (2026-12-06)

### New features

- **Agents keep running when Cortland quits.** Terminals now run in `cortlandd`, a background process inside the app, so quitting, updating, or a crash no longer ends your agents and commands. The next launch reopens them with the output you missed. Idle shells still end on quit, including any with background jobs. `[sessions] keep_running_on_quit = false` ends everything on quit, Stop All Sessions in the command palette ends everything now, and `CORTLAND_DAEMON_PANES=0` turns it off.

### Fixes

- **Closing a pane ends what runs in it**: an interactive shell ignored the SIGTERM it got, so a closed pane's shell and agent kept running unseen until the app quit.
- **Agents' messages are no longer held for typing that is gone**: with Claude Code's Kitty keyboard protocol on, clearing your text with Esc, Ctrl+C, or Ctrl+U never released a waiting message, and neither did deleting it. `cortland-ctl send` now says when its message is held.

## 0.11.0 (2026-12-05)

### New features

The Mac catches up on the Linux app's latest work, with the same control-socket contract.

- **The Agents panel is an inbox.** One row per agent, sorted by what needs you (asking, approval waiting, failed, done, working). A task's workers sit under their lead, and each row shows a context meter, its turn count, and a link to the files it changed. Ctrl+Shift+A opens the panel with the keys in the list, and the rail badge counts agents that need you plus pending approvals.
- **Pull requests through the GitHub CLI.** No tokens are stored. The Git panel has a Pull Request section and the changes pane a PR button. Open PR drafts the title and body from the branch's commits, offers Draft, and pushes first when it needs to. The section shows the PR's state, its CI checks, and the review decision, and sends failed checks (with the end of their logs) or review comments to the agent.
- **Checks after every turn.** The commands in `[verify]` in config.toml and the repo's `.cortland/verify.toml` run after a turn that changes files. A `verify.toml` that came from a remote asks before it runs. Results show beside the diff, in the Git panel, and on the agent's row, with Send Failures to Agent. `cortland-ctl verify` runs them on demand. The Checks label names the file the commands come from, and a click opens it.
- **Up to 16 panes a tab**, up from 4. A split too small to use is refused.
- **The delegate skill ships with Cortland** and installs beside cortland-panes. Preferences → Agents turns it off.
- **Session search includes Pi sessions.**
- **Releases carry a SHA-256 for each DMG**, which the one-line install and the Homebrew cask check.

### Fixes

- **`cortland-ctl wait children` no longer fails at once** with "Cortland is not responding": the server read the client's half-closed write side as a hang-up and dropped the wait.
- **A worker's exit code reaches its lead as the real code**: SwiftTerm passes waitpid's raw status, so exit 3 arrived as 768.
- **This turn shows a working agent's edits while it works**: with a lead following a worker, the scope picked the lead's finished turn instead of the worker's live one.
- **Wrapped diffs size correctly after switching scope or refreshing**, which also fixes a layout loop that likely ran Cortland out of memory with the changes pane open.
- **The changes pane's scope control** (Uncommitted / This turn / This session) no longer gets squeezed to nothing in a narrow pane.
- **Removing a clean worktree says Remove**, and the dialog names any unmerged commits the branch keeps.

## 0.10.0 (2026-11-30)

### New features

Six features from Cortland for Linux, with the same control-socket contract, so `cortland-ctl`, skills, and scripts behave the same on both.

- **Pane names and short ids.** Every pane shows a short id (`#482`) on its tab or pane header and can be named. Any command that takes a pane accepts a short id, a name, or a single-pane tab's title. Ids and names are kept in the session.
- **Workers that report back, and tasks.** `cortland-ctl run`, `send`, and `wait children`; `task new/spawn/status/note/accept/close/done`, `ask`, and `report`. The calling pane comes from the socket's peer process. Messages wait while you are typing and never go to a bare shell. Panes show task headers, and the Agents panel lists each task's workers.
- **AI commit messages.** A Generate button in the Git panel drafts a message with local Ollama, or the Claude or Codex CLI with tools off, within 60 s (`[commit_message] provider`).
- **Session titles in the Agents panel.** Telemetry reports carry the session's log, and each session is titled once from the Session Recall cache, the agent's own title, or local Ollama.
- **Worktree merge feedback.** The Worktrees panel shows progress and a clear result, offers Stage all, commit, and merge with a drafted message, and offers to remove the worktree after a merge.
- **Antigravity (agy) as a fourth agent.** Hooks and skill install, status (questions report ready; Stop stays busy while background work runs), token telemetry, the edit gate, approval modes, Session Recall, and handoff.

The cortland-panes skill now matches the Linux one.

### Fixes

- **The editor no longer crashes when scrolling an open file**: AppKit reads the clip view's document view from a background queue when a scroll begins, and the override Cortland had on that property asserted the main actor under Swift 6.
- **The approval desk keeps parked edits**: the edit-gate hook half-closed its socket after sending, the app read that as the hook exiting, and every parked edit was withdrawn within milliseconds. The hook now keeps its write side open while it waits.
- **Telemetry prices the current Claude models**: Opus 5.5, Sonnet 5.5, and Haiku 5.5 showed no cost, and Fable 5.2 was billed at the Fable 5 rate. Models with cheaper cache reads carry their own cache-read rate.
- **Worktrees panel**: the primary checkout is the first non-bare worktree, not the active linked one, and merge messages are scoped to it. Commit messages you typed are no longer overwritten, and merge spinners stay with their own repo.
- **Worker messages arrive in order**: sequential deliveries no longer interleave before Enter, `wait children` drops waiters when the client disconnects and emits a closed event when a worker pane closes, and `cortland-ctl events` and `wait event` exit 1 on a server rejection.
- **Tasks are harder to misuse**: task notes are authorized, symlinked `.cortland/tasks` folders are rejected, `task new` rejects a trailing `--title` with no value, `task close` rejects unknown flags, and `ask`/`report` warn when a message is not delivered.
- **agy status and telemetry**: a question stays busy instead of flipping back to ready, null input tokens are ignored, and an unreadable `hooks.json` is never overwritten.
- **Session titles and Session Recall**: dangling symlinks and NUL bytes in session paths are rejected, cache updates are locked, and agy entries refresh when their database changes.
- **Commit message generation** falls back to Ollama `--think=false` when needed and only lists the backends it tried in an error.
- **Tabs and panes**: a single-pane tab shows the pane name beside its short id, split headers are cleaned up when a split bails out and redraw on theme change, and Rename Pane is hidden on non-terminal tabs.

## 0.9.0 (2026-11-23)

### New features

- **The editor follows files that change on disk.** An agent appending to a note, git checking out a branch, a formatter rewriting a source file: an open editor pane with no unsaved edits now reloads in place, keeping the caret and scroll position, and staying pinned to the bottom when that is where you were reading. A pane that does hold unsaved edits shows a bar offering Reload or Keep Mine instead of guessing, and the existing save-time overwrite check still protects whatever you keep. Watching is the same FSEvents stream git state already uses, one per open file's directory, with a single stat per burst. `[editor] live_reload = false` (Preferences ▸ Editor) turns it off and restores the old behavior.
- **Format Document.** `⇧⌥F` in an editor pane, the Format control in its corner, or "Format Document" in the command palette runs the buffer through the formatter the project already uses and applies the result as a single undoable edit, leaving the caret where it was and the file unsaved. Cortland bundles no formatter: Prettier (JS, TS, JSON, CSS, HTML, Markdown, YAML) is taken from the nearest `node_modules/.bin` and then from your shell's `PATH`; `swift-format`, `rustfmt`, `gofmt`, and `ruff` or `black` from your `PATH`. The tool runs from the file's directory so the project's own config applies. A missing formatter or a syntax error it reports shows in an alert and the buffer is left alone. When Prettier finds no config file above the file, the document is formatted with Prettier's defaults and an alert suggests adding a `.prettierrc` to the project or your home folder (once per launch).
- **Markdown read mode.** A `.md` file in an editor pane can now render for reading: headings, lists, quotes, code blocks with a full-width fill, tables as monospaced rows, links, local images, and `[[wikilinks]]`, in a centered column that caps at a readable width. `⇧⌘M`, the palette, or the Edit control in the corner switches to the editor and back; the buffer is shared, so switching to read shows unsaved edits and a live reload re-renders the page. Links to neighbouring files open in the same pane, so a folder of notes reads like a small wiki. Rendering is Foundation's own Markdown parser into a plain NSTextView (no web view, no new dependency), so find, select, and copy behave as in the editor. Markdown opens in the editor by default; `[editor] markdown_read_mode = true` (Preferences ▸ Editor) opens it rendered instead.
- **The file tree can be refreshed by hand.** Right-click anywhere in the Files panel (a row or the empty space under it) for Refresh, or run "Refresh File Tree" from the command palette. Collapsing and re-expanding a folder now re-reads it too, so a folder that changed while it was closed shows what is on disk instead of the listing cached when it was first opened. The FSEvents watcher still does this on its own; these are the fallbacks for when it did not.
- **Extensions.** A sidebar panel and command palette entries for another tool (Docker, a cloud CLI, an internal service) no longer need Swift inside Cortland. An extension is a folder with a manifest (`extension.toml`) and one executable in any language; Cortland runs it as a separate process and draws the JSON it prints, so a broken extension cannot take the terminal down. A panel has sections and rows, actions on a row or on the panel (with an optional confirmation, a menu of items, a folder picker, or a hover button on the row), and an action answers with what Cortland should do next: open a terminal tab running a command, open an http(s) link, or copy text. Each extension lives in its own git repository. Install from URL in Preferences ▸ Extensions (or `cortland-ctl extension install`) clones it and checks the manifest without running its code; extensions start disabled, and enabling, disabling, updating, and removing take effect live. `docs/extensions.md` is the guide for authors.
- **The changes pane is a review tool.** It follows the repository live, swaps in only the sections that changed, and keeps your place. Line numbers and +/- marks are drawn in a gutter beside the code, so copying a diff yields clean code. File sections collapse, carry a Viewed checkbox that clears itself when the file changes again, and start collapsed for lockfiles and diffs over 500 changed lines. With two or more files the pane opens with a file list (totals, status marks, line counts) that scrolls to a file on click, and the top bar has Collapse All. The diff uses the editor's font and size. Branch diffs ("Changes vs main" in the Git sidebar) open here too, and the old single-file diff pane is gone.
- **Review from the keyboard.** In the changes pane, `j` and `k` walk the change blocks, `J` and `K` the files, `v` toggles Viewed and moves to the next unviewed file, `x` collapses, `s` stages or unstages, and `o` opens the file. The keys are listed in the shortcuts panel.
- **Comment on diff lines and send them to the agent.** `c` on a selection or the current change block, or a click in a line's gutter, attaches a note to those lines. A bar at the bottom counts the notes and sends them as one prompt, with each file, line, and quoted diff, to the agent working in the repository (a menu when there are several, the clipboard when there are none). A refresh never deletes a comment.
- **See what one turn or one session changed.** When a hooked agent starts a turn, Cortland snapshots the working tree (built in a temporary index under `refs/worktree/cortland/turns/`, so your index, HEAD, and branches are untouched). The changes pane gains a switch along the top: Uncommitted, This turn, and This session. A change committed mid-turn still shows, because the comparison is with the working tree and not HEAD.
- **Rewind.** In the This turn and This session scopes, a Rewind button restores the working tree to that snapshot after one confirmation: modified and deleted files get their content back and files created since are deleted. HEAD, branches, commits, and the index stay as they are. Notify the agent (on by default) tells the agent what was restored so it re-reads before continuing, Undo Rewind restores the tree once, and both are disabled while the agent is working.
- **The changes pane appears when an agent finishes a turn.** When a hooked agent finishes a turn that changed files, a changes pane on that turn opens beside it without taking focus or switching tabs. Preferences ▸ Agents (or `[changes] show_on_agent_done`) picks a split, a background tab, or off.
- **The Agents panel shows what each agent changed.** Each row carries an "N files changed" line for the current turn; clicking it opens the changes pane on This turn, following that agent.
- **Send an editor selection to an agent.** `⌘L` in the built-in editor (also in the context menu and the command palette) opens a small popover on the selection: type an instruction and it goes to the agent working in the file's repository as one prompt, with the file path, the line range, and the selected lines quoted.

### Fixes

- **Programs can copy to the clipboard (OSC 52)**: tmux copy mode, Neovim's clipboard provider, Helix, and the agent CLIs put text on the clipboard with the OSC 52 escape so you get the exact text instead of a mouse selection with wrapped line breaks and pane borders in it. SwiftTerm parses the sequence but its macOS view never implements the callback that writes the pasteboard, so every such copy was silently dropped. Cortland now handles OSC 52 itself: every selection (`c`, `p`, `s`, or none) lands on the system clipboard, wrapped or unpadded base64 is accepted, and `?` queries are ignored so a program cannot read the clipboard through the terminal.
- **Clicking the commit message box focuses it**: the text view inside the box was allowed to shrink to its text, and the scroll view filled the rest of the box with a private filler view that swallowed clicks, so a click below the first line focused nothing and typing went nowhere. The text view is now kept at least as large as the box, and a click anywhere in the box focuses it with the insertion point at the end of the draft.
- **About Cortland works**: the menu item had no action, so AppKit drew it disabled. It now opens the standard About panel with the version and build from `Info.plist`.
- **File names can no longer inject shell commands**: opening a file in a terminal editor now quotes the path the same way a dropped file is quoted, so a file named with shell metacharacters is passed as a name and nothing else.
- **Rewind keeps files it should not delete**: a rewind that restored an older `.gitignore` could delete files the restored rules ignore, and a snapshot could miss files marked skip-worktree or assume-unchanged. Both are fixed.
- **Discard and worktree removal are safer**: discarding a staged new file or a rename now works and reports git's error when it fails; removing a worktree re-reads its status first and forces removal only when the confirmation said it would; closing a pane over the control socket refuses an editor with unsaved edits.
- **Odd links ask before opening**: `⌘`-click on a link that is not http, https, or mailto asks for confirmation first.
- **Clipboard writes from programs are bounded**: an OSC 52 copy is capped at 1 MiB, and `[behavior] clipboard_write` turns the feature off.
- **Format Document runs only the project's own Prettier from `node_modules/.bin`**, never another binary of that name found there.
- **An extension updated over the control socket is disabled if its code changed**, so new code does not run until you enable it again.
- **Git operations fail loudly and cannot hang forever**: a failed `git status` is reported instead of showing an empty list, commit, pull, push, and fetch time out after 30 minutes, git output that is not valid UTF-8 no longer shows blank, and diffs ignore `color`, external diff, and textconv settings that broke parsing.
- **A broken `config.toml` no longer reverts your settings**: a file that fails to parse while Cortland is running is ignored until it parses again.
- **Less work on the main thread**: a build or an `npm install` no longer makes the Git panel, the changes pane, and every terminal pane run git on each write (ignored directories and git's own object writes are skipped, refreshes are capped at one a second, and panes watch only `HEAD`); the Git panel stops refreshing while hidden; diffs over 5,000 lines render a first part with a "Show more" row; syntax highlighting and `pane read` polling do less per call; and a pane's retained command output is capped.
- **A stalled event subscriber cannot block the others**: a `cortland-ctl wait` client that stops reading is dropped instead of holding up every event.
- **Symlinked config files stay symlinks**: installing shell or agent integration writes through a symlinked `.zshrc`, `~/.claude/settings.json`, or `~/.codex/config.toml` instead of replacing the link with a regular file.
- **The context bar measures against the model's real window**: a fresh Claude agent showed about 26% full because every model was read against 200k.

## 0.8.0 (2026-09-15)

### New features

- **All four Catppuccin flavors**: Frappé and Macchiato join Mocha and Latte with the official palette values. The Preferences picker and the theme config pick them up by name.
- **Continue in Fresh Session**: a new entry in the tab right-click menu and the command palette hands an agent's work from a nearly full session to a brand-new one without copying anything. Cortland asks the agent in the tab's active pane (once it has finished its current turn) to write a handoff document (goal, decisions, progress, next steps, the files that matter) to `.cortland/handoffs/` inside its working directory, waits for the agent to go busy and then finish, and opens a new tab in the same directory running the same CLI (Claude Code or Codex, told apart by the model the pane reports) with an initial prompt to read the file and continue. The original tab stays open for reference. The wait never blocks the window: if the agent stops to ask a question, its pane is focused and nothing opens; if it never starts, runs past ten minutes, or finishes without writing the file, an alert says so and the original session is untouched. The handoff prompt is configurable with `prompt` under a new optional `[handoff]` section, where `{path}` stands for the file path.

### Fixes

- **Text can be selected and copied over Codex and other mouse-aware REPLs**: SwiftTerm never starts a selection while the app inside has mouse reporting on, so dragging across a Codex response highlighted nothing and there was nothing to copy. On the normal screen every click and drag already belonged to Cortland (the reports were dropped before reaching the app), so a plain drag now selects there, and double-click selects a word. On the alternate screen a plain drag still goes to the TUI (vim, lazygit); Shift-drag selects instead, the same escape hatch xterm, iTerm2, and Ghostty offer. A selection made this way also survives the REPL redrawing in place, where before SwiftTerm cleared it on every byte of output; it is dropped only when a scroll moves the lines under it (a full scrollback trimming its oldest line, a scroll region, or any scroll on the alternate screen), since SwiftTerm anchors selections to buffer indices and the highlight would otherwise creep onto text that was never selected.

- **`scrollback_lines` is applied**: the setting was read from `config.toml` and then never passed to SwiftTerm, so every pane kept SwiftTerm's default of 500 lines of history no matter what the file said. Panes now use the configured value (10000 by default), pick up a changed value on config reload, and treat -1 as a one-million-line cap, since SwiftTerm preallocates its line table and cannot be truly unbounded.
- **Light themes are readable**: the role mapping and ANSI table were written for Mocha and applied unchanged to light themes, leaving terminal grays and secondary text near 2:1 on light backgrounds. Muted text and the ANSI gray slots now branch on appearance, Min Light's overlay ramp is darkened, and the slot semantics are a documented contrast contract: built-in themes are held to it in tests, user JSON themes get load-time warnings, and Mocha is pinned unchanged by a regression test.
- **A crashed TUI can't wedge key input**: kitty keyboard protocol flags are reset at every shell prompt, so a program that died without restoring them no longer leaves the pane misreading keys.
- **Clicking a file path no longer raises a Finder alert**: SwiftTerm's default link handler passed the raw clicked text to LaunchServices, which answered -50 for a schemeless path and put up "The application can't be opened". Link activation now has one owner in Cortland: file paths open in the editor (with `:line:column` stripped, `~` expanded, relative paths resolved against the pane's directory, and `file://` understood), URLs open in the browser, and paths wrapped across rows resolve whole. Clicking a file on the git diff screen opens it again too.
- **Deep search in Session Recall**: fixed a bug in the deep-search path.
- **New tabs open next to the current tab** instead of at the end of the bar.
- **Long pull and push output stays on screen**: the alert sized itself to its text and never scrolled, so a pull with a few hundred changed files pushed the OK button off-screen. Long output now goes into a height-capped scroller with a one-line summary in the body.
- **Files and images can be dropped on a pane**: neither SwiftTerm nor Cortland accepted drags, so a drop only showed the not-allowed cursor. Each dropped path is typed single-quoted into that pane, and raw image data with no file behind it (an image dragged out of a browser) is saved to the same temp store the image paste uses and that path typed instead.
- **Editor line numbers survive scrolling**: the gutter drew each number without subtracting the scroll offset, so past one screen's height every number landed outside the ruler and vanished.
- **⌘↩ commits only from the commit message box**: the Commit button's Return key equivalent made it the window's default button, so a ⌘↩ typed into a terminal pane with a drafted message committed it silently. The message box handles ⌘↩ itself, and only while it has focus.

## 0.7.1 (2026-07-25)

### Fixes

- **Quick Open stays bounded without `fd`**: the stock-macOS fallback walked the whole tree and filtered afterwards, so a repo with a `node_modules` paid for every file in it on every keystroke, and the whole listing was buffered before anything was scored. `find` now prunes `.git`, `node_modules`, `.build`, and `target` instead of descending into them, output is read a chunk at a time and the walk is killed once the 20,000-candidate cap is reached, and a five-second ceiling ends a search rooted somewhere enormous. Results from an abandoned search can no longer reappear: killing `find` doesn't stop the reader that already has most of a large tree, so clearing the field, typing again, or closing the panel now retires the search outright and anything it produces afterwards is dropped. Fuzzy ranking and the 50-row display cap are unchanged.
- **Session Recall scales to a long history**: the title scan streams each log, folds each record into the handful of fields it needs instead of keeping 2,000 of them, and stops at its 2,000-line cap — so the cap now bounds memory and the read, not just the parse, rather than loading a 400 MB transcript to look at its first lines. A single record past 4 MiB (an inlined file read, or a log written without newlines) is skipped rather than assembled. Deep search gained explicit budgets — 64 MiB per transcript, 32 million characters per index — and truncates instead of growing without limit; the per-transcript budget is a ceiling on a single JSONL record too, so a log written as one enormous line is discarded past it rather than assembled whole, and the index trims what it stores rather than letting the first transcript overshoot. Deep queries are debounced and run off the main thread with a generation token, so typing no longer walks every indexed transcript per keystroke and a slow search for "np" can't land on top of the results for "npm install". When a budget did cut something short, the footer says so instead of presenting a partial count as a total.
- **Approval modes say what they do**: both Auto modes auto-approve work *inside the project directory* and prompt when something reaches outside it — including Cortland's own socket at `~/.config/cortland/cortland.sock`, which is why an agent using `cortland-ctl` can still be asked once. The Preferences labels, help text, `config.toml` comments, and README now say that plainly, and that Full access is the mode with no boundary and no prompts.
- **Releases are verified after publishing**: `scripts/verify-release.sh <tag>` downloads a release's public assets and fails unless both DMGs are signed, assessed as notarized, and stapled, the app inside each passes `codesign --verify --deep --strict`, Gatekeeper, and `stapler validate`, the appcast matches the mounted build, and the enclosure URL serves a file. The tag-triggered GitHub Actions release workflow is gone: CI has neither the Developer ID key nor the notary credentials, so everything it built and uploaded was unsigned. The manual path in `docs/release.md` is the release.
- **Build numbers survive 1.0**: the `CFBundleVersion` formula was minor × 100 + patch, which ignored the major component — 1.0.0 would have computed to `0` and Sparkle would have offered 0.7.0 to it as an update. It is now major × 10000 + minor × 100 + patch, which renumbers nothing already shipped (0.7.0 is still `700`) and puts 1.0.0 at `10000`.

- **Dev builds launch again**: the build script applied the hardened runtime to every build, and the hardened runtime enforces library validation — every embedded library must carry the same Team ID as the app. A Developer ID certificate supplies one, so release builds were fine, but the self-signed dev identity has none, and dyld killed the app at launch the moment Sparkle.framework became something to load ("mapping process and mapped file (non-platform) have different Team IDs"). The hardened runtime is now applied only under `RELEASE=1`, where notarization requires it. TCC grants key on the designated requirement, which these flags do not change, so they still survive a rebuild.
- **`./install.sh` no longer breaks the app it installs**: the copy to `/Applications` used `cp -r`, whose legacy recursive mode follows symlinks into real copies. Sparkle.framework is the bundle's first symlinked framework, so the flattened copy failed its code-signature check and dyld killed the app at launch. The installer now copies with `ditto`, the same tool the build uses to embed the framework, for the same reason.

## 0.7.0 (2026-07-24)

### Renamed

- **Sidekick is now Cortland.** Everything user-facing takes the new name: the app bundle and its DMG/zip, the `cortland-ctl` / `cortland-agent-status` / `cortland-mcp` / `cortland-telemetry` helpers, the `cortland` MCP server and its `mcp__cortland__*` tools, the `cortland-panes` skill, the `CORTLAND_*` environment variables, the socket at `~/.config/cortland/cortland.sock`, and the bundle identifier (`app.cortland.terminal`). Earlier entries in this file still say Sidekick, because that is what shipped.
- **Upgrading carries the old install across.** On first launch the app copies `~/.config/sidekick` to `~/.config/cortland` — config, themes, and every arcade journal and almanac — item by item, skipping the stale IPC socket that would otherwise fail the copy outright, and leaving the old directory untouched so the previous build still works. Installing the hooks now also recognises a pre-rename integration and adopts it: the `cortland-*` entries go in and the `sidekick-*` ones come out (in `~/.claude/settings.json`, `~/.codex/config.toml`, the Pi extension, the installed skill, and the registered MCP server), so no event fires twice and none of them fire into a binary that no longer exists.
- The local codesigning identity stays `Sidekick Dev` and the notary keychain profile stays `sidekick-notary`. Renaming the certificate would throw away every TCC grant tied to it, which is the one thing it exists to preserve.

### New features

- **Cortland updates itself.** The app embeds Sparkle 2.9.4 and checks a feed published with each GitHub release, so an installed copy no longer has to be replaced by hand. Nothing installs behind your back: Sparkle asks once whether it may check at all, and every update it finds is shown with its version and release notes and waits for you to press Install. "Check for Updates…" sits under About in the Cortland menu for checking on demand, and stays disabled in builds that carry no feed (an unbundled `swift run`, for instance) rather than failing when clicked.
- **Updates are signed, so a public feed is safe.** Every release archive is signed with an Ed25519 key whose private half never leaves the release machine's Keychain, and each build verifies the download against the public half baked into its `Info.plist`. Whoever controls the download URL cannot substitute an archive: a tampered one is refused before anything is installed. The whole path — feed fetched, update found, archive downloaded, signature checked, app replaced in place — was run end to end over a local server before shipping, including the rejection case.
- **The release flow generates the feed.** `scripts/make-appcast.sh` reads the version off the built bundle (so the feed cannot disagree with what it ships), signs the notarized DMG, and writes `build/appcast.xml`, refusing to finish if the result is unsigned or names the wrong build. `docs/release.md` now carries the full procedure through `gh release create`, including which three files have to be attached and why renaming any of them breaks updates for everyone already running Cortland.
- **Notarized releases**: `RELEASE=1 ./build-app.sh` signs the app, its four helper binaries, and the DMG with a Developer ID identity, hardened runtime, and secure timestamps; `scripts/notarize.sh` submits the app to Apple, staples the ticket, rebuilds the zip and DMG from the stapled app, then notarizes and staples the DMG too. A downloaded copy passes Gatekeeper on first launch, even offline, with no right-click override. Dev builds still sign with the local identity so TCC grants persist across rebuilds. `CFBundleVersion` carries a monotonic build number (major × 10000 + minor × 100 + patch) separate from the human-facing version, which is the number Sparkle compares to decide an install is out of date.
- **Session Recall filters by agent**: an All/Claude/Codex segmented control (⌘1/⌘2/⌘3) sits beside the Deep toggle and applies ahead of the text query in both shallow and deep search, so the footer counts reflect the filtered set.
- **Changed images preview in the git panel**: a modified image used to render as an empty text diff because git reports it as binary. The uncommitted-changes panel now shows the working-copy picture itself — scaled proportionally, capped at 360pt tall, captioned with type, pixel size, and on-disk bytes. Covers png, jpg, gif, heic, webp, tiff, bmp, ico, icns, and svg; anything AppKit can't decode falls back to the text diff.
- The app has an icon.

### Fixes

- **⌘+click on a link opens one browser tab, and schemeless links open at all**: the press was forwarded to the child process as a plain click (the xterm protocol has no bit for Command), so an agent on the alternate screen could open the same link again, and SwiftTerm's own handler raced the app's, doubling tabs on the normal screen too. Link opening now has one owner — every path funnels through the same normalizer and a short-window dedupe — and a bare `host/path` link is promoted to https when its first segment reads as a hostname, so `developers.cloudflare.com/docs` opens while `src/main.rs` stays refused.
- **Reading a pane that is running a full-screen program returns its screen instead of a scramble**: an agent CLI, vim, or lazygit repaints by moving the cursor and rewriting cells rather than printing lines, so stripping the escapes from the raw byte stream welded thousands of frames onto one line, and the redraw collapse then kept only the last fragment of it. Alternate-screen reads now come off the emulator. A full read is the main screen's retained scrollback — everything printed before the program took over — followed by the current interpreted frame; a delta read is that frame when bytes have arrived since the caller's cursor, and empty when none have, because a repaint overwrites cells in place and leaves no "what is new" to diff. The cursor keeps its usual job of detecting that output happened, and a tight `--lines` budget now spends itself on the frame a human would actually be looking at.
- **Live theme switches repaint all of Preferences**: switching themes recolored each pane's outer layer but left scrolled content on the old theme; the repaint now walks scroll views, clip views, and document views too.
- **Depth Ladder: filling a crossed cell lifts the cross instead of doing nothing**: a stray cross on a cell the solution fills made a floor look uncompletable. The first press now clears the cross, free, so the second press lands.

## 0.5.0 (2026-07-20)

### New features

- **Session Recall**: `⌃⇧S` opens a searchable panel over every Claude Code and Codex session on the machine, across all repos, newest first, answering "I did something with an agent days ago and can't find the conversation". Rows show a one-line title, repo, and age; Enter resumes the selected session in a new tab already sitting in the session's original working directory (the resume command is passed as argv, so the configured approval level still applies), and the 50-row cap is visible in a footer count rather than silently truncating. Built with no database and no network: Swift parsers read both agents' own session logs (pinned by golden fixtures for the format landmines: Codex prompts arrive on two channels, the encoded Claude project-directory name is a lossy cwd source and is never trusted), behind an mtime-keyed JSON cache that re-parses only changed files.
- **Transcript preview**: `⌘↩` on a selected session opens a read-only floating transcript (You/Claude/Codex/tool turns, commands in monospace, tool outputs omitted) with selectable text, so a remembered command can be re-read and copied without resuming anything. The list stays open behind it.
- **Deep search**: a Deep toggle switches the search from titles to the inside of transcript bodies (prompts, replies, and the commands the agent ran; bulk tool outputs are skipped), with the matching line shown as each row's subtitle. The body text is read into memory off the main thread on first use, searched as you type, and freed when the panel closes; nothing is persisted and there is no SQLite.
- **Codex sessions get real titles, once each**: Claude sessions reuse the `aiTitle` Claude itself writes into the log; Codex sessions generate a one-liner through a local Ollama model (`--think=false`, one serial background call at a time, 60s cold-load timeout) that is persisted in the cache so each session is titled at most once ever. Any failure silently keeps the raw prompt. Codex rollout files also dedupe to one row per session (the root thread wins over subagent threads), and Sidekick now records an append-only launch ledger (agent, cwd, branch) whenever it starts an agent, which backfills the rare session log that never recorded a working directory.
- **Journal, an arcade game of bounded writing prompts**: agent work is ask, wait, inspect, judge; the journal inverts that for a few minutes at a time (notice, write, finish) with a size limit that promises closure rather than setting a target. Three doors (clear my head, make something, reflect), a meter that measures space instead of time and never blocks typing, and one plain markdown file per month in `~/.config/sidekick/journal` that the user owns. Drafts survive closing the panel; nothing tracks streaks or asks twice.

### Fixes

- **Wrapped workers keep the approval mode**: a pane launched as `--exec sh -c 'exec claude …'` hid the agent program from the approval-flag argv injection, and the inner non-interactive shell never defines the `claude()` wrapper, so the worker silently started in manual mode while every interactive launch honored the configured level. Sidekick now writes `claude`/`codex` PATH shims to `~/.config/sidekick/shims` (refreshed at launch, like the shell integration) and the worker launch script prepends them to PATH after rc files run, so whichever process in a worker's tree finally resolves the agent CLI still applies the live approval mode. Explicit caller flags always win, a missing mode file fails closed to ask, and the shim strips itself from PATH by physical path so a symlinked entry can't make it exec itself.
- **Auto-reviewed Codex panes no longer claim to need input**: in review mode Codex fires PermissionRequest for every command, but `approvals_reviewer=auto_review` answers without the human ever typing, so the pane parked on "Needs input" until the next tool call. The payload doesn't name the effective reviewer, so each launch site now stamps the active reviewer into the codex process for its hooks to inherit, and the helper downgrades ready accordingly.
- **Arcade grid sizing no longer crashes the string-drawing engine**: a live Cartography draw pass could abort with an uncatchable exception from inside `sizeWithAttributes:` when the font service returned nil mid-measurement. Cartography, Grove, and Keysmith now read the glyph advance straight from CoreText via a shared ArcadeTypography helper.

## 0.4.0 (2026-07-16)

### New features

- **Agent file edits go through the approval desk**: Claude Code's PreToolUse hooks can now answer the permission question outright, so a new edit-gate feeds Edit/Write calls through the F3 diff-review desk and the desk's verdict replaces Claude's own prompt instead of doubling it. One prompt total; a desk deny holds even under bypassPermissions, which makes `always_ask` rules like `.env` genuinely safe in auto mode; any failure (Sidekick down, unparseable input, oversized or binary body) fails open to Claude's own prompt so an agent is never bricked. Pi's edits ride the same desk through its extension API, with block-with-reason on reject so the agent adjusts instead of retrying blind. Codex is excluded on purpose: its hooks are verified deny-only, so an approve cannot suppress Codex's own prompt, and the README now states that honestly. The desk is hardened for real use: a hook that dies while its edit waits (killed agent, closed pane, 600s timeout) has its card withdrawn the moment the socket hangs up, parked edits flip the pane to needs-input and back, and always-ask cards say so instead of offering remember options that do nothing.
- **The Arcade**: ⌃` toggles a floating popup arcade, strictly opt-in (`[arcade]` in config.toml or Preferences > Extras), hosting ten self-contained games that round-trip their whole state through `arcade.json`, so hiding the panel or relaunching never loses a board. Three are deliberate brain work: Blocks, Depth Ladder (an endless nonogram tower whose generator rejects any floor that would require guessing), and Keysmith (a typing trainer that drills whichever keys you actually miss). Seven are rest, built with no scores, no streaks, and no fail states: Two Lines, The Grove, The Walk, Slow Cartography, The Pond (the catch is decided entirely at reel-in, so nothing that happens while away can be missed), Loom (tile-turning where no move is ever a mistake), and Night Sky. Keepsakes are plain markdown files the user owns, and every game explains itself with a help overlay.
- **Claude/Codex permission parity**: the shared approval selector now maps the same four intents onto both agents. Codex Ask now deliberately starts stricter than before (read-only), so writes and other boundary crossings require approval instead of inheriting a potentially permissive global Codex default. Auto uses workspace-write, safety-reviewed Auto uses Codex's `auto_review` reviewer, and Full Access uses danger-full-access with no prompts. Preference changes apply to the next agent launched in an already-open pane, while the UI now identifies path-specific diff-desk rules as Claude/Pi-only.
- **Claude's Auto mode as a fourth approval level**: the newer `--permission-mode auto` (auto-approve behind a safety classifier that blocks destructive or off-task actions) is now a first-class level in the Approvals popup instead of something you hand-type per pane. Scoped to Sidekick-launched sessions like the other modes; the session toggle (⇧⌘A) never downgrades it.
- **Skills opt into the command palette**: a `sidekick-palette` tag in a skill's SKILL.md frontmatter puts it in ⇧⌘P; installing or untagging one needs no app change. Argument-less skills can tag themselves to submit immediately, others leave the cursor waiting for arguments. User and workspace skill roots are both scanned, workspace shadowing user on name collisions, matching the agents' own precedence.

### Fixes

- **Answered prompts no longer stick on "Needs input"**: Claude Code fires no hook at the moment a prompt is answered, so an approved tool could run to completion with the pane still flagged. The hook contract gains PostToolUse/PostToolUseFailure as the earliest authoritative busy signal, and the answer keystroke itself (Enter or a bare option digit only) optimistically flips ready back to working for the gap hooks cannot cover. Launch reconcile upgrades existing installs, and the hook-install script is realigned with the app installer so it stops rewriting the same file every launch.
- **Clicks no longer answer agent prompts**: Claude Code keeps mouse reporting on for its inline prompts, so a click meant to focus a pane could land on an option row and silently select it. Clicks on the normal screen are never forwarded as mouse reports, and the click that switches pane focus is swallowed even on the alternate screen; deliberate clicks in an already-active alt-screen app (vim, lazygit) still work.
- **The first tab honors the configured approval level**: approval state synced after the initial tab had already spawned, so the first pane's agent launched in manual mode while every later pane obeyed the configured Auto level.
- The sidebar resize handle no longer drags the whole window along with the resize.
- Git panel filenames truncate later, so status rows stay readable.

### Removed

- **The Commands sidebar panel is gone**: a timeline of non-agentic shell commands that never got opened in practice. The OSC 133 command recorder stays; agent status detection, completion notifications, prompt jumps, and `pane read --json` all still feed off it.

## 0.3.0 (2026-07-13)

### New features

- **Close confirmation**: Cmd+W (close tab) and Shift+Cmd+W (close pane) now ask before killing sessions, calling out any agents still working there. On by default; disable in Preferences > General or with `confirm_close = false` under `[behavior]`. The built-in editor joins in: an unsaved buffer prompts Save / Cancel / Discard on every close path (pane or tab close, window close, quit) instead of being silently discarded.
- **Upgrades complete themselves**: whichever way you install, the agent integration keeps itself current. An installed app refreshes the `~/.local/bin` helper binaries on launch when they differ from the bundled copies (atomic swap, never creating absent ones), re-syncs the bundled `sidekick-panes` skill the same way, and brings existing hook entries up to the current contract when the hook vocabulary grows (Claude Code, Codex, and Pi). From source, `./install.sh` finishes by re-running `scripts/install-agent-status-hooks` (new `--refresh-only` and `--binaries-from DIR` flags) against the app it just installed, so there is no second build and no follow-up command. Nothing ever bootstraps an integration you didn't opt into, and hook dedup now keys on helper name plus arguments so the two install paths recognize each other's entries.
- **Versioned status handshake**: the `agent_status` report now carries a wire-protocol version. A pane whose hook speaks an older protocol than the app flags it once, in the pane and in the log, instead of failing silently; reports are always honored whatever version they declare.
- **Readable pane transcripts**: recent pane reads return a normalized transcript (escape chatter stripped, each spinner's carriage-return overwrite run collapsed to its final frame) instead of the raw redraw stream; a 20-line read of a spinning TUI dropped from 19.5KB to 1.2KB. Full reads are served from the interpreted screen, and the normalization work runs off the main thread.
- **Ghost text marked in pane reads**: autosuggest completions (Claude Code, fish/zsh) rendered at the cursor are wrapped in an explicit "suggested, not typed" marker in visible reads, so monitoring agents stop attributing suggestions to the user.
- **Live tab drag-reorder**: dragging a tab now works while agents are busy (the tab bar's refresh storm no longer snaps the dragged tab back), and the other tabs slide out of the way live to preview where everything lands on release.

### Fixes

- **Editor data-loss guards**: saves check the file's modification date so you can't silently overwrite an agent's concurrent edit, write through symlinks instead of replacing them with regular files, and keep the file's original encoding, asking before any fallback to UTF-8.
- **Agent status reaches the app from tty-less hooks**: Claude Code spawns hook processes detached from the terminal, so every status report died on `/dev/tty` and panes drifted on text heuristics that misread Claude's spinner as idle. The hook now falls back to the control socket with the same authority, fixing `wait agent-status` monitoring.
- **Symlinked directories expand in the file tree**: linked folders (pnpm `node_modules`, linked packages) rendered as unexpandable files; they now classify and enumerate through the resolved target. The expanded-folder icon also draws again ("folder.open" is not a real SF Symbol).
- **Search results say what actually happened**: outcomes are explicit (complete, capped at 1000, stopped at the 8s timeout, failed), a killed or failed search no longer renders partial or stale rows under a confident count.
- **Structural edits recolor the whole file**: the tree-sitter highlighter keeps the document's tree, reparses incrementally, and recolors whatever the edit restructured, so deleting a brace or opening a quote no longer leaves the rest of the file wearing the old parse's colors.
- Five small data-loss and staleness bugs: a corrupt `session.json` is preserved as `session.json.bak` instead of being overwritten by the next autosave; the shell-integration installer no longer treats an unreadable `~/.zshrc` as empty (and would have replaced it); stale terminal titles and a mispinned branch watcher from out-of-order cwd lookups; Search and Quick Open no longer deadlock a child process on an undrained stderr pipe; a ConfigWatcher fd close race.
- The log is bounded: one held handle, rotation to `Sidekick.log.1` at 5MB, and debug records gated behind `SIDEKICK_LOG_LEVEL`.
- Untrusted text is no longer taken at face value: a git filename containing " -> " no longer truncates in the git panel, and an SSH config alias must look like a host token before it is ever typed into a shell.
- CommandRecorder stops capturing alternate-screen output, so a full-screen TUI's redraw noise no longer fills the 256KB command record.

### Performance

- Tab-bar rebuilds no longer eat clicks: under an active agent, per-second title refreshes rebuilt every tab button and a rebuild landing mid-click silently swallowed the selection; buttons now update in place.
- The git panel stops refreshing on every prompt: cwd reports resolve through a memoized repo lookup instead of forking `git rev-parse` on the main thread and restarting the FSEvents watcher each time, and Stage/Unstage flips the row the moment git returns.
- File-tree rebuilds are off the main thread's back: scans that come back structurally identical to what's on screen are dropped (the common agent workload now costs nothing), re-expansion is batched, and first-time expansion of a large folder inserts only the new rows instead of rebuilding every descendant.

## 0.2.0 (2026-07-03)

### New features

- **Worktrees as workstreams**: a Worktrees sidebar panel with review-vs-main, git panel retargeting, and a one-click merge action. `pane split --worktree <branch>` creates or reuses a worktree for the pane, worktree lifecycle is scriptable over MCP (`sidekick_worktree_list` / `remove` / `prune`), and worktree tabs get a muted glyph in their titles.
- **Agent edit review queue**: agent file edits queue in a sidebar panel for review instead of interrupting with a blocking sheet, with worktree-scoped auto-approve so a trusted worker's edits inside its own worktree flow through.
- **Native notifications (opt-in)**: attention events can mirror to macOS notifications: agent needs input, agent finished, command failed out of view, long-running command finished. Everything is off by default; enable per event in Preferences or the `[notifications]` config section. Sidekick never notifies while frontmost, never steals focus, withdraws stale alerts, and names the failing command in the notification body.
- **Failed commands join the attention cycle**: a command exiting non-zero in a pane you aren't viewing lights a "Command failed" row in the Agents panel and joins the Shift-Cmd-J cycle; it clears when you visit the pane or its next command succeeds.
- **Command timeline**: a Commands panel built from shell-integration (OSC 133) records; every command's exit code, duration, and output per pane, also available as structured JSON via `pane read --json`.
- **Cost telemetry**: per-tab cost roll-up in the Agents dashboard with per-pane, per-model attribution, plus a JSONL session cost history on disk.
- **Fleet status in one call**: the `sidekick_agent_list` MCP verb and `sidekick-ctl agent-list` return every active agent pane's state, elapsed time, cost, and worktree at once.
- **Event waiting for orchestrators**: `sidekick_wait_event` over MCP and `sidekick-ctl wait event` block until the next agent-state, command, or diff event.
- **Codex parity**: scoped approvals and lifecycle hooks now work for Codex workers, not just Claude.
- **Delta pane reads**: `pane_read` supports cursor-based reads that return only output since the last read.

### Fixes

- `pane_split` and `new_tab` no longer hang (IPC file descriptors leaked into forked pane shells).
- Cost telemetry was inflated roughly 2.2x; now attributed accurately per pane and model.
- `pane run` no longer has its Enter swallowed by TUI apps; it is sent as a separate keystroke.
- Preferences window no longer clips tall content; every tab scrolls and the window is resizable.
- Dead panes: the close button works, and waits no longer outlive their pane.
- IPC hardening: pool exhaustion, fd reuse, SIGPIPE, and latched-state bugs.
- Agent-edit approval hardening and config-integrity protection.
- Keyboard chords match exactly instead of loosely.

### Internal

- Two full multi-agent code-review sweeps resolved: critical bugs, perf work off the scroll/render hot paths, dead-code removal, dependency pinning.
- Major refactors: agent-state machine extracted from the terminal controller, git plumbing consolidated behind GitService with a single FSEvents watcher, palette registry and preferences form builder extracted, eventing consolidated.
- Tests added for previously zero-coverage risky modules.

## 0.1.0 (2026-07-01)

Initial release.
