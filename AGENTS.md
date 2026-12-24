# Notes for agents

- Build with `swift build`. `./build-app.sh` makes a release `build/Cortland.app` (and a DMG); you need it only for what the bundle changes: skills, signing, Sparkle.
- Run the tests with `.cortland/test`, or `.cortland/test BundledSkillsTests` for one class. It builds, then runs them in a sandbox that can write only to temporary folders and can't reach the running Cortland. `.cortland/` is gitignored, so a checkout may lack it. Without it, run `swift test --filter BundledSkillsTests` from a terminal outside Cortland, never from a Cortland pane: the tests start their own `cortlandd`.
- In that sandbox, a test that writes outside the temporary folders fails. Keep test files under `NSTemporaryDirectory()`.
- Someone's real Cortland is usually running, on two sockets under the home folder: `~/.config/cortland/cortland.sock` and `~/Library/Application Support/Cortland/run/cortlandd.sock`. Start a dev build or `cortlandd` with a scratch `HOME`, and with `CORTLAND_SOCKET_PATH`, `CORTLAND_DAEMON_SOCKET` and `CORTLAND_PANE_ID` unset, or it can take over that Cortland and its sessions. Panes set some of these, so unset them every time.
- Stop processes by PID, never `pkill -f` or `killall Cortland`: the person's Cortland matches too.
- Keep Unix socket paths short: the limit is 103 bytes.
- `.claude/skills/cortland-panes`, `delegate` and `cortland-queue` ship in the app, and their text is the Linux repo's `src/agents/`, byte for byte. Change both repos together. `BundledSkillsTests` compares them only when `../cortland-linux` is beside the checkout, so CI and worktrees skip it.
- If a build rewrites `Package.resolved` and you didn't change a dependency, restore it before you commit.
- If someone using Cortland would notice the change, end the commit's message with a line that starts `Changelog: ` and says what changed for them, in one or two plain sentences. It goes before any trailers, with a blank line between them. Don't edit `CHANGELOG.md` outside a release.
- Don't add AI attribution to commits or PRs: no `Co-Authored-By:` line for an agent, and no "Generated with" line.
- To cut a release, follow `docs/release.md`; `CHANGELOG.md` is written then, as it describes. Tag and publish only when asked, and never move a published tag.
- CI runs on the maintainer's Mac (self-hosted) by default. To move it to GitHub's hosted Macs, as for "switch the runner to GitHub", run `gh variable set MAC_RUNNER --body hosted`. To move it back, as for "switch the runner back to local", run `gh variable delete MAC_RUNNER`. `gh variable list` shows which is set. It applies from the next run, with no commit.
