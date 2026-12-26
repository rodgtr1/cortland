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
        private var rules: [Sandbox.Rule]
        private let allowNetwork: Bool
        private let controlSocketPath: String
        private let daemonSocketPath: String
        private let keptVariables: [String]

        /// The Seatbelt profile.
        public var profile: String {
            Sandbox(rules: rules, allowNetwork: allowNetwork, controlSocketPath: controlSocketPath,
                    daemonSocketPath: daemonSocketPath).profile
        }

        /// The sandbox for the commands of `root`, asked for by `pane`: its
        /// own when it has one, else that of any of `panes` which works in
        /// this checkout. nil: none does. Fails when they can't run in it.
        public static func of(root: String, pane: String, panes: [ConfinedPane], config: SandboxConfig, home: String,
                              controlSocketPath: String, daemonSocketPath: String) -> Result<Confinement?, QueueError> {
            let checkout = Sandbox.realPath(root)
            guard let found = panes.first(where: { $0.id == pane }) ?? panes.first(where: { p in
                guard let workspace = p.sandbox.workspace else { return false }
                return workspace == checkout
                    || Sandbox.isWithin(checkout, workspace) && Sandbox.isWithin(Sandbox.realPath(p.directory), checkout)
            }) else { return .success(nil) }
            func no(_ why: String) -> Result<Confinement?, QueueError> {
                .failure(QueueError("Checks don't run here: a sandboxed agent works in this repository, and \(why)"))
            }
            guard let workspace = found.sandbox.workspace else { return no("its sandbox has no workspace") }
            guard Sandbox.isWithin(checkout, workspace) else { return no("this repository isn't its sandbox's workspace") }
            guard !found.sandbox.rules.isEmpty else { return no("its sandbox's rules aren't known: open the pane again") }
            return .success(Confinement(
                rules: found.sandbox.rules, allowNetwork: found.sandbox.allowNetwork,
                controlSocketPath: controlSocketPath, daemonSocketPath: daemonSocketPath,
                keptVariables: config.env + (config.profile(workspaceRoot: workspace, home: home)?.env ?? [])
            ))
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
