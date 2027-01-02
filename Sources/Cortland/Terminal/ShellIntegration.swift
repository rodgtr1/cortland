import Foundation

/// Writes the Cortland shell-integration scripts to disk. `PaneLaunch` has new
/// bash and zsh panes load them, without touching a file of the person's.
///
/// The scripts emit:
///  - OSC 7  — the current working directory on every prompt and `cd`,
///             which replaces CWD polling entirely.
///  - OSC 133 — prompt marks: A (prompt drawn), C (command started),
///             D;<exit> (command finished), used for prompt navigation and
///             per-command exit/duration reporting.
enum ShellIntegration {
    static let termProgram = "Cortland"

    /// Writes (or refreshes) the script files. Called at app launch so the
    /// on-disk scripts always match the running app.
    static func installScripts() {
        do {
            try installIntegration()
        } catch {
            Log.error("ShellIntegration: failed to write scripts: \(error)", category: "terminal")
        }
        do {
            try installShims()
            try installSandboxShims()
        } catch {
            // Workers still get the argv injection for direct `--exec claude`
            // launches; only wrapper-hidden launches lose the mode.
            Log.error("ShellIntegration: failed to write worker shims: \(error)", category: "terminal")
        }
    }

    /// Writes (or refreshes) what the shells load (`PaneLaunch.build`).
    static func installIntegration(home: String = FileManager.default.homeDirectoryForCurrentUser.path) throws {
        let folder = URL(fileURLWithPath: PaneLaunch.shellIntegrationDirectoryPath(home: home))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("zsh"), withIntermediateDirectories: true)
        for (name, contents) in [("cortland.zsh", zshScript), ("cortland.bash", bashScript), ("zsh/.zshenv", zshEnv), ("bashrc", bashRC)] {
            try contents.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }

    /// Directory of PATH shims for Cortland-launched workers.
    ///
    /// A worker's argv gets the approval flags injected only when its program is
    /// literally `claude`/`codex`; a wrapper like `--exec sh -c 'exec claude …'`
    /// hides the program from that injection, and the interactive `claude()`
    /// wrapper can't help either (the inner sh is non-interactive and `exec`
    /// bypasses functions). Worker panes therefore prepend this directory to
    /// PATH, so whichever process in the worker's tree finally resolves
    /// `claude`/`codex` finds a shim that reads the live approval mode and
    /// execs the real binary with the pane-scoped flags.
    static var shimDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/cortland/shims")
    }

    /// Writes (or refreshes) the worker shims, marked executable.
    static func installShims(at directory: URL = shimDirectoryURL) throws {
        try write([("claude", claudeShim), ("codex", codexShim), ("agy", agyShim)], to: directory)
    }

    /// Writes (or refreshes) the shims only sandboxed panes and their checks use.
    static func installSandboxShims(home: String = NSHomeDirectory()) throws {
        try write([("swift", swiftShim), ("open", openShim)], to: URL(fileURLWithPath: PaneLaunch.sandboxShimDirectoryPath(home: home)))
    }

    private static func write(_ shims: [(String, String)], to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, contents) in shims {
            let url = directory.appendingPathComponent(name)
            try contents.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }

    /// Whether ~/.zshrc has the line older versions of Cortland added. It does
    /// nothing in a new pane, and Cortland never edits it.
    static func zshrcHasOldLine(at url: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc")) -> Bool {
        (try? String(contentsOf: url, encoding: .utf8))?.contains("shell-integration/cortland.zsh") == true
    }

    // MARK: - Script contents

    /// zsh reads $ZDOTDIR/.zshenv first. This one puts the person's ZDOTDIR back,
    /// so zsh goes on to their other files as usual. The same as the Linux app's.
    static let zshEnv = #"""
# Cortland: restores your ZDOTDIR, then loads your .zshenv.
if [[ -n "$CORTLAND_USER_ZDOTDIR" ]]; then
    ZDOTDIR="$CORTLAND_USER_ZDOTDIR"
else
    unset ZDOTDIR
fi
unset CORTLAND_USER_ZDOTDIR
[[ -f "${ZDOTDIR:-$HOME}/.zshenv" ]] && source "${ZDOTDIR:-$HOME}/.zshenv"
[[ -o interactive ]] && source "$HOME/.config/cortland/shell-integration/cortland.zsh"

"""#

    /// bash --rcfile. A login bash ignores that option, so this reads a login shell's files.
    static let bashRC = #"""
# Cortland: loads what a login bash does, then Cortland's shell integration.
[ -r /etc/profile ] && . /etc/profile
if [ -r "$HOME/.bash_profile" ]; then
    . "$HOME/.bash_profile"
elif [ -r "$HOME/.bash_login" ]; then
    . "$HOME/.bash_login"
elif [ -r "$HOME/.profile" ]; then
    . "$HOME/.profile"
fi
# bash hides a DEBUG trap from a file it sources, so cortland.bash can't look.
[ -n "$(trap -p DEBUG)" ] && __cortland_debug_trap_taken=1
. "$HOME/.config/cortland/shell-integration/cortland.bash"

"""#

    static let zshScript = #"""
# Cortland shell integration (zsh)
# Emits OSC 7 (working directory) and OSC 133 (prompt/command marks).
# Safe to source from any terminal; it only activates inside Cortland.

[[ "$TERM_PROGRAM" != "Cortland" ]] && return
[[ -n "$CORTLAND_SHELL_INTEGRATION_ACTIVE" ]] && return
typeset -g CORTLAND_SHELL_INTEGRATION_ACTIVE=1

__cortland_report_cwd() {
    printf '\e]7;file://%s%s\e\\' "${HOST:-localhost}" "$PWD"
}

__cortland_preexec() {
    typeset -g __CORTLAND_COMMAND_RAN=1
    # Carry the command line, base64-encoded, in the C mark so Cortland can
    # report it in command records without re-scraping the prompt. tr -d '\n'
    # guards against any line wrapping from base64.
    printf '\e]133;C;%s\e\\' "$(printf '%s' "$1" | base64 | tr -d '\n')"
}

__cortland_precmd() {
    local exit_code=$?
    # In a sandboxed pane, before the folders a login shell put first. Once, and
    # not until now: this file is read before /etc/zprofile, which does that.
    if [[ -n "$CORTLAND_SANDBOX_SHIM_DIR" && -z "$__CORTLAND_SHIMS_FIRST" ]]; then
        typeset -g __CORTLAND_SHIMS_FIRST=1
        PATH="$CORTLAND_SANDBOX_SHIM_DIR:$PATH"
    fi
    if [[ -n "$__CORTLAND_COMMAND_RAN" ]]; then
        unset __CORTLAND_COMMAND_RAN
        printf '\e]133;D;%s\e\\' "$exit_code"
    fi
    __cortland_report_cwd
    # Reset kitty keyboard-protocol flags at every prompt. A TUI that dies
    # without popping its flags (dropped SSH session, crashed agent CLI)
    # would otherwise leave the pane emitting CSI-u sequences zsh can't read.
    printf '\e[=0;1u'
    printf '\e]133;A\e\\'
}

autoload -Uz add-zsh-hook
add-zsh-hook precmd __cortland_precmd
add-zsh-hook preexec __cortland_preexec
add-zsh-hook chpwd __cortland_report_cwd

# Resolve the approval mode at agent launch, not pane launch. Preferences writes
# one data-only word atomically; the env value is a fallback if it is unreadable.
__cortland_approval_mode() {
    local mode="$CORTLAND_APPROVAL_MODE"
    if [[ -n "$CORTLAND_APPROVAL_MODE_FILE" && -r "$CORTLAND_APPROVAL_MODE_FILE" ]]; then
        IFS= read -r mode < "$CORTLAND_APPROVAL_MODE_FILE"
    fi
    printf '%s' "${mode:-ask}"
}

# Apply Cortland's provider-neutral mode only inside Cortland. Explicit caller
# flags always win, so one-off agent launches remain possible.
# `function`, as an alias of theirs for the same name would break `claude() {`.
function claude {
    local arg mode
    # Claude's background session commands aren't commands after a flag.
    case "${1-}" in
        attach|logs|stop|kill|rm|respawn) command claude "$@"; return ;;
    esac
    for arg in "$@"; do
        case "$arg" in
            --permission-mode|--permission-mode=*) command claude "$@"; return ;;
        esac
    done
    mode="$(__cortland_approval_mode)"
    case "$mode" in
        auto) command claude --permission-mode acceptEdits "$@" ;;
        review) command claude --permission-mode auto "$@" ;;
        bypass) command claude --permission-mode bypassPermissions "$@" ;;
        *) command claude --permission-mode default "$@" ;;
    esac
}

function codex {
    local arg prev mode
    prev=""
    for arg in "$@"; do
        case "$arg" in
            --sandbox|--sandbox=*|-s|-s=*|--ask-for-approval|--ask-for-approval=*|-a|-a=*|--full-auto|--yolo|--dangerously-bypass-approvals-and-sandbox|-c=approvals_reviewer=*|--config=approvals_reviewer=*)
                command codex "$@"; return ;;
            # Bare `approvals_reviewer=…` is a caller's own reviewer only as the
            # value of a preceding -c/--config; anywhere else it is prose.
            approvals_reviewer=*)
                case "$prev" in
                    -c|--config) command codex "$@"; return ;;
                esac ;;
        esac
        prev="$arg"
    done
    mode="$(__cortland_approval_mode)"
    # CORTLAND_ACTIVE_APPROVAL_REVIEWER names whoever answers this session's
    # approval requests, for the status hooks Codex spawns: the auto-reviewer
    # answers without the human typing, so its PermissionRequest is not a cue to
    # report "needs input".
    # Codex's own sandbox can't start inside Cortland's.
    local writable=workspace-write
    [[ "$CORTLAND_SANDBOX" == 1 ]] && writable=danger-full-access
    case "$mode" in
        auto) CORTLAND_ACTIVE_APPROVAL_REVIEWER=user command codex --sandbox "$writable" --ask-for-approval on-request -c approvals_reviewer=user "$@" ;;
        review) CORTLAND_ACTIVE_APPROVAL_REVIEWER=auto_review command codex --sandbox "$writable" --ask-for-approval on-request -c approvals_reviewer=auto_review "$@" ;;
        bypass) CORTLAND_ACTIVE_APPROVAL_REVIEWER=user command codex --sandbox danger-full-access --ask-for-approval never "$@" ;;
        *) CORTLAND_ACTIVE_APPROVAL_REVIEWER=user command codex --sandbox read-only --ask-for-approval on-request -c approvals_reviewer=user "$@" ;;
    esac
}

# agy's out-of-the-box mode is its own Auto (an AI reviewer), so ask has to
# choose Default explicitly; it has no --mode value, only the setting.
function agy {
    local arg mode
    __cortland_agy_elsewhere "$@" && return 1
    # In a sandboxed pane, agy uses its workspace's folder. Before any subcommand,
    # and without agy's background server, which would be one for all panes.
    if [ -n "$CORTLAND_AGY_DIR" ]; then
        case " $1" in " --gemini_dir"*) ;; *) set -- "--gemini_dir=$CORTLAND_AGY_DIR" --no-server "$@" ;; esac
    fi
    for arg in "$@"; do
        case "$arg" in
            --mode|--mode=*|--dangerously-skip-permissions|--settings|--settings=*) command agy "$@"; return ;;
        esac
    done
    mode="$(__cortland_approval_mode)"
    case "$mode" in
        auto) command agy --mode accept-edits "$@" ;;
        review) command agy --mode auto "$@" ;;
        bypass) command agy --dangerously-skip-permissions "$@" ;;
        *) command agy --settings '{"agentMode":""}' "$@" ;;
    esac
}
"""# + agyElsewhere

    static let bashScript = #"""
# Cortland shell integration (bash)
# Emits OSC 7 (working directory) and OSC 133 (prompt/command marks).
# Safe to source from any terminal; it only activates inside Cortland.

[[ "$TERM_PROGRAM" != "Cortland" ]] && return
[[ -n "$CORTLAND_SHELL_INTEGRATION_ACTIVE" ]] && return
CORTLAND_SHELL_INTEGRATION_ACTIVE=1

# In a sandboxed pane, before the folders a login shell put first.
[[ -n "$CORTLAND_SANDBOX_SHIM_DIR" ]] && PATH="$CORTLAND_SANDBOX_SHIM_DIR:$PATH"

__cortland_report_cwd() {
    printf '\e]7;file://%s%s\e\\' "${HOSTNAME:-localhost}" "$PWD"
}

__cortland_precmd() {
    local exit_code=$?
    unset __CORTLAND_AT_PROMPT
    if [[ -n "$__CORTLAND_COMMAND_RAN" ]]; then
        unset __CORTLAND_COMMAND_RAN
        printf '\e]133;D;%s\e\\' "$exit_code"
    fi
    __cortland_report_cwd
    # Reset kitty keyboard-protocol flags at every prompt (see zsh note above).
    printf '\e[=0;1u'
    printf '\e]133;A\e\\'
    # For the rest of PROMPT_COMMAND, which may show it.
    return $exit_code
}

# Run first, so it sees the command's exit status, and keep whatever is already
# registered, whether PROMPT_COMMAND is a string or (bash 5.1+) an array.
if [[ "$(declare -p PROMPT_COMMAND 2>/dev/null)" == "declare -a"* ]]; then
    PROMPT_COMMAND=(__cortland_precmd "${PROMPT_COMMAND[@]}")
else
    PROMPT_COMMAND="__cortland_precmd${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
fi

if (( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 404 )); then
    # Command start goes through PS0 (bash 4.4+), which bash expands after reading
    # a command line and before running it. Unlike a DEBUG trap it can't clobber
    # one a prompt framework such as Starship already installed. The arithmetic
    # in the array subscript runs in the shell itself (only the $(...) part runs
    # in a subshell), so it records that a command ran, whatever the history
    # settings keep; it expands to nothing.
    __cortland_ps0() {
        local line
        line="$(HISTTIMEFORMAT= builtin history 1)"
        line="${line#*[0-9]  }"
        # The command line, base64-encoded (see zsh note above).
        printf '\e]133;C;%s\e\\' "$(printf '%s' "$line" | base64 | tr -d '\n')"
    }
    PS0="${PS0}\${__cortland_noop[__CORTLAND_COMMAND_RAN=1]}\$(__cortland_ps0)"
elif [[ -z "$__cortland_debug_trap_taken" ]]; then
    # macOS's own bash 3.2 has no PS0. Its DEBUG trap fires for every simple
    # command, PROMPT_COMMAND's too: only the first after a prompt is a command.
    __cortland_preexec() {
        [[ -n "$__CORTLAND_AT_PROMPT" && "$BASH_COMMAND" != __cortland_precmd ]] || return 0
        unset __CORTLAND_AT_PROMPT
        __CORTLAND_COMMAND_RAN=1
        printf '\e]133;C;%s\e\\' "$(printf '%s' "$BASH_COMMAND" | base64 | tr -d '\n')"
    }
    __cortland_at_prompt() { __CORTLAND_AT_PROMPT=1; }
    PROMPT_COMMAND="$PROMPT_COMMAND"$'\n'"__cortland_at_prompt"
    trap '__cortland_preexec' DEBUG
fi
unset __cortland_debug_trap_taken

# Resolve the approval mode at agent launch, not pane launch. Preferences writes
# one data-only word atomically; the env value is a fallback if it is unreadable.
__cortland_approval_mode() {
    local mode="$CORTLAND_APPROVAL_MODE"
    if [[ -n "$CORTLAND_APPROVAL_MODE_FILE" && -r "$CORTLAND_APPROVAL_MODE_FILE" ]]; then
        IFS= read -r mode < "$CORTLAND_APPROVAL_MODE_FILE"
    fi
    printf '%s' "${mode:-ask}"
}

# Apply Cortland's provider-neutral mode only inside Cortland. Explicit caller
# flags always win, so one-off agent launches remain possible.
# `function`, as an alias of theirs for the same name would break `claude() {`.
function claude {
    local arg mode
    # Claude's background session commands aren't commands after a flag.
    case "${1-}" in
        attach|logs|stop|kill|rm|respawn) command claude "$@"; return ;;
    esac
    for arg in "$@"; do
        case "$arg" in
            --permission-mode|--permission-mode=*) command claude "$@"; return ;;
        esac
    done
    mode="$(__cortland_approval_mode)"
    case "$mode" in
        auto) command claude --permission-mode acceptEdits "$@" ;;
        review) command claude --permission-mode auto "$@" ;;
        bypass) command claude --permission-mode bypassPermissions "$@" ;;
        *) command claude --permission-mode default "$@" ;;
    esac
}

function codex {
    local arg prev mode
    prev=""
    for arg in "$@"; do
        case "$arg" in
            --sandbox|--sandbox=*|-s|-s=*|--ask-for-approval|--ask-for-approval=*|-a|-a=*|--full-auto|--yolo|--dangerously-bypass-approvals-and-sandbox|-c=approvals_reviewer=*|--config=approvals_reviewer=*)
                command codex "$@"; return ;;
            # Bare `approvals_reviewer=…` is a caller's own reviewer only as the
            # value of a preceding -c/--config; anywhere else it is prose.
            approvals_reviewer=*)
                case "$prev" in
                    -c|--config) command codex "$@"; return ;;
                esac ;;
        esac
        prev="$arg"
    done
    mode="$(__cortland_approval_mode)"
    # CORTLAND_ACTIVE_APPROVAL_REVIEWER names whoever answers this session's
    # approval requests, for the status hooks Codex spawns: the auto-reviewer
    # answers without the human typing, so its PermissionRequest is not a cue to
    # report "needs input".
    # Codex's own sandbox can't start inside Cortland's.
    local writable=workspace-write
    [[ "$CORTLAND_SANDBOX" == 1 ]] && writable=danger-full-access
    case "$mode" in
        auto) CORTLAND_ACTIVE_APPROVAL_REVIEWER=user command codex --sandbox "$writable" --ask-for-approval on-request -c approvals_reviewer=user "$@" ;;
        review) CORTLAND_ACTIVE_APPROVAL_REVIEWER=auto_review command codex --sandbox "$writable" --ask-for-approval on-request -c approvals_reviewer=auto_review "$@" ;;
        bypass) CORTLAND_ACTIVE_APPROVAL_REVIEWER=user command codex --sandbox danger-full-access --ask-for-approval never "$@" ;;
        *) CORTLAND_ACTIVE_APPROVAL_REVIEWER=user command codex --sandbox read-only --ask-for-approval on-request -c approvals_reviewer=user "$@" ;;
    esac
}

# agy's out-of-the-box mode is its own Auto (an AI reviewer), so ask has to
# choose Default explicitly; it has no --mode value, only the setting.
function agy {
    local arg mode
    __cortland_agy_elsewhere "$@" && return 1
    # In a sandboxed pane, agy uses its workspace's folder. Before any subcommand,
    # and without agy's background server, which would be one for all panes.
    if [ -n "$CORTLAND_AGY_DIR" ]; then
        case " $1" in " --gemini_dir"*) ;; *) set -- "--gemini_dir=$CORTLAND_AGY_DIR" --no-server "$@" ;; esac
    fi
    for arg in "$@"; do
        case "$arg" in
            --mode|--mode=*|--dangerously-skip-permissions|--settings|--settings=*) command agy "$@"; return ;;
        esac
    done
    mode="$(__cortland_approval_mode)"
    case "$mode" in
        auto) command agy --mode accept-edits "$@" ;;
        review) command agy --mode auto "$@" ;;
        bypass) command agy --dangerously-skip-permissions "$@" ;;
        *) command agy --settings '{"agentMode":""}' "$@" ;;
    esac
}
"""# + agyElsewhere

    // MARK: - agy's conversations from sandboxed panes

    /// For both shells' `agy` and the worker shim: says why a conversation begun in a
    /// sandboxed pane (SandboxAgy.swift) can't be resumed outside while it has no link
    /// there. agy itself only says it isn't found.
    private static let agyElsewhere = #"""

__cortland_agy_elsewhere() {
    [ -n "$CORTLAND_AGY_DIR" ] && return 1
    local arg prev="" id="" db root
    for arg in "$@"; do
        case "$prev" in --conversation|--resume|-r) id="$arg" ;; esac
        case "$arg" in --conversation=*|--resume=*) id="${arg#*=}" ;; esac
        prev="$arg"
    done
    case "$id" in ""|*[!0-9a-f-]*) return 1 ;; esac
    [ -e "$HOME/.gemini/antigravity-cli/conversations/$id.db" ] && return 1
    db="$(command find "$HOME/Library/Application Support/Cortland/sandbox-agents" -mindepth 7 -maxdepth 7 -type f -path "*/agy/*/conversations/$id.db" 2>/dev/null | command head -n 1)"
    [ -n "$db" ] || return 1
    root="$(command plutil -extract root raw -o - "${db%/agy/*}/workspace.json" 2>/dev/null)"
    printf '%s\n' "This agy conversation belongs to the sandboxed panes of ${root:-another workspace}. If one is still open, close them all and try again in a moment. Or resume it in a sandboxed pane there." >&2
}
"""#

    // MARK: - Sandbox shim contents

    /// PATH shim for `swift` in sandboxed panes and their checks. SwiftPM has
    /// only a flag to turn its sandbox off. PATH itself stays as it is, so a
    /// `swift` started by what this runs finds the shim too.
    static let swiftShim = #"""
#!/bin/sh
# Cortland sandbox shim (swift), written and refreshed by Cortland at launch.
# macOS can't start SwiftPM's sandbox inside Cortland's, which already confines it.
shim_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
rest=
old_ifs=$IFS
IFS=:
set -f
for dir in $PATH; do
    [ "$(CDPATH= cd -- "$dir" 2>/dev/null && pwd -P)" = "$shim_dir" ] && continue
    rest="${rest:+$rest:}$dir"
done
set +f
IFS=$old_ifs
real=$(PATH=$rest; command -v swift) || { echo "swift: command not found" >&2; exit 127; }

case "$1 $2" in
    "package --version") exec "$real" "$@" ;;  # takes no other option
esac
case "$1" in
    build|test|run|package)
        command=$1
        shift
        exec "$real" "$command" --disable-sandbox "$@" ;;
esac
exec "$real" "$@"
"""#

    /// PATH shim for `open` in sandboxed panes and their checks, which can't
    /// open anything themselves: Cortland opens web links for them.
    static let openShim = #"""
#!/bin/sh
# Cortland sandbox shim (open), written and refreshed by Cortland at launch.
# A sandboxed pane can't start apps. Cortland opens its web links.
while [ $# -gt 1 ]; do
    case "$1" in
        -g|-u) shift ;;
        *) break ;;
    esac
done
if [ $# -eq 1 ]; then
    case "$1" in
        [Hh][Tt][Tt][Pp]://*|[Hh][Tt][Tt][Pp][Ss]://*)
            ctl=$(command -v cortland-ctl) || { echo "cortland-ctl: command not found" >&2; exit 127; }
            exec "$ctl" open-url "$1" ;;
    esac
fi
echo "open: a sandboxed pane can open only web links (http and https). Open anything else from an ordinary pane." >&2
exit 1
"""#

    // MARK: - Worker shim contents

    /// Shared preamble: drops the shim's own directory from PATH (comparing
    /// physical paths, so a symlinked PATH entry can't leave the shim first and
    /// make it exec itself forever), then resolves the live approval mode the
    /// same way the interactive wrappers do.
    private static let shimPreamble = #"""
shim_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
new_path=
old_ifs=$IFS
IFS=:
for dir in $PATH; do
    phys=$(CDPATH= cd -- "$dir" 2>/dev/null && pwd)
    [ "$phys" = "$shim_dir" ] && continue
    new_path="${new_path:+$new_path:}$dir"
done
IFS=$old_ifs
PATH=$new_path
export PATH

mode="$CORTLAND_APPROVAL_MODE"
if [ -n "$CORTLAND_APPROVAL_MODE_FILE" ] && [ -r "$CORTLAND_APPROVAL_MODE_FILE" ]; then
    IFS= read -r mode < "$CORTLAND_APPROVAL_MODE_FILE"
fi
"""#

    /// PATH shim for `claude` in Cortland worker panes. Explicit caller flags
    /// always win; the mode cases mirror the interactive wrapper exactly.
    static let claudeShim = #"""
#!/bin/sh
# Cortland worker shim (claude) — written and refreshed by Cortland at launch.
# Worker panes prepend this directory to PATH so `claude` picks up the pane's
# approval mode even when a wrapper (e.g. `sh -c 'exec claude …'`) hides it
# from Cortland's argv injection.

"""# + shimPreamble + #"""


# Claude's background session commands aren't commands after a flag.
case "${1-}" in
    attach|logs|stop|kill|rm|respawn) exec claude "$@" ;;
esac

for arg in "$@"; do
    case "$arg" in
        --permission-mode|--permission-mode=*) exec claude "$@" ;;
    esac
done

case "$mode" in
    auto) exec claude --permission-mode acceptEdits "$@" ;;
    review) exec claude --permission-mode auto "$@" ;;
    bypass) exec claude --permission-mode bypassPermissions "$@" ;;
    *) exec claude --permission-mode default "$@" ;;
esac
"""#

    /// PATH shim for `codex` in Cortland worker panes. Same contract as the
    /// claude shim.
    static let codexShim = #"""
#!/bin/sh
# Cortland worker shim (codex) — written and refreshed by Cortland at launch.
# Worker panes prepend this directory to PATH so `codex` picks up the pane's
# approval mode even when a wrapper (e.g. `sh -c 'exec codex …'`) hides it
# from Cortland's argv injection.

"""# + shimPreamble + #"""


prev=""
for arg in "$@"; do
    case "$arg" in
        --sandbox|--sandbox=*|-s|-s=*|--ask-for-approval|--ask-for-approval=*|-a|-a=*|--full-auto|--yolo|--dangerously-bypass-approvals-and-sandbox|-c=approvals_reviewer=*|--config=approvals_reviewer=*)
            exec codex "$@" ;;
        # Bare `approvals_reviewer=…` is a caller's own reviewer only as the
        # value of a preceding -c/--config; anywhere else it is prose.
        approvals_reviewer=*)
            case "$prev" in
                -c|--config) exec codex "$@" ;;
            esac ;;
    esac
    prev="$arg"
done

# See the interactive wrapper: the status hooks Codex spawns inherit this, and
# it is the only way they can tell a machine-answered approval request from one
# the human has to answer.
# Codex's own sandbox can't start inside Cortland's.
writable=workspace-write
[ "$CORTLAND_SANDBOX" = 1 ] && writable=danger-full-access
case "$mode" in
    auto) export CORTLAND_ACTIVE_APPROVAL_REVIEWER=user
        exec codex --sandbox "$writable" --ask-for-approval on-request -c approvals_reviewer=user "$@" ;;
    review) export CORTLAND_ACTIVE_APPROVAL_REVIEWER=auto_review
        exec codex --sandbox "$writable" --ask-for-approval on-request -c approvals_reviewer=auto_review "$@" ;;
    bypass) export CORTLAND_ACTIVE_APPROVAL_REVIEWER=user
        exec codex --sandbox danger-full-access --ask-for-approval never "$@" ;;
    *) export CORTLAND_ACTIVE_APPROVAL_REVIEWER=user
        exec codex --sandbox read-only --ask-for-approval on-request -c approvals_reviewer=user "$@" ;;
esac
"""#

    /// PATH shim for `agy` in Cortland worker panes. Same contract as the
    /// claude shim; the mode cases mirror the interactive wrapper.
    static let agyShim = #"""
#!/bin/sh
# Cortland worker shim (agy), written and refreshed by Cortland at launch.
# Worker panes prepend this directory to PATH so `agy` picks up the pane's
# approval mode even when a wrapper (e.g. `sh -c 'exec agy ...'`) hides it
# from Cortland's argv injection.

"""# + shimPreamble + agyElsewhere + #"""

__cortland_agy_elsewhere "$@" && exit 1
# In a sandboxed pane, agy uses its workspace's folder. Before any subcommand,
# and without agy's background server, which would be one for all panes.
if [ -n "$CORTLAND_AGY_DIR" ]; then
    case " $1" in " --gemini_dir"*) ;; *) set -- "--gemini_dir=$CORTLAND_AGY_DIR" --no-server "$@" ;; esac
fi
for arg in "$@"; do
    case "$arg" in
        --mode|--mode=*|--dangerously-skip-permissions|--settings|--settings=*) exec agy "$@" ;;
    esac
done

case "$mode" in
    auto) exec agy --mode accept-edits "$@" ;;
    review) exec agy --mode auto "$@" ;;
    bypass) exec agy --dangerously-skip-permissions "$@" ;;
    *) exec agy --settings '{"agentMode":""}' "$@" ;;
esac
"""#
}
