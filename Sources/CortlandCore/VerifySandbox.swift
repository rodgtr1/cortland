import Foundation

// Checks for a sandboxed agent: what it wrote runs in its sandbox, under the
// profile its pane started with. The checkout isn't fingerprinted for such a
// run: git out here would read a config (a nested repository's fsmonitor or
// filters) the agent could write. So the run never reuses an earlier pass, and
// none is reused from it.

extension Verify {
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
        private let controlSocketPath: String
        private let daemonSocketPath: String
        private let keptVariables: [String]

        /// The Seatbelt profile.
        public var profile: String {
            Sandbox(rules: rules, allowNetwork: allowNetwork, controlSocketPath: controlSocketPath,
                    daemonSocketPath: daemonSocketPath).profile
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
                rules: sandbox.rules, allowNetwork: sandbox.allowNetwork,
                controlSocketPath: controlSocketPath, daemonSocketPath: daemonSocketPath,
                keptVariables: config.env + (config.profile(workspaceRoot: workspace, home: home)?.env ?? [])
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

        /// What of `environment` the commands get, as a sandboxed pane does.
        public func environment(_ environment: [String: String]) -> [String: String] {
            var env = environment
            for name in Sandbox.environmentToUnset(Array(env.keys), keep: keptVariables + ["NO_COLOR"]) { env[name] = nil }
            return env.merging(Sandbox.environmentToSet) { own, _ in own }
        }

        /// `spawn`, with every command in this sandbox.
        public func spawner(_ spawn: @escaping Spawner) -> Spawner {
            let profile = profile
            return { request, lock, done in
                var request = request
                request.profile = profile
                return spawn(request, lock, done)
            }
        }
    }
}
