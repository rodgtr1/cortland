import CortlandProof
import XCTest
@testable import Cortland

final class ApprovalPolicyTests: XCTestCase {
    // MARK: - Glob matching

    func testStarStaysWithinSegment() {
        XCTAssertTrue(ApprovalPolicy.glob("*.swift", matches: "/repo/Sources/Foo.swift"))
        XCTAssertFalse(ApprovalPolicy.glob("Sources/*.swift", matches: "/repo/Sources/Nested/Foo.swift"))
    }

    func testDoubleStarSpansSeparators() {
        XCTAssertTrue(ApprovalPolicy.glob("Sources/**", matches: "/repo/Sources/A/B/Foo.swift"))
        XCTAssertTrue(ApprovalPolicy.glob("**/secrets/**", matches: "/repo/app/secrets/key.pem"))
    }

    func testUnanchoredMatchesAnywhereOnBoundary() {
        XCTAssertTrue(ApprovalPolicy.glob(".env", matches: "/repo/.env"))
        // Must match on a path boundary, not a substring.
        XCTAssertFalse(ApprovalPolicy.glob(".env", matches: "/repo/.envrc"))
        XCTAssertFalse(ApprovalPolicy.glob("env", matches: "/repo/preventer"))
    }

    func testAnchoredPatternRequiresFullPath() {
        XCTAssertTrue(ApprovalPolicy.glob("/repo/Sources/**", matches: "/repo/Sources/Foo.swift"))
        XCTAssertFalse(ApprovalPolicy.glob("/other/**", matches: "/repo/Sources/Foo.swift"))
    }

    func testMatchingIsCaseInsensitive() {
        // The default macOS filesystem is case-insensitive, so a rule for
        // `.env` must also cover `.ENV` / `.Env` — same file on disk.
        XCTAssertTrue(ApprovalPolicy.glob(".env", matches: "/repo/.ENV"))
        XCTAssertTrue(ApprovalPolicy.glob("Secrets/**", matches: "/repo/secrets/key.pem"))
    }

    // MARK: - Over-broad auto_allow guard

    func testOverBroadPatternsRejected() {
        for pattern in ["", "   ", "*", "**", "/**", "**/*", "*/**", "?*"] {
            XCTAssertTrue(ApprovalPolicy.isOverBroad(pattern), "expected over-broad: \(pattern)")
        }
    }

    func testSelectivePatternsNotOverBroad() {
        for pattern in ["*.swift", "Sources/**", ".env", "/repo/**", "**/*.env", "src/*.ts"] {
            XCTAssertFalse(ApprovalPolicy.isOverBroad(pattern), "expected selective: \(pattern)")
        }
    }

    func testOverBroadAutoAllowIgnored() {
        // A bare `*` typo must not silently auto-approve every edit in ask mode.
        XCTAssertEqual(decide("/repo/.env", autoAllow: ["*"]), .ask)
        XCTAssertEqual(decide("/repo/Sources/Foo.swift", autoAllow: ["/**"]), .ask)
    }

    // MARK: - Decision precedence

    /// A decision without its reason; `testAskSaysWhy` covers those.
    private enum Verdict {
        case ask, allow
        init(_ decision: ApprovalPolicy.Decision) { self = decision == .allow ? .allow : .ask }
    }

    private func decide(
        _ path: String,
        mode: ApprovalMode = .ask,
        autoAllow: [String] = [],
        alwaysAsk: [String] = [],
        session: SessionApprovals = SessionApprovals(),
        workingRoot: String? = nil,
        worktreeAutoApprove: Bool = false,
        projectRoots: [String] = []
    ) -> Verdict {
        Verdict(ApprovalPolicy.decide(
            path: path,
            mode: mode,
            autoAllow: autoAllow,
            alwaysAsk: alwaysAsk,
            session: session,
            workingRoot: workingRoot,
            worktreeAutoApprove: worktreeAutoApprove,
            projectRoot: projectRoots.first,
            evidenceFolder: projectRoots.dropFirst().first
        ))
    }

    func testASandboxedPanesWorkspaceIsApproved() {
        func decide(_ path: String, alwaysAsk: [String] = [], sandboxRoot: String? = "/code/app") -> ApprovalPolicy.Decision {
            ApprovalPolicy.decide(path: path, mode: .ask, autoAllow: [], alwaysAsk: alwaysAsk, session: SessionApprovals(),
                                  sandboxRoot: sandboxRoot)
        }
        XCTAssertEqual(decide("/code/app/a.swift"), .allow)
        XCTAssertEqual(decide("/code/app2/a.swift"), .ask(.askMode))
        XCTAssertEqual(decide("/code/app/../other/a.swift"), .ask(.askMode))
        XCTAssertEqual(decide("/code/app/.env", alwaysAsk: ["*.env"]), .ask(.alwaysAsk))
        XCTAssertEqual(decide("/code/app/a.swift", sandboxRoot: nil), .ask(.askMode))
    }

    func testAskSaysWhy() {
        func reason(_ path: String, _ mode: ApprovalMode, project: String? = "/code/app", evidence: String? = nil,
                    alwaysAsk: [String] = []) -> String? {
            let decision = ApprovalPolicy.decide(path: path, mode: mode, autoAllow: [], alwaysAsk: alwaysAsk,
                                                 session: SessionApprovals(), projectRoot: project, evidenceFolder: evidence)
            guard case .ask(let reason) = decision else { return nil }
            XCTAssertEqual(ApprovalPolicy.AskReason(code: reason.code, projectName: reason.projectName), reason,
                           "it crosses the socket whole")
            return reason.text
        }
        let always = "Matches an always_ask rule, so it is always reviewed."
        for mode in [ApprovalMode.auto, .review] {
            XCTAssertEqual(reason("/other/a.swift", mode), "Outside this pane's project, app.")
            XCTAssertEqual(reason("/other/a.swift", mode, project: nil), "This pane has no project, so every edit is reviewed.")
            XCTAssertEqual(reason("/other/a.swift", mode, project: nil, evidence: "/evidence/q1"),
                           "This pane has no project, so every edit is reviewed.", "an evidence folder isn't a project")
            XCTAssertNil(reason("/code/app/a.swift", mode))
        }
        XCTAssertEqual(reason("/code/app/a.swift", .ask), "Approvals are set to Ask, so every edit is reviewed.")
        XCTAssertNil(reason("/other/a.swift", .bypass))
        for mode in ApprovalMode.allCases {
            XCTAssertEqual(reason("/code/app/.env", mode, alwaysAsk: [".env"]), always)
            XCTAssertEqual(reason("/other/.env", mode, alwaysAsk: [".env"]), always)
        }
        XCTAssertNil(ApprovalPolicy.AskReason(code: nil, projectName: nil))
    }

    func testDefaultAsks() {
        XCTAssertEqual(decide("/repo/Sources/Foo.swift"), .ask)
    }

    func testAutoModesAllowOnlyInsideTheProject() {
        for mode in [ApprovalMode.auto, .review] {
            XCTAssertEqual(decide("/repo/Sources/Foo.swift", mode: mode, projectRoots: ["/repo"]), .allow)
            XCTAssertEqual(decide("/Users/someone/.zshrc", mode: mode, projectRoots: ["/repo"]), .ask)
            XCTAssertEqual(decide("/repo-two/Foo.swift", mode: mode, projectRoots: ["/repo"]), .ask,
                           "a sibling whose name starts the same is outside")
            XCTAssertEqual(decide("/repo/../other/Foo.swift", mode: mode, projectRoots: ["/repo"]), .ask)
            XCTAssertEqual(decide("/repo/Sources/Foo.swift", mode: mode), .ask, "no project")
            XCTAssertEqual(decide("/evidence/a.txt", mode: mode, projectRoots: ["/repo", "/evidence"]), .allow)
        }
    }

    func testAskAndFullAccessIgnoreTheProject() {
        XCTAssertEqual(decide("/repo/Foo.swift", mode: .ask, projectRoots: ["/repo"]), .ask)
        XCTAssertEqual(decide("/Users/someone/.zshrc", mode: .bypass, projectRoots: ["/repo"]), .allow)
        XCTAssertEqual(decide("/Users/someone/.zshrc", mode: .bypass), .allow)
    }

    func testAutoAllowAndRememberedFolderCoverPathsOutsideTheProject() {
        XCTAssertEqual(decide("/notes/today.md", mode: .auto, autoAllow: ["/notes/**"], projectRoots: ["/repo"]), .allow)
        var session = SessionApprovals()
        session.record(.folder, path: "/notes/today.md")
        XCTAssertEqual(decide("/notes/later.md", mode: .auto, session: session, projectRoots: ["/repo"]), .allow)
        XCTAssertEqual(decide("/other/later.md", mode: .auto, session: session, projectRoots: ["/repo"]), .ask)
    }

    func testSymlinkOutOfTheProjectAsks() throws {
        let base = try makeFolders(["repo/sub", "out/deep"])
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: base + "/repo/link", withDestinationPath: base + "/out")
        try fm.createSymbolicLink(atPath: base + "/repo/relative", withDestinationPath: "../out")
        try fm.createSymbolicLink(atPath: base + "/repo/deep", withDestinationPath: base + "/out/deep")
        try fm.createSymbolicLink(atPath: base + "/repo/dangling.txt", withDestinationPath: base + "/out/later.txt")
        try fm.createSymbolicLink(atPath: base + "/repo/inside", withDestinationPath: "sub")
        try "x".write(toFile: base + "/out/there.txt", atomically: true, encoding: .utf8)
        func inAuto(_ path: String) -> Verdict {
            decide(base + path, mode: .auto, projectRoots: [base + "/repo"])
        }
        for path in ["/repo/link/there.txt", "/repo/link/new.txt", "/repo/link/new/new.txt", "/repo/relative/new.txt",
                     "/repo/dangling.txt", "/repo/deep/../new.txt", "/repo/../out/new.txt"] {
            XCTAssertEqual(inAuto(path), .ask, path)
        }
        for path in ["/repo/new.txt", "/repo/new/new.txt", "/repo/inside/new.txt", "/repo/sub/../new.txt"] {
            XCTAssertEqual(inAuto(path), .allow, path)
        }
        // A project opened through a link is the folder it leads to.
        XCTAssertEqual(decide(base + "/out/new.txt", mode: .auto, projectRoots: [base + "/repo/link"]), .allow)
        // A link to itself doesn't hang.
        try fm.createSymbolicLink(atPath: base + "/repo/loop", withDestinationPath: "loop")
        XCTAssertEqual(inAuto("/repo/loop/new.txt"), .allow)
    }

    // MARK: - The pane's proof folder

    func testProofFolderIsAllowedInEveryModeAndDespiteAlwaysAsk() throws {
        let pane = UUID().uuidString
        let folder = try XCTUnwrap(ProofFolder.path(paneID: pane))
        defer { try? FileManager.default.removeItem(atPath: folder) }
        func decision(_ path: String, _ mode: ApprovalMode, pane: String?) -> Verdict {
            Verdict(ApprovalPolicy.decide(path: path, mode: mode, autoAllow: [], alwaysAsk: ["*.json"],
                                          session: SessionApprovals(), projectRoot: "/repo", paneID: pane))
        }
        for exists in [false, true] {
            if exists { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
            for mode in ApprovalMode.allCases {
                XCTAssertEqual(decision(folder + "/proof.json", mode, pane: pane), .allow, "\(mode)")
                XCTAssertEqual(decision("/private" + folder + "/a/b.json", mode, pane: pane), .allow, "\(mode)")
                XCTAssertEqual(decision("/repo/proof.json", mode, pane: pane), .ask, "\(mode)")
                XCTAssertEqual(decision(folder + "/../proof.json", mode, pane: pane), .ask, "\(mode)")
                XCTAssertEqual(decision(folder + "/proof.json", mode, pane: UUID().uuidString), .ask, "another pane's")
                XCTAssertEqual(decision(folder + "/proof.json", mode, pane: nil), .ask)
            }
        }
        XCTAssertNil(ProofFolder.path(paneID: "../../elsewhere"))
    }

    func testProofFolderReplacedByALinkAllowsNothingElsewhere() throws {
        let base = try makeFolders(["repo"])
        let fm = FileManager.default
        let pane = UUID().uuidString
        let folder = try XCTUnwrap(ProofFolder.path(paneID: pane))
        defer { try? fm.removeItem(atPath: folder) }
        func decision(_ path: String) -> Verdict {
            Verdict(ApprovalPolicy.decide(path: path, mode: .ask, autoAllow: [], alwaysAsk: [],
                                          session: SessionApprovals(), paneID: pane))
        }
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: folder + "/link", withDestinationPath: base + "/repo")
        XCTAssertEqual(decision(folder + "/link/a.swift"), .ask)
        try fm.removeItem(atPath: folder)
        try fm.createSymbolicLink(atPath: folder, withDestinationPath: base + "/repo")
        XCTAssertEqual(decision(folder + "/a.swift"), .ask)
        XCTAssertEqual(decision(base + "/repo/a.swift"), .ask)
    }

    func testPaneGetsItsProofFolder() throws {
        let pane = UUID().uuidString
        let folder = try XCTUnwrap(ProofFolder.path(paneID: pane))
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let plan = PaneLaunch.build(PaneLaunch.Request(
            paneID: pane, baseEnvironment: ["CORTLAND_PROOF_DIR=/another/pane"], socketPath: "/tmp/x.sock"))
        XCTAssertEqual(plan.environment.filter { $0.hasPrefix("CORTLAND_PROOF_DIR=") }, ["CORTLAND_PROOF_DIR=\(folder)"])
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    // MARK: - The pane's project

    /// Folders under a new temporary one, whose path is returned.
    private func makeFolders(_ folders: [String]) throws -> String {
        let base = NSTemporaryDirectory() + "project-" + UUID().uuidString
        for folder in folders {
            try FileManager.default.createDirectory(atPath: base + "/" + folder, withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(atPath: base) }
        return ApprovalPolicy.canonical(base)
    }

    func testProjectRootIsTheCheckoutElseTheFolder() throws {
        let base = try makeFolders(["home/repo/.git", "home/repo/src/deep", "home/repo/trees/feat/src", "home/plain/sub"])
        let home = base + "/home"
        try "gitdir: \(home)/repo/.git/worktrees/feat\n".write(toFile: home + "/repo/trees/feat/.git",
                                                              atomically: true, encoding: .utf8)
        func root(_ folder: String) -> String? { ApprovalPolicy.projectRoot(from: folder, home: home) }
        XCTAssertEqual(root(home + "/repo/src/deep"), home + "/repo")
        XCTAssertEqual(root(home + "/repo/trees/feat/src"), home + "/repo/trees/feat", "a linked worktree is its own project")
        XCTAssertEqual(root(home + "/plain/sub"), home + "/plain/sub", "no repository: the folder itself")
        XCTAssertNil(root(home))
        XCTAssertNil(root(home + "/plain/.."))
        XCTAssertNil(root(base), "a folder that holds the home folder")
        XCTAssertNil(root("/"))
        XCTAssertNil(root(""))
        // A repository of the whole home folder doesn't make it a project.
        try FileManager.default.createDirectory(atPath: home + "/.git", withIntermediateDirectories: true)
        XCTAssertNil(root(home))
        XCTAssertNil(root(base))
        XCTAssertEqual(root(home + "/plain/sub"), home + "/plain/sub")
        XCTAssertEqual(root(home + "/plain"), home + "/plain")
        XCTAssertEqual(root(home + "/repo/src"), home + "/repo")
        XCTAssertEqual(root(home + "/repo/trees/feat/src"), home + "/repo/trees/feat")
        // The same through a link to the home folder.
        let link = base + "/home-link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: home)
        for (folder, linkedHome) in [(home, link), (link, home), (link, link)] {
            func linkedRoot(_ path: String) -> String? {
                ApprovalPolicy.projectRoot(from: folder + path, home: linkedHome)
            }
            XCTAssertNil(linkedRoot(""))
            XCTAssertEqual(linkedRoot("/plain/sub"), home + "/plain/sub")
            XCTAssertEqual(linkedRoot("/repo/src"), home + "/repo")
        }
    }

    func testAutoAllowsAPanesFolderWhenTheHomeFolderIsACheckout() throws {
        let home = try makeFolders([".git", "plain/sub", "other"])
        let project = try XCTUnwrap(ApprovalPolicy.projectRoot(from: home + "/plain/sub", home: home))
        XCTAssertEqual(decide(home + "/plain/sub/a.txt", mode: .auto, projectRoots: [project]), .allow)
        XCTAssertEqual(decide(home + "/other/a.txt", mode: .auto, projectRoots: [project]), .ask)
    }

    func testAutoAllowOverridesAskMode() {
        XCTAssertEqual(decide("/repo/Sources/Foo.swift", autoAllow: ["Sources/**"]), .allow)
    }

    func testAlwaysAskWinsOverGlobalAuto() {
        for mode in ApprovalMode.allCases {
            XCTAssertEqual(decide("/repo/.env", mode: mode, alwaysAsk: [".env"], projectRoots: ["/repo"]), .ask)
        }
    }

    func testAlwaysAskWinsOverAutoAllow() {
        XCTAssertEqual(
            decide("/repo/.env", autoAllow: ["**"], alwaysAsk: [".env"]),
            .ask
        )
    }

    func testAlwaysAskWinsOverRememberedFolder() {
        var session = SessionApprovals()
        session.record(.folder, path: "/repo/.env")  // remembers /repo
        XCTAssertEqual(decide("/repo/.env", alwaysAsk: [".env"], session: session), .ask)
    }

    // MARK: - Session "approve & remember"

    func testRememberFileAllowsOnlyThatFile() {
        var session = SessionApprovals()
        session.record(.file, path: "/repo/a.txt")
        XCTAssertEqual(decide("/repo/a.txt", session: session), .allow)
        XCTAssertEqual(decide("/repo/b.txt", session: session), .ask)
    }

    func testRememberFolderAllowsSubtree() {
        var session = SessionApprovals()
        session.record(.folder, path: "/repo/src/a.txt")  // remembers /repo/src
        XCTAssertEqual(decide("/repo/src/a.txt", session: session), .allow)
        XCTAssertEqual(decide("/repo/src/deep/b.txt", session: session), .allow)
        XCTAssertEqual(decide("/repo/other/c.txt", session: session), .ask)
    }

    func testRememberSessionAllowsEverything() {
        var session = SessionApprovals()
        session.record(.session, path: "/repo/a.txt")
        XCTAssertEqual(decide("/anywhere/else.txt", session: session), .allow)
    }

    func testRememberNoneGrantsNothing() {
        var session = SessionApprovals()
        session.record(.none, path: "/repo/a.txt")
        XCTAssertEqual(decide("/repo/a.txt", session: session), .ask)
    }

    // MARK: - Worktree-scoped auto-approve

    // Use /private/tmp because /tmp is itself a symlink on macOS; canonical()
    // resolves it, and these string-literal cases stay stable when it does.
    private let worktree = "/private/tmp/repo-worktrees/n3-foo"

    func testWorktreeAutoApproveAllowsPathsInsideRoot() {
        XCTAssertEqual(
            decide("\(worktree)/Sources/App.swift", workingRoot: worktree, worktreeAutoApprove: true),
            .allow
        )
        // The root directory itself counts as inside.
        XCTAssertEqual(
            decide(worktree, workingRoot: worktree, worktreeAutoApprove: true),
            .allow
        )
    }

    func testWorktreeAutoApproveDisabledByDefault() {
        // Same path and working root, but the opt-in is off: still prompts.
        XCTAssertEqual(
            decide("\(worktree)/Sources/App.swift", workingRoot: worktree),
            .ask
        )
    }

    func testWorktreeAutoApproveIgnoredWithoutWorkingRoot() {
        // A pane that isn't in a registered worktree (nil root) keeps prompting
        // even with the feature enabled.
        XCTAssertEqual(
            decide("\(worktree)/Sources/App.swift", worktreeAutoApprove: true),
            .ask
        )
    }

    func testWorktreeAutoApproveDoesNotCoverPathsOutsideRoot() {
        // An agent in the worktree editing via an absolute path into the MAIN
        // checkout must keep prompting — the edit is outside its working root.
        XCTAssertEqual(
            decide("/private/tmp/repo/Sources/App.swift", workingRoot: worktree, worktreeAutoApprove: true),
            .ask
        )
        // ...and a sibling worktree is likewise outside.
        XCTAssertEqual(
            decide("/private/tmp/repo-worktrees/n2-bar/x.swift", workingRoot: worktree, worktreeAutoApprove: true),
            .ask
        )
    }

    func testWorktreeAutoApprovePrefixCollisionStaysOutside() {
        // Component-based containment: /...n3-foobar must NOT be treated as
        // inside /...n3-foo just because the string is a prefix.
        XCTAssertEqual(
            decide("/private/tmp/repo-worktrees/n3-foobar/x.swift", workingRoot: worktree, worktreeAutoApprove: true),
            .ask
        )
    }

    func testAlwaysAskBeatsWorktreeAutoApprove() {
        // A secrets rule keeps prompting even for a path inside the worktree.
        XCTAssertEqual(
            decide("\(worktree)/.env", alwaysAsk: [".env"], workingRoot: worktree, worktreeAutoApprove: true),
            .ask
        )
    }

    func testWorktreeAutoApproveCanonicalizesSymlinksAndDotDot() throws {
        // Real on-disk symlink so canonical() has something to resolve: a link
        // /…/link -> /…/realroot. An edit reported through the link, and one
        // using `..` traversal, must both resolve INSIDE the real root.
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("wt-canon-\(ProcessInfo.processInfo.globallyUniqueString)")
        let realRoot = base.appendingPathComponent("realroot")
        let link = base.appendingPathComponent("link")
        try fm.createDirectory(at: realRoot.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: realRoot)
        defer { try? fm.removeItem(at: base) }

        // Working root given via the symlink; edit given via the real path.
        XCTAssertEqual(
            decide(realRoot.appendingPathComponent("Sources/App.swift").path,
                   workingRoot: link.path,
                   worktreeAutoApprove: true),
            .allow
        )
        // `..` that escapes the root resolves outside and must prompt.
        XCTAssertEqual(
            decide(realRoot.appendingPathComponent("Sources/../../escape.swift").path,
                   workingRoot: realRoot.path,
                   worktreeAutoApprove: true),
            .ask
        )
        // `..` that stays within the root resolves inside and auto-approves.
        XCTAssertEqual(
            decide(realRoot.appendingPathComponent("Sources/../App.swift").path,
                   workingRoot: realRoot.path,
                   worktreeAutoApprove: true),
            .allow
        )
    }
}
