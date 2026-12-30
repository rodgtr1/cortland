import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation

// cortland-api: Cortland's control socket over HTTP, on this Mac's Tailscale
// address only (ApiServer.swift).

func fail(_ message: String, status: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(status)
}

let environment = ProcessInfo.processInfo.environment
let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
var options = ServerOptions(home: home, environment: environment)

// Pairing: print this device's token, or replace it, which unpairs every
// client that has the old one.
let arguments = Array(CommandLine.arguments.dropFirst())
if !arguments.isEmpty {
    guard arguments == ["--print-token"] || arguments == ["--rotate-token"] else {
        fail("""
            usage: cortland-api [--print-token | --rotate-token]
              --print-token   print the token clients send as
                              "Authorization: Bearer <token>" (made the first time)
              --rotate-token  replace it; clients with the old one are refused
            """, status: arguments == ["--help"] ? 0 : 2)
    }
    let path = options.tokenPath
    guard let token = arguments == ["--rotate-token"] ? ApiToken.rotate(path) : ApiToken.ensure(path) else {
        fail("cortland-api: can't read or create \(path)", status: 1)
    }
    print(token)
    exit(0)
}

// launchd allows 256 open files; every connection may take two.
var files = rlimit()
if getrlimit(RLIMIT_NOFILE, &files) == 0, files.rlim_cur < 1024 {
    files.rlim_cur = min(1024, files.rlim_max)
    setrlimit(RLIMIT_NOFILE, &files)
}

// Only launchd's own reports: one run by hand beside it would replace its report.
if environment["XPC_SERVICE_NAME"] == RemoteReport.agent {
    // Read now: an update can put another build's Info.plist in the app.
    let build = DaemonBuild.id(environment: [:]), path = RemoteReport.path(home: home)
    options.report = { RemoteReport(pid: getpid(), build: build, state: $0).write(path) }
}
let server = ApiServer(options)
guard server.start() else {
    options.report(.failed(why: "can't read or create \(options.tokenPath)"))
    fail("cortland-api: failed to read or create the API token \(options.tokenPath)", status: 1)
}
let signals = [SIGTERM, SIGINT, SIGHUP].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler {
        MainActor.assumeIsolated { server.stop() }
        exit(0)
    }
    source.resume()
    return source
}
// Not dispatchMain(): it leaves the main thread, which the main actor needs.
CFRunLoopRun()
