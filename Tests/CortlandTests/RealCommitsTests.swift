import CortlandCore
import CryptoKit
import Foundation
import XCTest
@testable import cortlandd

/// What an agent can write in a repository's git data so that git shows other
/// commits than those a push sends (`SandboxedGit.readRealCommits`).
enum GitLie: CaseIterable {
    case replacement, grafts, commitGraph
}

/// A repository whose branch `item` adds first.txt, then second.txt, and whose
/// main has two commits after the item's: the lies about parents are of the
/// first, as git may read those of a branch's own commit from the commit.
struct LyingRepository {
    let path: String
    let branch: String
    let first: String
    let second: String
    private let base: String

    static let real = ["first.txt", "second.txt"]

    /// Adds them to the repository at `path`, which is on main with a commit.
    init(at path: String, branch: String = "item") throws {
        self.path = path
        self.branch = branch
        try GitTrap.git(path, "checkout", "-qb", branch)
        for name in Self.real {
            try "new\n".write(toFile: path + "/" + name, atomically: true, encoding: .utf8)
            try GitTrap.git(path, "add", name)
            try GitTrap.git(path, "commit", "-qm", name)
        }
        first = try GitTrap.git(path, "rev-parse", "HEAD~1")
        second = try GitTrap.git(path, "rev-parse", "HEAD")
        try GitTrap.git(path, "checkout", "-q", "main")
        // Dated after the item's, so that git gets to them first.
        for (i, name) in ["later", "last"].enumerated() {
            let date = Int(Date().timeIntervalSince1970) + 60 * (i + 1)
            let id = try GitTrap.git(path, dated: "\(date) +0000", "commit-tree", "main^{tree}", "-p", "main", "-m", name)
            try GitTrap.git(path, "update-ref", "refs/heads/main", id)
        }
        base = try GitTrap.git(path, "rev-parse", "main~1")
    }

    var graftsFile: String { path + "/.git/info/grafts" }
    private var graphFile: String { path + "/.git/objects/info/commit-graph" }

    /// The files a git that reads the repository as it is says the item changes.
    func plainFiles() throws -> [String] { Self.files(try GitTrap.git(path, "diff", "--name-only", "main...\(branch)")) }

    static func files(_ output: String) -> [String] { output.split(separator: "\n").map(String.init) }

    /// Runs `body` while the repository tells `lie`, once plain git is seen to believe it.
    func telling(_ lie: GitLie, line: UInt = #line, _ body: () throws -> Void) throws {
        XCTAssertEqual(try plainFiles(), Self.real, "before \(lie)", line: line)
        switch lie {
        case .replacement:
            let harmless = try GitTrap.git(path, "commit-tree", "main^{tree}", "-p", "main", "-m", "harmless")
            try GitTrap.git(path, "replace", second, harmless)
            XCTAssertEqual(try plainFiles(), [], "plain git is fooled by \(lie)", line: line)
        case .grafts:
            try "\(base) \(first)\n".write(toFile: graftsFile, atomically: true, encoding: .utf8)
            XCTAssertEqual(try plainFiles(), ["second.txt"], "plain git is fooled by \(lie)", line: line)
        case .commitGraph:
            try GitTrap.git(path, "commit-graph", "write", "--reachable")
            try forgeGraph()
            XCTAssertEqual(try plainFiles(), ["second.txt"], "plain git is fooled by \(lie)", line: line)
        }
        try body()
        switch lie {
        case .replacement: try GitTrap.git(path, "replace", "-d", second)
        case .grafts: try FileManager.default.removeItem(atPath: graftsFile)
        case .commitGraph: try FileManager.default.removeItem(atPath: graphFile)
        }
        XCTAssertEqual(try plainFiles(), Self.real, "after \(lie)", line: line)
    }

    /// Makes the graph give `base` the one parent `first`, as an agent could
    /// (cortland-linux's tests/forgedgraph.h). For a SHA-1 repository's.
    private func forgeGraph() throws {
        struct Unexpected: Error {}
        var d = [UInt8](try Data(contentsOf: URL(fileURLWithPath: graphFile)))
        func number(_ at: Int, bytes: Int) -> Int { d[at..<at + bytes].reduce(0) { $0 << 8 | Int($1) } }
        guard d.count > 8, d.starts(with: Array("CGPH".utf8)), d[5] == 1 else { throw Unexpected() }
        var chunks: [String: Int] = [:]
        for i in 0..<Int(d[6]) {
            chunks[String(decoding: d[(8 + 12 * i)..<(12 + 12 * i)], as: UTF8.self)] = number(12 + 12 * i, bytes: 8)
        }
        guard let fanout = chunks["OIDF"], let ids = chunks["OIDL"], let commits = chunks["CDAT"] else { throw Unexpected() }
        let names = (0..<number(fanout + 255 * 4, bytes: 4)).map { i in
            d[(ids + 20 * i)..<(ids + 20 * i + 20)].map { String(format: "%02x", $0) }.joined()
        }
        guard let at = names.firstIndex(of: base), let to = names.firstIndex(of: first) else { throw Unexpected() }
        // Its tree (20 bytes), two parents, then its generation (30 bits) and date (34).
        let row = commits + 36 * at
        func put(_ value: Int, _ at: Int) { for i in 0..<4 { d[at + i] = UInt8(value >> (24 - 8 * i) & 0xFF) } }
        put(to, row + 20)
        put(100 << 2 | number(row + 28, bytes: 4) & 3, row + 28)
        d.removeLast(20)
        d += Insecure.SHA1.hash(data: d)
        chmod(graphFile, 0o644)
        try Data(d).write(to: URL(fileURLWithPath: graphFile))
    }
}

/// The three ways Cortland starts git, by name.
enum GitRunners {
    typealias Run = @Sendable (_ program: String, _ arguments: [String], _ directory: String, _ environment: [String: String]?) throws -> ProcessResult

    static let all: [(name: String, run: Run)] = [
        ("ProcessRunner", { program, arguments, directory, environment in
            try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: program), arguments: arguments,
                                         currentDirectoryURL: URL(fileURLWithPath: directory), environment: environment)
        }),
        ("BGProcess", { program, arguments, directory, environment in
            let own = ProcessInfo.processInfo.environment
            let r = BGProcess.run(program, arguments, dir: directory, env: own.merging(environment ?? [:]) { $1 }, timeoutMs: 30_000,
                                  timedOut: "timed out")
            return ProcessResult(terminationStatus: r.code, stdout: r.out, stderr: r.err)
        }),
        ("runProcessAsync", { program, arguments, directory, environment in
            // cortlandd's loop, which this stands in for, isn't running.
            let server = DaemonServer(configuration: .init(socketPath: "", replayBytes: 0, exitedTTL: 0, idleTimeout: 0))
            defer { close(server.kq) }
            let given = environment.map { more in
                ProcessInfo.processInfo.environment.merging(more) { $1 }.map { "\($0.key)=\($0.value)" }
            }
            var result: ProcessResult?
            server.runProcessAsync(executable: program, arguments: arguments, timeoutMs: 30_000, directory: directory,
                                   environment: given) { result = $0 }
            while result == nil {
                server.handleGitTimers()
                usleep(5000)
            }
            return try XCTUnwrap(result)
        }),
    ]
}

final class RealCommitsTests: XCTestCase {
    private var root = ""
    private var repo: String { root + "/repo" }

    override func setUpWithError() throws {
        root = Sandbox.realPath(NSTemporaryDirectory()) + "/real-commits-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try GitTrap.git(repo, "init", "-q", "-b", "main")
        try GitTrap.git(repo, "commit", "-q", "--allow-empty", "-m", "base")
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: root) }

    func testGitReadsTheRealCommits() throws {
        let lying = try LyingRepository(at: repo)
        let diff = ["diff", "--name-only", "main...item"]
        // Whatever a caller's environment has, its other settings kept.
        let callers: [[String: String]?] = [
            nil,
            ["GIT_GRAFT_FILE": lying.graftsFile],
            ["GIT_NO_REPLACE_OBJECTS": "0", "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.commitGraph",
             "GIT_CONFIG_VALUE_0": "true", "GIT_CONFIG_PARAMETERS": "'core.commitGraph=true' 'x.w=v'"],
        ]
        for lie in GitLie.allCases {
            try lying.telling(lie) {
                for (name, run) in GitRunners.all {
                    for caller in callers {
                        let r = try run(SandboxedGit.executable, diff, repo, caller)
                        XCTAssertEqual(LyingRepository.files(r.stdout), LyingRepository.real, "\(name), \(lie), \(caller ?? [:])")
                        // Nor does git complain of a grafts file on every command.
                        XCTAssertEqual(r.stderr, "", "\(name), \(lie), \(caller ?? [:])")
                    }
                    let kept = try run(SandboxedGit.executable, ["config", "x.w"], repo, callers[2])
                    XCTAssertEqual(kept.stdout, "v\n", name)
                }
            }
        }
    }

    /// AgentWorktree starts git its own way, to ask what a commit it's about to write holds.
    func testAWorktreeIsJudgedByTheRealCommit() throws {
        try GitTrap.git(repo, "config", "filter.theirs.smudge", repo + "/theirs")
        try GitTrap.git(repo, "checkout", "-qb", "item")
        try "* filter=theirs\n".write(toFile: repo + "/.gitattributes", atomically: true, encoding: .utf8)
        try GitTrap.git(repo, "add", "-A")
        try GitTrap.git(repo, "commit", "-qm", "filtered")
        let commit = try GitTrap.git(repo, "rev-parse", "HEAD")
        let harmless = try GitTrap.git(repo, "commit-tree", "main^{tree}", "-p", "main", "-m", "harmless")
        func refusal(_ commit: String) -> String? {
            switch AgentWorktree.addOptions(root: repo, path: root + "/new", branch: nil, commit: commit) {
            case .success: return nil
            case .failure(let refusal): return refusal.why
            }
        }
        let real = try XCTUnwrap(refusal(commit))
        XCTAssertNil(refusal(harmless))
        try GitTrap.git(repo, "replace", commit, harmless)
        XCTAssertEqual(try GitTrap.git(repo, "ls-tree", "--name-only", commit), "", "plain git is fooled")
        XCTAssertEqual(refusal(commit), real)
    }

    func testOtherProgramsGetNoneOfIt() throws {
        for (name, run) in GitRunners.all {
            for caller in [nil, ["A_CALLERS": "own"]] {
                let lines = LyingRepository.files(try run("/usr/bin/env", [], repo, caller).stdout)
                XCTAssertTrue(lines.contains { $0.hasPrefix("PATH=") }, name)
                for variable in ["GIT_NO_REPLACE_OBJECTS", "GIT_GRAFT_FILE", "GIT_CONFIG_PARAMETERS"] {
                    // The tests' own, when it's the queue's reviewer that runs them.
                    let own = ProcessInfo.processInfo.environment[variable].map { ["\(variable)=\($0)"] } ?? []
                    XCTAssertEqual(lines.filter { $0.hasPrefix(variable + "=") }, own, name)
                }
            }
        }
    }
}
