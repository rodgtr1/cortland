import CortlandProof
import Darwin
import Foundation

/// What a program in a sandboxed pane may ask of Cortland over the control
/// socket. It's decided by who is calling, as cortlandd and the window both
/// find the caller's pane from its process, never by what the request says.
public enum SandboxCaller {
    public enum Standing: Equatable, Sendable {
        case unrestricted
        /// From a sandboxed pane: held to the rules here.
        case restricted
        /// Sandboxed, or gone, and in no pane Cortland can find.
        case refused
    }

    /// `inPane`: whether the caller's pane is sandboxed, nil when it has none.
    /// `isSandboxed` is asked only about a caller with no pane: Claude Code
    /// sandboxes its own commands in ordinary panes, and those match theirs.
    /// `selfSandboxed`: Cortland itself runs in a sandbox, as its tests do.
    /// It can't start sandboxed panes there, and every caller looks sandboxed.
    public static func standing(
        inPane: Bool?, selfSandboxed: Bool, isSandboxed: () -> Bool
    ) -> Standing {
        if let inPane { return inPane ? .restricted : .unrestricted }
        return !selfSandboxed && isSandboxed() ? .refused : .unrestricted
    }

    private typealias Check = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32

    /// Whether the process runs in a macOS sandbox. True as well for one that
    /// has ended or can't be asked about, so an unknown caller isn't trusted.
    public static func isSandboxed(pid: pid_t) -> Bool {
        guard pid > 0, let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sandbox_check") else { return true }
        return unsafeBitCast(symbol, to: Check.self)(pid, nil, 0) != 0
    }

    public static let selfSandboxed = isSandboxed(pid: getpid())

    // MARK: - Which panes

    /// Whether a caller in `caller` may act on a pane in `target` (nil: not
    /// sandboxed): one confined at least as tightly as itself.
    public static func mayDrive(_ caller: PaneLaunch.SandboxState, _ target: PaneLaunch.SandboxState?) -> Bool {
        guard let target else { return false }
        if !caller.allowNetwork && target.allowNetwork { return false }
        if target.allowNetwork, let hosts = caller.hosts {
            guard let theirs = target.hosts,
                  AllowedHosts.parse(theirs).hosts.allowsNoMoreThan(AllowedHosts.parse(hosts).hosts) else { return false }
        }
        guard let targetRoot = target.workspace else { return true }
        guard let root = caller.workspace else { return false }
        return Sandbox.isWithin(Sandbox.realPath(targetRoot), Sandbox.realPath(root))
    }

    // MARK: - Refusals

    /// Never from a sandboxed pane, whatever they name. Approvals are the
    /// person's, removing worktrees reaches outside the workspace, and an
    /// extension's commands run outside the sandbox. The `agent_*` verbs act on
    /// the active tab, whichever that is.
    public static let refusedActions: Set<String> = [
        "focus_attention", "approval_list", "approval_resolve", "worktree_remove", "worktree_prune",
        "extension_validate", "extension_install", "extension_update",
        "agent_ready", "agent_busy", "agent_done", "agent_idle",
        "task_proof_try", "task_proof_again",
    ]

    public static func refusal(_ action: String) -> String { "Not allowed from a sandboxed pane: \(action)" }

    public static func unknownPane(_ action: String) -> String {
        "Not allowed from a sandboxed pane Cortland can't find: \(action)"
    }

    public static let paneRefusal = "Not allowed from a sandboxed pane: it can act only on itself and on sandboxed panes "
        + "confined at least as tightly (the same workspace or one inside it, offline if it is, and limited to "
        + "hosts it can reach if it is limited)"

    public static let childrenRefusal = "Not allowed from a sandboxed pane: it can wait only for its own workers"

    /// Until proofs run in the pane's sandbox, starting one from it would run
    /// the workspace's code outside. Its checks do (`Verify.Confinement`).
    public static let proofRefusal = "Not allowed from a sandboxed pane: Cortland runs a proof's commands and takes its "
        + "screenshots outside the sandbox. Run them in this pane, and send what they showed"

    /// Why Cortland doesn't start the site of a pane limited to listed hosts, as on Linux.
    public static let listedSiteRefusal = "the agent's sandbox reaches only the hosts in allow_hosts, so its site can't run "
        + "in it where a browser out here could reach it"

    // MARK: - Folders and files

    public struct Refusal: Error, Equatable, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
    }

    /// Where a pane a sandboxed caller opens starts: the folder it asked for,
    /// which must be in its workspace, else `fallback` if that is, else the
    /// workspace (the home folder without one). `realPath` finds where a path
    /// leads, unless the folders are on another machine.
    public static func directory(
        for caller: PaneLaunch.SandboxState, requested: String?, fallback: String, home: String,
        realPath: (String) -> String = { Sandbox.realPath($0) }
    ) -> Result<String, Refusal> {
        func inside(_ path: String) -> String? {
            guard let workspace = caller.workspace, path.hasPrefix("/") else { return nil }
            let real = realPath(path)
            return Sandbox.isWithin(real, realPath(workspace)) ? real : nil
        }
        if let requested, !requested.isEmpty {
            if let folder = inside(requested) { return .success(folder) }
            return .failure(Refusal("A sandboxed pane can open panes only inside its own workspace "
                + "(\(caller.workspace ?? "it has none"))"))
        }
        return .success(inside(fallback) ?? caller.workspace ?? home)
    }

    /// The sandbox a split a sandboxed caller asks for never exceeds: the
    /// workspace of the pane it splits, offline or limited to hosts as the caller is.
    public static func sandbox(splitting source: PaneLaunch.SandboxState, for caller: PaneLaunch.SandboxState) -> PaneLaunch.SandboxState {
        PaneLaunch.SandboxState(root: source.root, allowNetwork: caller.allowNetwork, hosts: caller.hosts,
                                gitConfigProtected: source.gitConfigProtected)
    }

    /// The same for a worktree of its own repository, once `worktreeRefusal`
    /// has nothing against it: the worktree is the workspace.
    public static func sandbox(worktree path: String, for caller: PaneLaunch.SandboxState) -> PaneLaunch.SandboxState {
        PaneLaunch.SandboxState(root: Sandbox.realPath(path), allowNetwork: caller.allowNetwork, hosts: caller.hosts,
                                gitConfigProtected: caller.gitConfigProtected)
    }

    /// The repository for a worktree opened beside a sandboxed pane, whoever
    /// asks: Cortland runs git there, outside the sandbox, so it's never the
    /// folder the pane is in, and only one whose git config it can't write.
    public static func worktreeRepository(beside source: PaneLaunch.SandboxState) -> Result<String, Refusal> {
        guard let workspace = source.workspace, source.gitConfigProtected else {
            return .failure(Refusal("A worktree can be opened beside a sandboxed pane only if that pane was started in a "
                + "git repository"))
        }
        return .success(workspace)
    }

    /// The same for a sandboxed caller: its own repository.
    public static func worktreeRepository(for caller: PaneLaunch.SandboxState) -> Result<String, Refusal> {
        guard let workspace = caller.workspace else {
            return .failure(Refusal("A sandboxed pane without a workspace can't open a worktree"))
        }
        guard caller.gitConfigProtected else {
            return .failure(Refusal("A worktree can be opened from a sandboxed pane only in the repository it was started in"))
        }
        return .success(workspace)
    }

    /// Why a sandboxed caller can't have the worktree git gave for `branch`:
    /// git's list has entries the sandbox can write, so it must be the one
    /// Cortland makes for the branch, beside the repository.
    public static func worktreeRefusal(branch: String, path: String, repository: String) -> Refusal? {
        let expected = WorktreeCore.worktreePath(forBranch: branch, repoRoot: repository)
        if Sandbox.realPath(path) == Sandbox.realPath(expected) { return nil }
        return Refusal("Branch '\(branch)' is checked out at \(path), outside where a sandboxed pane may open a worktree "
            + "(\(expected))")
    }

    /// Whether `--repo path`, from a pane sandboxed in `workspace`, names the
    /// repository at `root`, which is its own.
    public static func isOwnRepository(_ path: String, root: String, workspace: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let real = Sandbox.realPath(path)
        return real == Sandbox.realPath(root) || Sandbox.isWithin(real, Sandbox.realPath(workspace))
    }

    public static func pathRefusal(_ caller: PaneLaunch.SandboxState) -> String {
        "Not allowed from a sandboxed pane: it can show changes only to files in its own workspace "
            + "(\(caller.workspace ?? "it has none")) or its proof folder"
    }

    public static let worktreeListRefusal =
        "Worktrees can be listed from a sandboxed pane only in the repository it was started in"
    public static let focusedWorktreeRefusal =
        "The focused pane is sandboxed and wasn't started in a git repository: name one with --cwd"

    /// Whether a caller may show a diff of `path`: in its workspace, or in its
    /// own proof folder. Both what the path leads to and what it says must be,
    /// since `..` after a link can mean either.
    public static func mayShow(_ path: String, from caller: PaneLaunch.SandboxState, paneID: String, ownPane: Bool) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var roots: [String] = []
        if let workspace = caller.workspace { roots.append(Sandbox.realPath(workspace)) }
        let proof = ownPane ? ProofFolder.relativePath(paneID: paneID).map {
            Sandbox.realPath(ProofFolder.temporaryFolder) + "/" + $0
        } : nil
        return [ApprovalPolicy.canonical(path), Sandbox.realPath((path as NSString).standardizingPath)].allSatisfy { reading in
            let real = Sandbox.realPath(reading)
            return roots.contains { Sandbox.isWithin(real, $0) }
                || proof.map { real != $0 && Sandbox.isWithin(real, $0) } == true
        }
    }
}

extension Queue {
    /// The repository whose queue a pane sandboxed in `workspace` uses: its
    /// main checkout, found without running git or following anything the
    /// sandbox could have written. A linked worktree's `.git` counts only once
    /// that repository names the worktree back.
    public static func sandboxedRoot(_ workspace: String) -> Result<String, SandboxCaller.Refusal> {
        func fail(_ why: String) -> Result<String, SandboxCaller.Refusal> { .failure(SandboxCaller.Refusal(why)) }
        func canonical(_ path: String) -> String? {
            guard let real = realpath(path, nil) else { return nil }
            defer { free(real) }
            return String(cString: real)
        }
        func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        func line(_ path: String) -> String {
            let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            return (text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces)
        }
        func kind(_ path: String) -> mode_t? {
            var info = stat()
            return lstat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
        }

        guard let workspace = canonical(workspace) else { return fail("its workspace, \(workspace), isn't there") }
        var folder = workspace
        while kind(folder + "/.git") == nil {
            guard folder != "/", folder.count > 1 else { return fail("its workspace, \(workspace), isn't in a git repository") }
            folder = parent(folder)
        }
        let dotGit = folder + "/.git"
        if kind(dotGit) == S_IFLNK, Sandbox.isWithin(folder, workspace) {
            return fail("\(dotGit) is a link, which the sandbox could have pointed anywhere")
        }
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: dotGit, isDirectory: &isFolder), isFolder.boolValue { return .success(folder) }

        let first = line(dotGit)
        guard first.hasPrefix("gitdir:") else { return fail("\(dotGit) isn't a git worktree's .git file") }
        let named = first.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        let unconfirmed = fail("its worktree's link to \(named) isn't confirmed by that repository's main checkout")
        guard let admin = canonical(named.hasPrefix("/") ? named : folder + "/" + named) else { return unconfirmed }
        let gitDir = parent(parent(admin))
        let main = parent(gitDir)
        guard name(parent(admin)) == "worktrees", name(gitDir) == ".git",
              ![admin, gitDir, main].contains(where: { Sandbox.isWithin($0, workspace) }),
              canonical(main + "/.git") == gitDir else { return unconfirmed }
        let back = line(admin + "/gitdir")
        guard !back.isEmpty, let confirmed = canonical(back.hasPrefix("/") ? back : admin + "/" + back),
              confirmed == canonical(dotGit) else { return unconfirmed }
        return .success(main)
    }
}
