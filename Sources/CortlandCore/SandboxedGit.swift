import Darwin
import Foundation

/// The checkouts a sandboxed agent has worked in, on this Mac, and what each
/// one's sandbox could write. What it wrote stays when its pane closes, and
/// cortlandd and the window both run git there, so they're kept in a file: in
/// Cortland's config folder, which no sandbox can write.
public enum SandboxedCheckouts {
    /// By path, whether it and what's in it can be written, unless a path
    /// inside it says otherwise. Nowhere else can.
    typealias Writable = [String: Bool]

    /// Why a checkout couldn't be noted. Nothing sandboxed may start there:
    /// the other process would run git in it as in any other.
    public struct NotNoted: Error, CustomStringConvertible {
        public let description: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var chosenPath: String?
    /// What this process knows of, whatever the file says.
    nonisolated(unsafe) private static var noted: [String: Writable] = [:]

    /// The file: `{"<folder>": {"<path>": <can be written>}}`. Tests choose their own.
    public static var path: String {
        get {
            let home = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
            return lock.withLock { chosenPath } ?? home + "/.config/cortland/sandboxed-checkouts.json"
        }
        set {
            lock.withLock {
                chosenPath = newValue
                noted = [:]
            }
        }
    }

    /// Notes a sandbox's workspace for this process and, in the file, for
    /// every other. Call it before the sandboxed program starts.
    public static func remember(_ folder: String, rules: [Sandbox.Rule]) throws {
        note(folder, rules: rules)
        guard folder.hasPrefix("/") else { return }
        let folder = Sandbox.realPath(folder), path = path
        func fail(_ what: String) -> NotNoted {
            NotNoted(description: "Cortland can't \(what) \(path), where it notes the checkouts sandboxed agents work in")
        }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        // cortlandd and the window may write at once.
        let fd = open(path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw fail("write") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw fail("write") }
        guard let before = read(path) else { throw fail("read") }
        var now = before.filter { FileManager.default.fileExists(atPath: $0.key) }
        now[folder] = merged(writable(folder, rules), now[folder] ?? [:])
        guard now != before else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do { try encoder.encode(now).write(to: URL(fileURLWithPath: path), options: .atomic) } catch { throw fail("write") }
    }

    /// Notes a sandbox's workspace for this process only.
    public static func note(_ folder: String, rules: [Sandbox.Rule]) {
        guard folder.hasPrefix("/") else { return }
        let folder = Sandbox.realPath(folder), new = writable(folder, rules)
        lock.withLock { noted[folder] = merged(new, noted[folder] ?? [:]) }
    }

    /// nil: there is a file, but it can't be read.
    private static func read(_ path: String) -> [String: Writable]? {
        var info = stat()
        if lstat(path, &info) != 0, errno == ENOENT { return [:] }
        return FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode([String: Writable].self, from: $0) }
    }

    private static func writable(_ folder: String, _ rules: [Sandbox.Rule]) -> Writable {
        var out = Writable(rules.map { ($0.path, $0.mode == .readWrite) }, uniquingKeysWith: { $1 })
        // Rules that aren't known protect nothing in it.
        if out[folder] == nil { out[folder] = true }
        let all = out
        return all.filter { $0.value || isWritable(($0.key as NSString).deletingLastPathComponent, in: all) }
    }

    private static func isWritable(_ path: String, in all: Writable) -> Bool {
        var path = path
        while path != "/", !path.isEmpty {
            if let can = all[path] { return can }
            path = (path as NSString).deletingLastPathComponent
        }
        return all["/"] ?? false
    }

    /// What either could write: one kept from a path may follow one that wasn't.
    private static func merged(_ a: Writable, _ b: Writable) -> Writable {
        a.merging(b) { $0 || $1 }.filter { $0.value || !isWritable($0.key, in: a) && !isWritable($0.key, in: b) }
    }

    /// Whose repository a command in a sandboxed checkout is for.
    enum Repository: String {
        case workspace
        /// One nested in the workspace, which the agent may have made.
        case nested
        /// The file can't be read, so any checkout may be a sandboxed one.
        case unknown
    }

    /// nil: `folder` isn't in a sandboxed checkout. `writable`: what any of
    /// the sandboxes could write.
    static func repository(at folder: String) -> (kind: Repository, writable: Writable)? {
        let folder = Sandbox.realPath(folder), mine = lock.withLock { noted }
        guard let file = read(path) else { return (.unknown, [:]) }
        let all = file.merging(mine) { merged($0, $1) }
        guard let workspace = all.keys.filter({ Sandbox.isWithin(folder, $0) }).max(by: { $0.utf8.count < $1.utf8.count }) else {
            return nil
        }
        let writable = all.values.reduce([:]) { merged($0, $1) }
        var at = folder
        while at != workspace {
            var info = stat()
            if lstat(at + "/.git", &info) == 0 { return (.nested, writable) }
            at = (at as NSString).deletingLastPathComponent
        }
        return (.workspace, writable)
    }
}

/// git, run by Cortland outside the sandbox in a checkout a sandboxed agent
/// works in, so that nothing the checkout or a repository nested in it
/// configures or holds can run. `ProcessRunner`, and cortlandd's two ways of
/// running a program, start every git command through `command`; in any other
/// checkout it runs as asked.
///
/// - No fsmonitor, no hooks (a hooks folder's, and those git's config
///   defines), no external diff, textconv or merge driver, no filters.
/// - git doesn't look inside nested repositories: that runs another git, with
///   their config. One whose commit moved still shows as changed.
/// - A command that needs no other program can't start one: its process limit
///   is 0. So a config that changes between being read here and by git, or one
///   this doesn't know of, runs nothing either.
/// - Those that do (a push, a rebase, a signed commit) run only when the agent
///   can't write any config file git reads for them, included ones too, nor
///   any program those files, the environment or PATH would have git run.
/// - A new worktree sees config this checkout doesn't: an include can be for
///   its branch or its folder alone. So every file an include names counts
///   there, whatever its condition, before git makes anything.
/// - Without its filters git would write git-lfs's pointers in place of files,
///   or whole files in place of pointers. A command that would is refused.
public enum SandboxedGit {
    public static let executable = "/usr/bin/git"

    /// What to start for `arguments` to git, in `directory` unless they say.
    public static func command(_ arguments: [String], directory: String?) -> (executable: String, arguments: [String]) {
        let plain = (executable, arguments)
        var folder = directory.flatMap { $0.isEmpty ? nil : $0 } ?? FileManager.default.currentDirectoryPath
        var at = 0
        while at < arguments.count, arguments[at].hasPrefix("-") {
            if ["-C", "-c"].contains(arguments[at]) {
                guard at + 1 < arguments.count else { return plain }
                if arguments[at] == "-C" {
                    let next = arguments[at + 1]
                    folder = next.hasPrefix("/") ? next : folder + "/" + next
                }
                at += 1
            }
            at += 1
        }
        guard at < arguments.count else { return plain }
        var repository = SandboxedCheckouts.repository(at: folder)
        // Asked of the main checkout, it runs git status in the one it removes.
        if repository == nil, arguments[at] == "worktree", arguments.dropFirst(at + 1).first == "remove", let path = arguments.last {
            repository = SandboxedCheckouts.repository(at: path)
        }
        guard let repository else { return plain }
        let rules = repository.writable.sorted { $0.key < $1.key }.map { ($0.value ? "w" : "r") + $0.key }
        return ("/bin/bash", ["-p", "-c", script, "cortland-git", repository.kind.rawValue, String(at), String(rules.count)]
            + rules + arguments)
    }

    /// Whether git in `directory` takes this care.
    public static func guards(_ directory: String) -> Bool { SandboxedCheckouts.repository(at: directory) != nil }

    /// For a `checkout` or `checkout-index`, where `guards`: it writes
    /// nothing, and is refused if a file it would write uses a filter, by the
    /// attributes here or those of `commit`. Ask for each command of a change
    /// before the first, so none is refused halfway.
    public static func checking(against commit: String) -> [String: String] { [filtersVariable: "check:" + commit] }
    /// For the same command once that passed: the attributes files it writes
    /// don't change the answer.
    public static let checked = [filtersVariable: "checked"]
    private static let filtersVariable = "CORTLAND_GIT_FILTERS"

    /// `environment` for another program that runs git in `directory` (gh,
    /// which only asks it about branches and remotes).
    public static func environment(_ environment: [String: String], directory: String) -> [String: String] {
        guard SandboxedCheckouts.repository(at: directory) != nil else { return environment }
        var env = environment
        var n = Int(env["GIT_CONFIG_COUNT"] ?? ProcessInfo.processInfo.environment["GIT_CONFIG_COUNT"] ?? "") ?? 0
        for (key, value) in settings {
            env["GIT_CONFIG_KEY_\(n)"] = key
            env["GIT_CONFIG_VALUE_\(n)"] = value
            n += 1
        }
        env["GIT_CONFIG_COUNT"] = String(n)
        return env
    }

    /// The start of the line `git status` adds to stderr in a sandboxed
    /// checkout with files that use a filter.
    private static let notePrefix = "cortland-filters: "

    /// Why a file `git status` calls changed may not be, from its stderr; ""
    /// when nothing is in doubt.
    public static func filterNote(_ stderr: String) -> String {
        guard let line = stderr.split(separator: "\n").first(where: { $0.hasPrefix(notePrefix) }) else { return "" }
        return "A sandboxed agent works in this checkout, so git's filters are off here, and a file that uses one ("
            + line.dropFirst(notePrefix.count) + ") can show as changed when it isn't"
    }

    private static let settings = [
        ("core.fsmonitor", "false"), ("core.hooksPath", "/dev/null"), ("submodule.recurse", "false"),
        ("fetch.recurseSubmodules", "false"), ("push.recurseSubmodules", "no"), ("status.submoduleSummary", "false"),
        ("diff.submodule", "short"), ("log.showSignature", "false"),
        // A folder that only looks like a git directory isn't one.
        ("safe.bareRepository", "explicit"),
    ]

    /// $1: `Repository`. $2: how many of git's own options come before the
    /// command. $3: how many `Writable` entries follow, each "w" or "r" and
    /// its path. Then git's arguments. bash -p reads no startup file and takes no functions from the
    /// environment.
    private static var script: String { scriptText.replacingOccurrences(
        of: "UNREADABLE", with: SandboxedCheckouts.path.replacingOccurrences(of: "'", with: "")) }
    private static let scriptText = #"""
    kind=$1 count=$2 rules=("${@:4:$3}"); shift $((3 + $3))
    step=$CORTLAND_GIT_FILTERS; unset CORTLAND_GIT_FILTERS
    globals=("${@:1:count}"); shift "$count"
    command=$1; shift
    # git itself: /usr/bin/git is a stand-in that may start others to find it.
    real=$(/usr/bin/git --exec-path)/git
    [ -x "$real" ] || real=/usr/bin/git
    alone() { (ulimit -u 0; exec "$real" ${globals[@]+"${globals[@]}"} "$@"); }
    fail() { printf 'Cortland did not run git %s: %s\n' "$command" "$1" >&2; exit 128; }

    # Whether a sandbox can write $1, which has no links in it: the closest rule says.
    can_write() {
        local rule path best=-1 can=
        for rule in ${rules[@]+"${rules[@]}"}; do
            path=${rule#?}; [ "$path" = / ] && path=
            case $1/ in
            "$path"/*) [ ${#path} -gt $best ] && best=${#path} can=${rule%"${rule#?}"} ;;
            esac
        done
        [ "$can" = w ]
    }
    # Whether one can change what's at $1, or any link on the way to it.
    can_change() {
        local left=${1#/}/ at= part hops=0 target
        while [ -n "$left" ]; do
            part=${left%%/*} left=${left#*/}
            case $part in
            ''|.) continue ;;
            ..) at=${at%/*}; continue ;;
            esac
            if [ -L "$at/$part" ]; then
                can_write "$at/$part" && return 0
                hops=$((hops + 1)); [ $hops -gt 32 ] && return 0
                target=$(/usr/bin/readlink "$at/$part") || return 0
                case $target in /*) at= ;; esac
                left=$target/$left
            else
                at=$at/$part
            fi
        done
        resolved=$(/bin/realpath "$at" 2>/dev/null || printf %s "$at")
        can_write "$resolved"
    }
    # Sets $writable to the first config file git reads here that a sandbox can
    # write, or nothing, and then $files to all of them. One an include names
    # counts whether or not it's there, or its condition holds: the agent could
    # change either after this looks. $unread: one git couldn't read if every
    # condition held, by an include of no file or more than 10 deep, as in a loop.
    writable= files=() unread=
    writable_config() {
        local origin key value file at=0 i from=() to=() depth=() deeper=1
        writable='its git config'
        [ -n "$top" ] || return
        while IFS= read -r -d '' origin && IFS= read -r -d '' key; do
            case $origin in file:*) ;; *) continue ;; esac
            file=${origin#file:}
            case $file in /*) ;; *) file=$top/$file ;; esac
            for i in ${files[@]+"${files[@]}"}; do [ "$i" = "$file" ] && continue 2; done
            files+=("$file")
        done < <(alone config --null --show-origin --name-only --list)
        [ ${#files[@]} -eq 0 ] && return
        while [ $at -lt ${#files[@]} ]; do
            file=${files[$at]}; at=$((at + 1))
            if [ $at -gt 100 ] || can_change "$file"; then writable=$file; return; fi
            [ -e "$file" ] || continue
            while IFS= read -r -d '' value; do
                case $value in *$'\n'*) ;; *) unread=$file; continue ;; esac
                value=${value#*$'\n'}
                case $value in
                /*) ;;
                '~/'*) value=$HOME/${value#??} ;;
                '~'*|'%('*) writable=$value; return ;;
                *)
                    # A new worktree gets a copy of this file, elsewhere.
                    case $command:$file in worktree:*/config.worktree) writable=$value; return ;; esac
                    value=${file%/*}/$value ;;
                esac
                i=0
                while [ $i -lt ${#files[@]} ] && [ "${files[$i]}" != "$value" ]; do i=$((i + 1)); done
                files[$i]=$value
                [ -e "$value" ] && from+=($((at - 1))) to+=($i)
            done < <(alone config --file "$file" --null --get-regexp '^include(if\..*)?\.path$')
        done
        writable=
        # The deepest each can be: a loop only ever gets deeper.
        while [ -n "$deeper" ] && [ -z "$unread" ]; do
            deeper=
            for ((i = 0; i < ${#from[@]}; i++)); do
                at=$((${depth[${from[$i]}]:-0} + 1))
                [ $at -gt ${depth[${to[$i]}]:-0} ] || continue
                depth[${to[$i]}]=$at deeper=1
                [ $at -gt 10 ] && unread=${files[${to[$i]}]} && break
            done
        done
    }

    # What a program git would start comes to: $theirs says so when it's in the
    # checkout or anywhere else a sandbox can write. Each takes the setting that
    # names it first, and succeeds once it has found one.
    theirs=
    # $2: a path, from the top of the checkout, where git starts them.
    judge() {
        local path=$2
        case $path in /*) ;; *) path=$top/$path ;; esac
        if ! can_change "$path"; then
            case $resolved/ in "$top"/*) ;; *) return 1 ;; esac
        fi
        theirs="git here would run ${path//$'\n'/ } ($1), and a sandboxed agent can write there"
    }
    # $2: a name, looked for in $3 (folders, as in PATH).
    named() {
        local dirs=$3: dir
        while [ -n "$dirs" ]; do
            dir=${dirs%%:*} dirs=${dirs#*:}
            case $dir in /*) ;; *) dir=$top/$dir ;; esac
            if [ -f "$dir/$2" ] && [ -x "$dir/$2" ]; then judge "$1" "$dir/$2"; return; fi
        done
        return 1
    }
    program() { case $2 in */*) judge "$1" "$2" ;; ?*) named "$1" "$2" "$PATH" ;; *) return 1 ;; esac; }
    # $2: a command for the shell. Every path and program in it counts.
    shell_command() {
        local line=$2 word before= found=1
        line=${line//'${HOME}'/$HOME}; line=${line//'$HOME'/$HOME}
        set -f
        for word in $(printf %s "$line" | /usr/bin/tr '"\\;&|()<>=,:{}\n\t'"'" ' '); do
            case $word in
            '~/'*) word=$HOME/${word#??} ;;
            -c) before=; continue ;;
            -?*/*) word=${word#-?} ;;
            -*) continue ;;
            esac
            case $word in
            */*) judge "$1" "$word" && found=0 && break ;;
            *)
                named "$1" "$word" "$PATH" && found=0 && break
                # A file in the checkout, for an interpreter to run.
                case ${before##*/} in
                sh|bash|zsh|dash|ksh|python*|perl|ruby|node) judge "$1" "$word" && found=0 && break ;;
                *) [ -f "$top/$word" ] && judge "$1" "$word" && found=0 && break ;;
                esac ;;
            esac
            before=$word
        done
        set +f
        [ $found = 0 ] && return 0
        case $line in
        *'$'*|*'`'*) theirs="$1 is a shell command with variables in it, so Cortland can't tell whether a sandboxed agent can write what it runs" ;;
        *) return 1 ;;
        esac
    }
    # Looks at every program the settings git goes by here name.
    their_program() {
        local entry key value i openpgp=gpg x509=gpgsm sshsign=ssh-keygen askpass= ssh= keys= refs= hook= helpers=() left=()
        while IFS= read -r -d '' entry; do
            key=${entry%%$'\n'*} value=
            [ "$key" = "$entry" ] || value=${entry#*$'\n'}
            case $key in
            gpg.program|gpg.*.program|core.askpass)
                case $value in '~'*|'%('*|':('*) value=$(alone config --type=path --get "$key") ;; esac ;;
            esac
            case $key in
            gpg.program|gpg.openpgp.program) openpgp=$value ;;
            gpg.x509.program) x509=$value ;;
            gpg.ssh.program) sshsign=$value ;;
            gpg.ssh.defaultkeycommand) keys=$value ;;
            core.askpass) askpass=$value ;;
            core.sshcommand) ssh=$value ;;
            core.alternaterefscommand) refs=$value ;;
            uploadpack.packobjectshook) hook=$value ;;
            core.gitproxy) [ -z "$GIT_PROXY_COMMAND" ] && shell_command core.gitProxy "$value" && return ;;
            gc.recentobjectshook) shell_command gc.recentObjectsHook "$value" && return ;;
            remote.*.uploadpack|remote.*.receivepack) shell_command "$key" "$value" && return ;;
            remote.*.url|remote.*.pushurl)
                case $value in ext::*) shell_command "$key" "${value#ext::}" && return ;; esac ;;
            url.ext::*) value=${key#url.ext::}; shell_command url.ext::.insteadOf "${value%.*}" && return ;;
            credential.helper|credential.*.helper)
                if [ -n "$value" ]; then helpers+=("$entry"); continue; fi
                # An empty one drops those before it: all, or its own URL's.
                left=()
                for i in ${helpers[@]+"${helpers[@]}"}; do
                    [ "$key" = credential.helper ] || [ "${i%%$'\n'*}" = "$key" ] || left+=("$i")
                done
                helpers=(${left[@]+"${left[@]}"}) ;;
            esac
        done < <(alone config --null --get-regexp '^(gpg|core|uploadpack|gc|remote|url|credential)\.')
        for entry in ${helpers[@]+"${helpers[@]}"}; do
            key=${entry%%$'\n'*} value=${entry#*$'\n'}
            case $value in
            '!'*) shell_command "$key" "${value#?}" && return ;;
            /*|*[\;\&\|\$\`\<\>\(]*) shell_command "$key" "$value" && return ;;
            *) named "$key" "git-credential-${value%% *}" "${real%/*}:$PATH" && return ;;
            esac
        done
        program gpg.program "$openpgp" && return
        program gpg.x509.program "$x509" && return
        program gpg.ssh.program "$sshsign" && return
        shell_command gpg.ssh.defaultKeyCommand "$keys" && return
        shell_command core.alternateRefsCommand "$refs" && return
        shell_command uploadpack.packObjectsHook "$hook" && return
        # The first there is of each, as git has it.
        if [ -n "$GIT_SSH_COMMAND" ]; then shell_command GIT_SSH_COMMAND "$GIT_SSH_COMMAND" && return
        elif [ -n "$ssh" ]; then shell_command core.sshCommand "$ssh" && return
        elif [ -n "$GIT_SSH" ]; then program GIT_SSH "$GIT_SSH" && return
        else program 'ssh, on PATH' ssh && return
        fi
        if [ -n "$GIT_ASKPASS" ]; then program GIT_ASKPASS "$GIT_ASKPASS" && return
        else program core.askPass "$askpass" && return
        fi
        program SSH_ASKPASS "$SSH_ASKPASS" && return
        program GIT_PROXY_COMMAND "$GIT_PROXY_COMMAND"
    }
    # A push to a repository on this Mac runs its hooks, by its config.
    their_remote() {
        local remote= a branch url path
        for a in "$@"; do case $a in -*) ;; *) remote=$a; break ;; esac; done
        if [ -z "$remote" ]; then
            branch=$(alone symbolic-ref --short -q HEAD)
            remote=$(alone config "branch.$branch.pushRemote" || alone config remote.pushDefault \
                || alone config "branch.$branch.remote" || printf origin)
        fi
        while IFS= read -r url; do
            case $url in
            file://*) path=${url#file://}; path=/${path#*/}; path=$(printf %b "${path//\%/\\x}") ;;
            *://*|*::*) continue ;;
            *) path=$url; case ${url%%/*} in *:*) continue ;; esac ;;
            esac
            if judge "remote.$remote.url" "$path"; then
                theirs="git would run the hooks of the repository at $path (remote.$remote.url), and a sandboxed agent can write there"
                return
            fi
        done < <(alone remote get-url --push --all "$remote" 2>/dev/null || printf '%s\n' "$remote")
        return 1
    }
    # What a folder a sandbox can write holds isn't found by name either, even
    # if it's put there after this looks.
    trusted_path() {
        local dirs=$PATH: dir out=
        while [ -n "$dirs" ]; do
            dir=${dirs%%:*} dirs=${dirs#*:}
            case $dir in /*) judge PATH "$dir" || out=$out${out:+:}$dir ;; esac
        done
        printf %s "${out:-/usr/bin:/bin}"
    }

    top=$(alone rev-parse --path-format=absolute --show-toplevel 2>/dev/null)
    starts=
    case $command in
    rebase|merge|pull|push|fetch|ls-remote|commit) starts=1 ;;
    worktree) [ "$1" = add ] && starts=1 ;;
    esac
    if [ -n "$starts" ]; then
        why=
        case $kind in
        unknown) why='it can'\''t read UNREADABLE, which says where sandboxed agents work' ;;
        nested) why='a sandboxed agent works here and can write this repository'\''s git config, which chooses programs git runs' ;;
        *)
            writable_config
            if [ -n "$writable" ]; then
                why="a sandboxed agent works here and can write ${writable//$'\n'/ }, git config that chooses programs git runs"
            elif their_program || { [ "$command" = push ] && their_remote "$@"; }; then
                why=$theirs
            fi ;;
        esac
        if [ -n "$why" ]; then
            # An unsigned commit needs none of them.
            if [ "$command" != commit ] || [ "$(alone config --type=bool commit.gpgsign)" = true ]; then
                fail "$why. Run it in a terminal."
            fi
            starts=
        else
            PATH=$(trusted_path)
            # There's no terminal for an editor: git's own message will do.
            export PATH GIT_EDITOR=: GIT_SEQUENCE_EDITOR=:
        fi
    fi

    # Removing a worktree, git runs git status there, by that worktree's own
    # config. So that's asked here instead, and then git told to go ahead.
    asked=(${globals[@]+"${globals[@]}"}) removing=
    if [ "$command:$1" = worktree:remove ]; then
        removing=${!#}
        for a in "$@"; do case $a in -f|--force) removing= ;; esac; done
        case $removing in ''|/*) ;; *) fail "it needs the worktree's full path" ;; esac
        # With no .git there, it's git that says so.
        [ -e "$removing/.git" ] || removing=
        [ -n "$removing" ] && globals=(-C "$removing")
    fi

    # In the environment rather than -c, which can't take a name with "=" in it.
    n=${GIT_CONFIG_COUNT:-0}
    with() { export "GIT_CONFIG_KEY_$n=$1" "GIT_CONFIG_VALUE_$n=$2"; n=$((n + 1)); export GIT_CONFIG_COUNT=$n; }
    SETTINGS
    # The names of those settings here, and for a new worktree those of every
    # file it could read: "failed" and the file when git can't say.
    named_settings() {
        local file
        alone config --null --name-only --get-regexp '^(filter|hook|merge)\.'
        [ "$command:$1" = worktree:add ] || return
        [ -n "$unread" ] && printf 'failed %s\0' "$unread"
        for file in "${files[@]}"; do
            [ -e "$file" ] || continue
            # 1: it has none.
            if [ ! -d "$file" ] && [ -r "$file" ]; then
                alone config --file "$file" --null --name-only --get-regexp '^(filter|hook|merge)\.'
                [ $? -le 1 ] && continue
            fi
            printf 'failed %s\0' "$file"
        done
    }
    filters=()
    while IFS= read -r -d '' key; do
        case $key in
        'failed '*) key=${key#* }; fail "git can't read ${key//$'\n'/ }, which may set filters or hooks for the new worktree" ;;
        esac
        name=${key#*.}; name=${name%.*}
        case $key in
        filter.*.*)
            known=
            for f in ${filters[@]+"${filters[@]}"}; do [ "$f" = "$name" ] && known=1; done
            [ -n "$known" ] && continue
            filters+=("$name")
            for item in clean smudge process; do with "filter.$name.$item" ''; done
            with "filter.$name.required" false ;;
        hook.*.*) with "hook.$name.enabled" false ;;
        merge.*.driver) with "$key" false ;;  # fails, so the file conflicts
        esac
    done < <(named_settings "$@")

    # The files that use a filter there is: those here, or with $1 those of a commit.
    # $used: the filters they use. $2: where the attributes come from instead
    # of $1. $3, if given: another file of attributes. $fold, if set: whether
    # they match in either case.
    filtered=() used=() fold=
    find_filtered() {
        local f path had seen of=() from=()
        [ -n "$fold" ] && of=(-c "core.ignoreCase=$fold")
        [ $# -gt 2 ] && of+=(-c "core.attributesFile=$3")
        [ -n "$1" ] && of+=("--attr-source=${2:-$1}") from=("--with-tree=$1")
        [ "$command" = add ] && from=(-co --exclude-standard)
        for f in ${filters[@]+"${filters[@]}"}; do
            while IFS= read -r -d '' path; do
                case " ${used[*]} " in *" $f "*) ;; *) used+=("$f") ;; esac
                seen=
                for had in ${filtered[@]+"${filtered[@]}"}; do [ "$had" = "$path" ] && seen=1 && break; done
                [ -n "$seen" ] || filtered+=("$path")
            done < <(
                alone ${of[@]+"${of[@]}"} ls-files -z ${from[@]+"${from[@]}"} -- ":(top,attr:filter=$f)" 2>/dev/null \
                    || printf 'whatever uses filter %s\0' "$f")
        done
    }
    # The file a new worktree at $made takes $1, a core.attributesFile, to be.
    # It isn't there yet, so the way out of it is worked out by name.
    from_made() {
        local path=${1#:(optional)} at=$made
        case $path in ''|/*|'~'*|'%('*) printf %s "$path"; return ;; esac
        while :; do
            case $path in
            /*) path=${path#/} ;;
            ./*) path=${path#./} ;;
            ../*) path=${path#../} at=${at%/*} ;;
            *) break ;;
            esac
        done
        printf %s "$at/$path"
    }
    names() {
        local out= i=0 path
        for path in "${filtered[@]}"; do
            [ $i -lt 5 ] && out="$out${out:+, }${path//$'\n'/ }"
            i=$((i + 1))
        done
        [ $i -gt 5 ] && out="$out and $((i - 5)) more"
        printf '%s' "$out"
    }
    # $@: the paths the command writes; none for all.
    refuse_filtered() {
        local path target hit=()
        for path in ${filtered[@]+"${filtered[@]}"}; do
            [ $# -eq 0 ] && hit+=("$path")
            for target in "$@"; do
                target=${target%/}
                case $target in .|"$path") hit+=("$path"); break ;; esac
                case $path in "$target"/*|'whatever uses filter '*) hit+=("$path"); break ;; esac
            done
        done
        [ ${#hit[@]} -eq 0 ] && return
        filtered=("${hit[@]}")
        path=
        if [ "$command" = worktree ]; then path=" The filter: ${used[*]}."; path=${path//$'\n'/ }; fi
        fail "a sandboxed agent works in this checkout, so git's filters are off here, and these files use one: $(names). Run it in a terminal.$path"
    }

    paths=() dashes=
    for a in "$@"; do
        [ -n "$dashes" ] && paths+=("$a")
        [ "$a" = -- ] && dashes=1
    done
    if [ ${#filters[@]} -gt 0 ]; then
        case $command:$1 in
        rebase:--abort|merge:--abort) ;;
        rebase:*)
            find_filtered
            previous=
            for a in "$@"; do [ "$previous" = --onto ] && find_filtered "$a"; previous=$a; done
            refuse_filtered ;;
        merge:*) find_filtered; find_filtered "${!#}"; refuse_filtered ;;
        pull:*)
            find_filtered
            "$real" ${globals[@]+"${globals[@]}"} fetch || exit
            find_filtered '@{upstream}'
            refuse_filtered ;;
        worktree:add)
            rest=() skip=1
            for a in "$@"; do
                if [ -n "$skip" ]; then skip=; continue; fi
                case $a in -b) skip=1 ;; -*) ;; *) rest+=("$a") ;; esac
            done
            commit=${rest[1]:-HEAD}
            # Its config can name other attributes than this checkout's, or
            # leave git's default where this one's doesn't.
            made=${rest[0]%/}
            case $made in /*) ;; *) fail "it needs the worktree's full path" ;; esac
            made=$(/bin/realpath "${made%/*}/" 2>/dev/null || printf %s "${made%/*}")/${made##*/}
            sources=("$commit") attributes=("${XDG_CONFIG_HOME:-$HOME/.config}/git/attributes")
            for file in "${files[@]}"; do
                [ -e "$file" ] || continue
                while IFS= read -r -d '' value; do attributes+=("$(from_made "$value")"); done \
                    < <(alone config --file "$file" --null --get-all core.attributesFile)
                while IFS= read -r -d '' value; do
                    # Its HEAD is the commit it's made at.
                    case $value in
                    HEAD|HEAD[~^:]*) value=$commit${value#HEAD} ;;
                    @|@[~^:]*) value=$commit${value#@} ;;
                    esac
                    # One that isn't there is no attributes at all.
                    alone rev-parse --verify --quiet "$value^{tree}" >/dev/null 2>&1 && sources+=("$value")
                done < <(alone config --file "$file" --null --get-all attr.tree)
            done
            # Nor is one way of matching case enough: a rule can undo another.
            for fold in true false; do
                for source in "${sources[@]}"; do
                    find_filtered "$commit" "$source"
                    for value in "${attributes[@]}"; do find_filtered "$commit" "$source" "$value"; done
                done
            done
            refuse_filtered ;;
        checkout:*|checkout-index:*)
            if [ "$step" != checked ]; then
                find_filtered
                case $step in check:*) find_filtered "${step#check:}" ;; esac
                refuse_filtered ${paths[@]+"${paths[@]}"}
            fi ;;
        add:*)
            # Into an index of Cortland's own, a file goes as it is.
            if [ -z "$GIT_INDEX_FILE" ]; then find_filtered; refuse_filtered ${paths[@]+"${paths[@]}"}; fi ;;
        status:*)
            find_filtered
            [ ${#filtered[@]} -gt 0 ] && printf 'NOTE%s\n' "$(names)" >&2 ;;
        esac
    fi

    case $step in check:*) exit 0 ;; esac

    if [ -n "$removing" ]; then
        # git's own checks, in its words. Its status looks inside nested
        # repositories, but only once it has refused those in the index.
        dir=$(alone rev-parse --path-format=absolute --git-dir) || exit 128
        held=$(/bin/ls -A "$dir/modules" 2>/dev/null)
        while IFS= read -r -d '' entry; do
            case $entry in '160000 '*) [ -e "$removing/${entry#*$'\t'}/.git" ] && held=1 ;; esac
        done < <(alone ls-files -s -z)
        if [ -n "$held" ]; then
            printf 'fatal: working trees containing submodules cannot be moved or removed\n' >&2; exit 128
        fi
        changed=$(alone status --porcelain --ignore-submodules=dirty) || exit 128
        if [ -n "$changed" ]; then
            printf "fatal: '%s' contains modified or untracked files, use --force to delete it\n" "$removing" >&2
            find_filtered
            [ ${#filtered[@]} -gt 0 ] && printf "A sandboxed agent works there, so git's filters are off, and a file that uses one (%s) can show as changed when it isn't\n" "$(names)" >&2
            exit 128
        fi
        globals=(${asked[@]+"${asked[@]}"})
        set -- remove --force "$removing"
    fi

    case $command in
    status|diff|diff-index|diff-files)
        kept=(--ignore-submodules=dirty) dashes=
        [ "$command" = status ] || kept+=(--no-ext-diff --no-textconv)
        for a in "$@"; do
            [ "$a" = -- ] && dashes=1
            [ -z "$dashes" ] && case $a in --ignore-submodules|--ignore-submodules=*) continue ;; esac
            kept+=("$a")
        done
        set -- "${kept[@]}" ;;
    diff-tree|log|show) set -- --no-ext-diff --no-textconv "$@" ;;
    add)
        # add looks inside each nested repository in the index. update-index
        # only takes the commit it's at, which is all add would store, or
        # that it's gone.
        links=()
        while IFS= read -r -d '' entry; do
            case $entry in '160000 '*) links+=("${entry#*$'\t'}") ;; esac
        done < <(alone ls-files -s -z)
        if [ ${#links[@]} -gt 0 ]; then
            all=
            case "$*" in -A|.|'-A -- .') all=1; paths=(.) ;; esac
            left=()
            for a in ${paths[@]+"${paths[@]}"}; do
                own=
                for link in "${links[@]}"; do
                    if [ -n "$all" ] || [ "$a" = "$link" ]; then alone update-index --remove -- "$link" || exit; fi
                    [ "$a" = "$link" ] && own=1
                done
                [ -z "$own" ] && left+=("$a")
            done
            [ ${#left[@]} -eq 0 ] && exit 0
            set -- -A -- "${left[@]}"
            for link in "${links[@]}"; do set -- "$@" ":(top,exclude,literal)$link"; done
        fi ;;
    esac
    [ -n "$starts" ] || ulimit -u 0
    exec "$real" ${globals[@]+"${globals[@]}"} "$command" "$@"
    """#
        .replacingOccurrences(of: "SETTINGS", with: settings.map { "with \($0.0) \($0.1)" }.joined(separator: "\n"))
        .replacingOccurrences(of: "NOTE", with: notePrefix)
}
