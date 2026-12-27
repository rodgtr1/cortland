import Darwin
import Foundation

/// The checkouts a sandboxed agent has worked in, on this Mac. What it wrote
/// stays when its pane closes, and cortlandd and the window both run git
/// there, so they're kept in a file: in Cortland's config folder, which no
/// sandbox can write.
public enum SandboxedCheckouts {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var chosenPath: String?
    /// Kept here too, should the file not be writable.
    nonisolated(unsafe) private static var remembered: [String: Bool] = [:]

    /// The file: `{"<folder>": <its git config is protected>}`. Tests choose their own.
    public static var path: String {
        get {
            let home = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
            return lock.withLock { chosenPath } ?? home + "/.config/cortland/sandboxed-checkouts.json"
        }
        set {
            lock.withLock {
                chosenPath = newValue
                remembered = [:]
            }
        }
    }

    /// Notes a workspace as something sandboxed starts in it.
    /// `gitConfigProtected`: the sandbox can't write its git config. Once it
    /// could, that config isn't trusted again.
    public static func remember(_ folder: String, gitConfigProtected: Bool) {
        guard folder.hasPrefix("/") else { return }
        let folder = Sandbox.realPath(folder), path = path
        lock.withLock { remembered[folder] = gitConfigProtected && remembered[folder] != false }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        // cortlandd and the window may write at once.
        let fd = open(path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { close(fd) } }
        let before = read(path)
        var now = before.filter { FileManager.default.fileExists(atPath: $0.key) }
        now[folder] = gitConfigProtected && now[folder] != false
        guard now != before else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? encoder.encode(now).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private static func read(_ path: String) -> [String: Bool] {
        FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode([String: Bool].self, from: $0) } ?? [:]
    }

    /// Whose git config a command in a sandboxed checkout reads.
    enum Repository: String {
        /// The workspace's, which the agent can't write.
        case own
        /// One the agent can: a repository nested in the workspace, or a
        /// workspace that wasn't a repository when its pane started.
        case nested
    }

    /// nil: `folder` isn't in a sandboxed checkout.
    static func repository(at folder: String) -> Repository? {
        let folder = Sandbox.realPath(folder)
        let all = read(path).merging(lock.withLock { remembered }) { $0 && $1 }
        let holding = all.filter { Sandbox.isWithin(folder, $0.key) }
        guard let workspace = holding.keys.max(by: { $0.utf8.count < $1.utf8.count }) else { return nil }
        guard !holding.values.contains(false) else { return .nested }
        var at = folder
        while at != workspace {
            var info = stat()
            if lstat(at + "/.git", &info) == 0 { return .nested }
            at = (at as NSString).deletingLastPathComponent
        }
        return .own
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
/// - Those that do (a push, a rebase) run only with a config the agent can't write.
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
        return ("/bin/bash", ["-p", "-c", script, "cortland-git", repository.rawValue, String(at)] + arguments)
    }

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
    /// command. bash -p reads no startup file and takes no functions from the
    /// environment.
    private static let script = #"""
    kind=$1 count=$2; shift 2
    globals=("${@:1:count}"); shift "$count"
    command=$1; shift
    # git itself: /usr/bin/git is a stand-in that may start others to find it.
    real=$(/usr/bin/git --exec-path)/git
    [ -x "$real" ] || real=/usr/bin/git
    alone() { (ulimit -u 0; exec "$real" ${globals[@]+"${globals[@]}"} "$@"); }
    fail() { printf 'Cortland did not run git %s: %s\n' "$command" "$1" >&2; exit 128; }

    starts=
    case $command in
    rebase|merge|pull|push|fetch|ls-remote) starts=1 ;;
    commit) [ "$kind" = own ] && starts=1 ;;
    worktree) case $1 in add|remove) starts=1 ;; esac ;;
    esac
    if [ -n "$starts" ] && [ "$kind" != own ]; then
        fail 'a sandboxed agent works here and can write this repository'\''s git config, which chooses programs git runs. Run it in a terminal.'
    fi

    # In the environment rather than -c, which can't take a name with "=" in it.
    n=${GIT_CONFIG_COUNT:-0}
    with() { export "GIT_CONFIG_KEY_$n=$1" "GIT_CONFIG_VALUE_$n=$2"; n=$((n + 1)); export GIT_CONFIG_COUNT=$n; }
    SETTINGS
    filters=()
    while IFS= read -r -d '' key; do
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
    done < <(alone config --null --name-only --get-regexp '^(filter|hook|merge)\.')

    # The files that use a filter there is: those here, or with $1 those of a commit.
    filtered=()
    find_filtered() {
        local f path had seen of=() from=()
        [ -n "$1" ] && of=("--attr-source=$1") from=("--with-tree=$1")
        [ "$command" = add ] && from=(-co --exclude-standard)
        for f in ${filters[@]+"${filters[@]}"}; do
            while IFS= read -r -d '' path; do
                seen=
                for had in ${filtered[@]+"${filtered[@]}"}; do [ "$had" = "$path" ] && seen=1 && break; done
                [ -n "$seen" ] || filtered+=("$path")
            done < <(
                alone ${of[@]+"${of[@]}"} ls-files -z ${from[@]+"${from[@]}"} -- ":(top,attr:filter=$f)" 2>/dev/null \
                    || printf 'whatever uses filter %s\0' "$f")
        done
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
        fail "a sandboxed agent works in this checkout, so git's filters are off here, and these files use one: $(names). Run it in a terminal."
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
            find_filtered "${rest[1]:-HEAD}"
            refuse_filtered ;;
        checkout:*|checkout-index:*) find_filtered; refuse_filtered ${paths[@]+"${paths[@]}"} ;;
        add:*)
            # Into an index of Cortland's own, a file goes as it is.
            if [ -z "$GIT_INDEX_FILE" ]; then find_filtered; refuse_filtered ${paths[@]+"${paths[@]}"}; fi ;;
        status:*)
            find_filtered
            [ ${#filtered[@]} -gt 0 ] && printf 'NOTE%s\n' "$(names)" >&2 ;;
        esac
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
        # only takes the commit it's at, which is all add would store.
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
                    if [ -n "$all" ] || [ "$a" = "$link" ]; then alone update-index -- "$link" || exit; fi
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
