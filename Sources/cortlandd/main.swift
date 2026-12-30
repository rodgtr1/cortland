import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import Darwin
import Foundation

// cortlandd: the per-user persistent PTY daemon (Milestone 1 of cortland-linux's
// docs/cortlandd.md).

func fail(_ message: String, status: Int32) -> Never {
    FileHandle.standardError.write(Data("cortlandd: \(message)\n".utf8))
    exit(status)
}

// Helpers cortlandd starts for proof (CortlandProof/ProofSite.swift): its
// loop runs nothing that blocks, so these run as processes of their own.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--proof-run" {
    exit(ProofSite.helperMain(specPath: CommandLine.arguments[2], tidy: { Verify.tidyOutput($0, maxLines: 0) }))
}
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--proof-wait" {
    exit(ProofSite.waitMain(url: CommandLine.arguments[2], seconds: Int(CommandLine.arguments[3]) ?? 0))
}

let environment = ProcessInfo.processInfo.environment
var options: [String: String] = [:]
var takeover = false
var arguments = CommandLine.arguments.dropFirst()
while let flag = arguments.popFirst() {
    // A new build adopting the running daemon's sessions (DaemonTakeover.swift).
    if flag == "--takeover" {
        takeover = true
        continue
    }
    guard ["--socket", "--control-socket", "--config", "--replay-bytes", "--exited-ttl", "--idle-timeout"].contains(flag),
          let value = arguments.popFirst() else {
        fail("usage: cortlandd [--takeover] [--socket PATH] [--control-socket PATH] [--config PATH] [--replay-bytes BYTES] [--exited-ttl MS] [--idle-timeout MS]", status: 2)
    }
    options[flag] = value
}

/// The flag, else the environment variable, else the default; a bad value counts as absent.
@MainActor func number(_ flag: String, _ variable: String, default fallback: Int) -> Int {
    guard let text = options[flag] ?? environment[variable], let value = Int(text), value >= 0 else { return fallback }
    return value
}

let path = options["--socket"] ?? DaemonSocket.defaultPath(environment: environment)
let controlPath = options["--control-socket"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).path }
let configPath = options["--config"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).path }
let server = DaemonServer(configuration: .init(
    socketPath: URL(fileURLWithPath: path).path,
    controlSocketPath: controlPath,
    configPath: configPath,
    replayBytes: number("--replay-bytes", "CORTLAND_DAEMON_REPLAY_BYTES", default: 4 * 1024 * 1024),
    exitedTTL: number("--exited-ttl", "CORTLAND_DAEMON_EXITED_TTL_MS", default: 24 * 60 * 60 * 1000),
    idleTimeout: number("--idle-timeout", "CORTLAND_DAEMON_IDLE_MS", default: 30_000)
))
do {
    if takeover {
        if try server.takeoverAndListen() == .alreadyCurrent { exit(0) }
    } else {
        try server.listen()
    }
} catch {
    DaemonLog.write("\(error)")
    fail("\(error)", status: 1)
}
server.queueRecoverNewLeads()
// The queues whose runner was on, or with work under way.
server.queueLoadRoots()
server.run()
