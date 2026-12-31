import Foundation

// Checks for a sandboxed agent: what it wrote runs in its sandbox, under the
// profile its pane started with. The checkout isn't fingerprinted for such a
// run: git out here would read a config (a nested repository's fsmonitor or
// filters) the agent could write. So the run never reuses an earlier pass, and
// none is reused from it.

extension Verify {
    /// Runs a proxy's loop with the caller's own until what it returns is called.
    public typealias ProxyRunner = (EgressLoop) -> () -> Void

    /// A pane, as far as which sandbox a checkout's checks run in goes.
    public struct ConfinedPane {
        public var id: String
        /// Its working directory.
        public var directory: String
        public var sandbox: PaneLaunch.SandboxState

        public init(id: String, directory: String, sandbox: PaneLaunch.SandboxState) {
            self.id = id
            self.directory = directory
            self.sandbox = sandbox
        }
    }

    /// The sandbox a checkout's commands run in.
    public struct Confinement {
        public private(set) var rules: [Sandbox.Rule]
        private let allowNetwork: Bool
        /// The only hosts they can reach. Nil: any, or they're offline.
        private let hosts: [String]?
        private let home: String
        private let controlSocketPath: String
        private let daemonSocketPath: String
        private let keptVariables: [String]
        private let shimDirectory: String

        /// The Seatbelt profile. One limited to `hosts` runs nothing until it has a proxy.
        public var profile: String {
            profile(hosts.map { _ in Sandbox.ProxyAccess(port: 0, name: Sandbox.ProxyAccess.newName()) })
        }

        private func profile(_ proxy: Sandbox.ProxyAccess?) -> String {
            Sandbox(rules: rules, allowNetwork: allowNetwork, home: home, controlSocketPath: controlSocketPath,
                    daemonSocketPath: daemonSocketPath, proxy: proxy).profile
        }

        /// The sandbox for the commands of `root`: `own`, that of the pane
        /// they're for, else that of any of `panes` which works in this
        /// checkout. nil: none does. Fails when they can't run in it.
        /// - Parameter own: kept after the pane closes. Checks wait for git
        ///   and other lookups, and what it wrote stays in its sandbox.
        public static func of(root: String, own: PaneLaunch.SandboxState?, panes: [ConfinedPane], config: SandboxConfig,
                              home: String, controlSocketPath: String,
                              daemonSocketPath: String) -> Result<Confinement?, QueueError> {
            let checkout = Sandbox.realPath(root)
            guard let sandbox = own ?? panes.first(where: { p in
                guard let workspace = p.sandbox.workspace else { return false }
                return workspace == checkout
                    || Sandbox.isWithin(checkout, workspace) && Sandbox.isWithin(Sandbox.realPath(p.directory), checkout)
            })?.sandbox else { return .success(nil) }
            func no(_ why: String) -> Result<Confinement?, QueueError> {
                .failure(QueueError("Checks don't run here: a sandboxed agent works in this repository, and \(why)"))
            }
            guard let workspace = sandbox.workspace else { return no("its sandbox has no workspace") }
            guard Sandbox.isWithin(checkout, workspace) else { return no("this repository isn't its sandbox's workspace") }
            guard !sandbox.rules.isEmpty else { return no("its sandbox's rules aren't known: open the pane again") }
            return .success(Confinement(
                rules: Sandbox.withoutAgy(sandbox.rules), allowNetwork: sandbox.allowNetwork, hosts: sandbox.hosts,
                home: home, controlSocketPath: controlSocketPath, daemonSocketPath: daemonSocketPath,
                keptVariables: config.env + (config.profile(workspaceRoot: workspace, home: home)?.env ?? []),
                shimDirectory: PaneLaunch.sandboxShimDirectoryPath(home: home)
            ))
        }

        /// Whether git must take care in a checkout for which `of` gave this:
        /// a sandboxed agent works there, even if its checks can't run.
        public static func applies(_ found: Result<Confinement?, QueueError>) -> Bool {
            if case .success(nil) = found { return false }
            return true
        }

        /// The same sandbox for a base's checkout: `dir` is writable too, but
        /// not the file that says where its git data is, which git out here reads.
        public func opening(_ dir: String) -> Confinement {
            let dir = Sandbox.realPath(dir)
            var out = self
            out.rules.removeAll { $0.path == dir }
            out.rules += [Sandbox.Rule(path: dir, mode: .readWrite), Sandbox.Rule(path: dir + "/.git", mode: .readOnly)]
            return out
        }

        /// A sandbox of its own for the checks in `dir`, a disposable worktree
        /// no pane works in: `dir` is the workspace, with what `config` opens
        /// for it, and the repository's git data is only read, so they can't
        /// move a ref. Looks through all of `dir`.
        /// - Parameter environment: what the commands would run with.
        public static func ofWorktree(_ dir: String, config: SandboxConfig, home: String, environment: [String: String],
                                      controlSocketPath: String, daemonSocketPath: String) -> Result<Confinement, QueueError> {
            let dir = Sandbox.realPath(dir)
            guard let common = Sandbox.gitCommonDir(workspaceRoot: dir) else {
                return .failure(QueueError("\(dir) doesn't say where its git data is"))
            }
            let profile = config.profile(workspaceRoot: dir, home: home)
            let allowNetwork = config.allowNetwork && profile?.allowNetwork != false
            let temporary = environment["TMPDIR"].flatMap { $0.hasPrefix("/") ? $0 : nil }
            var rules = Sandbox(Sandbox.Options(
                workspaceRoot: dir, allowNetwork: allowNetwork,
                extraReadWrite: config.extraReadWrite + (profile?.extraReadWrite ?? []),
                extraReadOnly: config.extraReadOnly + (profile?.extraReadOnly ?? []),
                home: home, temporaryDirectory: temporary ?? NSTemporaryDirectory(),
                controlSocketPath: controlSocketPath, daemonSocketPath: daemonSocketPath
            )).describe()
            guard rules.contains(Sandbox.Rule(path: dir, mode: .readWrite)) else {
                return .failure(QueueError("\(dir) can't be a sandbox's workspace"))
            }
            // Whatever opened it, `config` too.
            rules.removeAll { $0.mode == .readWrite && Sandbox.isWithin($0.path, common) || $0.path == common }
            rules.append(Sandbox.Rule(path: common, mode: .readOnly))
            return .success(Confinement(
                rules: rules, allowNetwork: allowNetwork, hosts: allowNetwork ? config.hosts(with: profile) : nil,
                home: home, controlSocketPath: controlSocketPath, daemonSocketPath: daemonSocketPath, keptVariables: config.env + (profile?.env ?? []),
                shimDirectory: PaneLaunch.sandboxShimDirectoryPath(home: home)
            ))
        }

        /// What of `environment` the commands get, as a sandboxed pane does.
        public func environment(_ environment: [String: String]) -> [String: String] {
            var env = environment
            for name in Sandbox.environmentToUnset(Array(env.keys), keep: keptVariables + ["NO_COLOR"]) { env[name] = nil }
            if env["CLAUDE_CONFIG_DIR"] == nil { env.merge(Sandbox.claudeEnvironment(in: rules)) { $1 } }
            if env["PI_CODING_AGENT_DIR"] == nil { env.merge(Sandbox.piEnvironment(in: rules)) { $1 } }
            if env["CODEX_HOME"] == nil { env.merge(Sandbox.codexEnvironment(in: rules)) { $1 } }
            env["PATH"] = shimDirectory + ":" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            return env.merging(Sandbox.environmentToSet) { own, _ in own }
        }

        /// `spawn`, with every command in this sandbox. One limited to `hosts` gets
        /// a proxy of its own while it runs, on the loop `runProxy` says, or it
        /// doesn't start.
        public func spawner(_ spawn: @escaping Spawner, later: @escaping Later, runProxy: @escaping ProxyRunner) -> Spawner {
            guard let hosts else {
                let profile = profile
                return { request, lock, done in
                    var request = request
                    request.profile = profile
                    return spawn(request, lock, done)
                }
            }
            return { request, lock, done in
                let proxy = EgressProxy(hosts: AllowedHosts.parse(hosts).hosts)
                var refused = RefusedHosts()
                proxy.onRefused = { refused.add($0, port: $1) }
                do {
                    let access = try proxy.start()
                    let release = runProxy(proxy.loop)
                    func close() {
                        proxy.stop()
                        release()
                    }
                    var request = request
                    request.profile = profile(access)
                    request.environment.merge(access.environment) { $1 }
                    let cancel = spawn(request, lock) { ended in
                        close()
                        var ended = ended
                        if ended.state != .passed, !refused.isEmpty {
                            let names = refused.hosts.map(\.entry).joined(separator: ", ")
                            ended.output += Data("\nCortland: its sandbox refused \(names) (allow_hosts in config.toml).\n".utf8)
                        }
                        done(ended)
                    }
                    return {
                        cancel()
                        close()
                    }
                } catch {
                    let why = "Couldn't start: its sandbox reaches only the hosts in allow_hosts, and the proxy for them "
                        + "isn't there (\(error))"
                    var cancelled = false
                    // Once whoever started it is done setting up, as if it had run.
                    later {
                        if !cancelled { done(Ended(state: .failed, exitCode: -1, output: Data(why.utf8), durationMs: 0)) }
                    }
                    return { cancelled = true }
                }
            }
        }
    }
}
