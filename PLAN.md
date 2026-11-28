# Backport plan: Cortland Linux features to the Mac

The Linux port (`~/Repos/cortland-linux`) added features the Mac app lacks.
This file lists them in the order we'll build them, one at a time. Each item
names the Linux source to port from and the Mac code it lands in.

The Linux protocol contract is `~/Repos/cortland-linux/docs/protocol.md`.
Where it marks something "Linux only" or "Linux additions" (§13), the Mac
should match the wire format exactly, so `cortland-ctl`, skills, and scripts
work the same on both.

Out of scope: the Omarchy bar widget, `cortland-ctl status` / `status_summary`,
`cortland-ctl attention` for a global shortcut, the default-terminal
integration, and single-instance launching. The Mac's notifications, dock
bounce, and LaunchServices already cover these.

## Status

| # | Feature | Status |
|---|---|---|
| 1 | Pane names and short ids | Done. Unit-tested; checked in the running app (tab and header short ids, `pane list` fields). |
| 2 | Tasks and workers that report back | Done. Unit-tested; checked in the running app with shell workers (`run`, exit reports, `wait children`, `task new/spawn/accept/done`, `report`, `send`, task headers). |
| 3 | AI commit messages | Done (delegated to agy Neon, reviewed). Unit-tested; the Ollama call checked live. |
| 4 | Session titles in the Agents panel | Done (delegated to Opus, reviewed). Unit-tested; checked in the running app (a Claude pane's row shows its session title, the tab name on the status line). |
| 5 | Worktree merge feedback | Done (delegated to Opus, reviewed), including item 3's commit step in the merge dialog. Unit-tested; needs a merge in the app. |
| 6 | Antigravity (`agy`) as a fourth agent | Done (delegated to Opus, reviewed), including Linux `f902200` (ask_question reports ready; Stop stays busy while background work runs; ERROR or MAX_* stops report ready). Unit-tested; needs Preferences, Agents, Install for agy and a live agy pane. |
| 7 | Sandboxed panes | On hold (decided 2026-11-28). Seatbelt can't give Linux's empty home or remounts; see the notes under item 7. |

Nothing is committed yet.

### Still to check by hand

- Item 2: a message waits while you type in its pane (the pane shows a notice); clicking a worker's line in the Agents panel focuses its pane (the list itself shows, checked); a real agent CLI as a worker.
- Item 3: the Generate button in the Git panel; the Claude and Codex providers.
- Item 5: merge a worktree from the Worktrees panel: the spinner line, the green or red result with git's output, Stage all, commit, merge with a drafted message, and the Remove offer after a merge.
- Item 4: the title goes when the agent exits; a Codex pane.
- Item 6: after a reinstall, Preferences, Agents, Install for agy (writes the `cortland` set into `~/.gemini/config/hooks.json`); then an agy pane shows working, needs input on a question, done at the end, with context usage; its edits park at the approval desk in Ask mode; its conversations appear in Session Recall and resume.

### Found along the way

- Item 2: exit reports built from the visible-screen read lost their "Last lines" (that read scans only the bottom 12 rows). Fixed: they use the recent output. `pane read` with `--source visible` has the same blind spot on short output in a tall pane; not changed.
- Item 3: the Mac's worktree merge had no commit step; item 5 added it, with the drafted message.
- The changes pane can draw one file's section over the next (reported 2026-11-28); not reproduced yet.
- The `cortland-panes` skill now matches the Linux one word for word.
- Item 5: worktree create and remove still report errors through alerts, not the panel's message line (the worker flagged it; not changed).
- Item 4: the Session Recall cache's read-modify-write has no lock, and the Sessions panel and the live title queue can both write it (a title could be lost and made again). The worker flagged it; not changed.

---

## 1. Pane names and short ids

Every pane gets a short id people can read and say (`#482`), and a pane can
carry a name. Both are accepted anywhere a pane id is.

**Behavior (from Linux `1059183`, `eeb66e7`):**
- New pane ids end in 3 digits that no open pane's id ends with. Panes
  restored from older sessions keep their ids, and their short ids may
  contain letters and grow only if two open ids end the same way.
- A tab with one pane shows its short id. In a split tab every pane gets a
  header with it (hover shows the full id). Named panes show their name there.
- Every command that takes a pane accepts `482`, `#482`, or a name. `PaneInfo`,
  `run`, and `task spawn` carry `short_id`.
- Names: at most 64 characters, trimmed, no control or format characters, not
  shaped like a UUID, unique across the window ignoring case, and kept in the
  saved session. A name can't look like a short id. A value that is one pane's
  short id and another's name is an error, not a guess.
- Update the `cortland-panes` skill to use short ids.

**Linux source:** `src/panenames.cpp`, `src/automation.cpp`, `src/PaneGrid.qml`,
`tools/cortland-ctl.cpp`, protocol §13.1.

**Mac touchpoints:** pane id creation in `Sources/Cortland/Panes`, session
restore, `Sources/Cortland/IPC/IPCServer.swift` and
`Sources/Cortland/App/AutomationCoordinator.swift` (pane lookup),
`Sources/cortland-ctl/main.swift`, tab bar and pane header UI.

**Done when:** `cortland-ctl pane read 482` and `pane read '#482'` work, a
named pane survives a restart, and the ambiguity cases return errors in tests.

## 2. Tasks and workers that report back

An agent can split work into visible worker panes that report back to it, and
a task keeps workers tied to the person's original request. Depends on 1.

**Behavior (from Linux `422bf1d`, `bc14a0d`):**
- `cortland-ctl run` starts a worker beside the calling pane that reports
  back. When its program ends, the lead gets
  `<cortland from="tests">exited 0. Last lines: …</cortland>` in its input.
- `cortland-ctl send` types a message into another agent's pane, in an
  envelope Cortland writes. The sender comes from the calling process's
  ancestry, not the request, and a message can't close its envelope early.
- `cortland-ctl wait children` blocks until a worker exits, messages,
  finishes a turn, or stops for input.
- Messages wait while the person is typing in that pane or has unsent input
  there, with a notice saying why, and never go to a bare shell.
- `task new` records the request verbatim in `.cortland/tasks/<id>.md`
  (created `O_EXCL`, kept out of git) and makes the caller the lead.
- `task spawn` starts worker `<id>.<n>` with its part and "done when". An
  agent worker gets Cortland's brief as its prompt.
- `ask` / `report` go to the lead and are logged. Workers may message only
  their lead and siblings. `accept`, `close`, and `done` finish the task, and
  `done` refuses while a worker is working or waiting on an answer.
- UI: a one-line header above each task pane (`tk3f9.2 reviewer · waiting on
  lead`), colored by status, that focuses the pane on click. The Agents panel
  lists a tab's open task and its workers under the tab's row.
- Update the `cortland-panes` skill: split only independent work, review the
  actual diff rather than the reports, answer the request point by point.

**Linux source:** `src/taskboard.cpp`, `src/agentmail.cpp`,
`src/automation.cpp`, `src/AgentsPanel.qml`, `src/PaneGrid.qml`,
`tools/cortland-ctl.cpp`, protocol §13.2 and §13.3.

**Mac touchpoints:** `IPCServer.swift`, `AutomationCoordinator.swift`,
`EventBroadcaster.swift`, `cortland-ctl/main.swift`,
`Sidebar/AgentDashboardViewController.swift`, pane header UI.

**Done when:** a lead can `task new`, `task spawn` two workers, receive their
reports and exit envelopes, and `task done`, with the panes and Agents panel
showing status throughout.

## 3. AI commit messages

Draft a commit message for the Git panel and the worktree merge dialog.

**Behavior (from Linux `0596bbf`, `75d5b2d`, `ad57c68`, `10ca829`):**
- `[commit_message] provider = "auto" | "ollama" | "claude" | "codex" | "off"`.
  Auto doesn't use Gemini, whose file-reading tools can't be turned off.
- Agent CLIs run with tools off, in a neutral private temp folder, within a
  60 s budget.
- A drafted message fills the merge dialog only for the worktree it was
  drafted for.

**Linux source:** `src/gitservice.cpp`, `src/worktrees.cpp`, `src/GitPanel.qml`,
`src/WorktreesPanel.qml`, `src/config.cpp`.

**Mac touchpoints:** `Git/GitPanelViewController.swift`, `Git/GitService.swift`,
`App/WorktreeFlowController.swift`, `Config/Config.swift`, Preferences.

**Done when:** each provider drafts a message from a staged diff, a timeout or
missing CLI shows an error and leaves the box alone, and `off` hides the
control.

## 4. Session titles in the Agents panel

Each Agents panel row says what the live session is about.

**Behavior (from Linux `34f7fea`):**
- `report_telemetry` and `reset_telemetry` accept optional `log_path` and
  `agent` (`claude`, `codex`, `agy`). When `log_path` is a `.jsonl` under that
  agent's session directory (symlinks resolved), the server records it as the
  pane's session and titles it once in the background: the Session Recall
  cache first, then the agent's own title, then local Ollama from the first
  prompt and reply. Never a cloud model.
- A reset without a usable `log_path`, the pane's shell command finishing, or
  the pane closing ends the session and its title.
- The row shows the session title. The tab's own name moves to the status line.
- Unknown values in these fields are ignored, never an error.

**Linux source:** `src/sessionrecall.cpp`, `src/automation.cpp`,
`src/AgentsPanel.qml`, `tools/cortland-telemetry.cpp`, protocol §3.24.

**Mac touchpoints:** `SessionRecall/SessionTitler.swift`, `IPCServer.swift`,
`Sources/cortland-telemetry/main.swift`, `AgentDashboardViewController.swift`.

**Done when:** a Claude and a Codex pane each show a title in the Agents panel
that clears when the agent exits.

## 5. Worktree merge feedback

**Behavior (from Linux `0e7b4fb`, `75d5b2d`):**
- A merge shows a spinner and "Merging 'x' into 'main'…", then a green success
  or red failure line with git's output beneath it.
- The merge check runs off the main thread and lists what Stage all commits.
- A clearer error when commit-then-merge fails.
- Remove worktree is offered after a successful merge.
- Panel messages clear once the panel shows a different repository.

**Linux source:** `src/worktrees.cpp`, `src/WorktreesPanel.qml`.

**Mac touchpoints:** `Sidebar/WorktreesPanelViewController.swift`,
`App/WorktreeFlowController.swift`, `Git/WorktreeService.swift`.

**Done when:** a clean merge, a conflicting merge, and a dirty-tree merge each
show the right result line.

## 6. Antigravity (`agy`) as a fourth agent

Wire up `agy` like Claude Code, Codex, and Pi.

**Behavior (from Linux `59657e9`, `b073d01`, `10ca829`):**
- Preferences → Agents installs a `cortland` hook set in
  `~/.gemini/config/hooks.json`, leaving other sets alone, plus the
  `cortland-panes` skill in `~/.gemini/config/skills`. PreInvocation and tool
  events report busy, Stop reports done. agy has no permission or
  notification hook, so its panes never show ready.
- `cortland-telemetry agy` reads `transcript_full.jsonl` (PLANNER_RESPONSE
  steps, once per `step_index`, a rewritten step replaces its earlier counts)
  and accepts camelCase payload keys. `gemini-*` models get the 1M window.
- Edit gate: `cortland-agent-status edit-gate` recognizes agy's payload and
  sends `write_file`/`edit_file` through the approval desk, answering
  `{"decision":"allow"|"deny"}`. Installed as a 600 s PreToolUse group.
- Approval modes: ask/auto/review/bypass map to agy's Default
  (`--settings '{"agentMode":""}'`), `--mode accept-edits`, `--mode auto`, and
  `--dangerously-skip-permissions`. A caller's own mode flag wins.
- Session Recall lists, searches, previews, and resumes agy conversations
  (`agy --conversation <id>`), reading cwd, title, and subagent parents
  read-only from `conversation_summaries.db`. An Antigravity filter.
- Continue in Fresh Session picks the agent from the pane's foreground
  program first.
- A task worker started as agy gets Cortland's brief (after 2).

**Linux source:** `src/agentinstaller.cpp`, `src/agents/`,
`tools/cortland-telemetry.cpp`, `tools/cortland-agent-status.cpp`,
`src/sessionrecall*.cpp`, `src/handoff.cpp`, protocol §6.4 and §7.5.

**Mac touchpoints:** `Services/AgentIntegrationInstaller.swift`,
`CortlandTelemetryCore` (new parser beside `CodexTranscriptParser.swift`),
`cortland-agent-status/EditGateCommand.swift`, `CortlandIPCCore/EditGate.swift`,
`Services/AgentApprovalState.swift`, `SessionRecall/`, shell integration.

**Done when:** an agy pane shows busy/done and context usage, its edits park
at the approval desk, and its sessions appear in Session Recall and resume.

## 7. Sandboxed panes

**On hold (2026-11-28).** Notes from the discussion, for when it resumes:
- Seatbelt (`sandbox-exec`, deprecated but still used by Codex, Claude Code, and Chrome) can only allow or deny real paths; it has no bind mounts. Confined writes, read-only `.git` and agent config, offline mode, and a per-pane socket (via `CORTLAND_SOCKET_PATH`, with the real socket denied) map over well.
- Linux's "empty home" doesn't: the Mac can deny sensitive folders, or deny home with an allowlist, and both need tuning. The per-pane `~/.claude.json` copy needs another approach (`CLAUDE_CONFIG_DIR`, or denying writes).
- Probably can't nest: Codex sandboxes its own commands with Seatbelt, which likely fails inside a sandboxed pane. Untested.
- First step when resuming: a hand-run profile against `claude`, `codex`, and `git` in a scratch repo, before any app code.

**Behavior to match (from Linux `0596bbf`, `75d5b2d`, `ad57c68`, `10ca829`):**
- Read-write in the repo or worktree, read-only system, no access to the rest
  of home (`~/.ssh`, `~/.aws`, and so on). Optional offline mode.
- Its own control socket that may drive or see only the pane itself, panes
  confined at least as tightly, and its lead. New panes stay in its
  workspace. Worktree remove/prune and `focus_attention` are refused, and it
  never counts as the person.
- `.git` config, hooks, and worktree pointers read-only. Cortland's git calls
  force `core.fsmonitor=false`.
- Agent settings, instructions, skills, plugins, and scripts (`~/.claude`,
  `~/.codex`, `~/.gemini`, `~/.pi`, and project agent folders) read-only.
  `~/.claude.json` is a per-pane copy.
- Environment reduced to an allowlist (`[sandbox] env` adds names).
  `[[sandbox.profile]]` per-repository settings.
- A new sandboxed pane takes its parent's workspace, never one derived from
  the directory the program reports over OSC 7. That covers splits, tabs,
  socket requests, and session restore.
- Without the sandbox available, a sandboxed pane doesn't start.
- A Sandboxed badge beside the pane's close button. `cortland-ctl pane
  sandbox-info`. Entries in the palette, tab menu, and Worktrees panel.

**Open questions for the design pass:** how much of this Seatbelt can enforce
(home hiding, per-pane socket mounts, read-only overlays on files that must
appear in place), and what replaces bind mounts for the per-pane socket and
`~/.claude.json` copy.

**Linux source:** `src/sandbox.cpp`, `src/ipcserver.cpp`, `src/automation.cpp`,
protocol §1.1a and §3.12a.

**Mac touchpoints:** `Terminal/` (process launch), `IPCServer.swift`,
`AutomationCoordinator.swift`, `Config/Config.swift`, Preferences.

**Done when:** decided in the design pass.
