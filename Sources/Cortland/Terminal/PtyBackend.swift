import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation
import SwiftTerm

/// What a pane runs.
struct PtyProgram {
    let executable: String
    let args: [String]
    let environment: [String]
    /// argv[0]: "-zsh" makes a login shell.
    let execName: String
    let currentDirectory: String
    /// The command the pane was asked to run, which `args` wraps; nil for a shell.
    var command: [String]? = nil
    /// The id to ask cortlandd for.
    var sessionID: String? = nil
    /// The pane's name, when it has one.
    var name: String? = nil
    /// How it's sandboxed; nil when it isn't. Only cortlandd runs one that is.
    var sandbox: PaneLaunch.SandboxState? = nil
    /// `PaneLaunch.Plan.sandboxMeta`.
    var sandboxMeta: [String: JSONValue] = [:]
}

/// Whether a new pane is sandboxed.
struct PaneSandboxChoice {
    /// Nil: `[sandbox] enabled`.
    var sandboxed: Bool? = nil
    /// Nil: `[sandbox] allow_network`.
    var allowNetwork: Bool? = nil
    /// The sandbox it never exceeds (`PaneLaunch.SandboxRequest.within`).
    var within: PaneLaunch.SandboxState? = nil
    /// How the program the pane reopens is sandboxed.
    var running: PaneLaunch.SandboxState? = nil
    /// What it can read beside `[sandbox]` extra_ro. Only cortlandd asks for any.
    var extraReadOnly: [String] = []
}

extension PaneSandboxChoice {
    /// For a pane that reopens a program: a new one in its place is sandboxed
    /// if that one was.
    init(running: PaneLaunch.SandboxState?) {
        self.init(sandboxed: running == nil ? nil : true, allowNetwork: running?.allowNetwork, within: running, running: running)
    }
}

/// What runs a pane's program: SwiftTerm, in this process (`LocalPty`), or
/// cortlandd (`DaemonPty`).
protocol PtyBackend: AnyObject {
    /// The program is running, or about to be.
    var isRunning: Bool { get }
    /// The program's pid: 0 until it has started, and kept after it ends.
    var pid: pid_t { get }
    /// The process group in the terminal's foreground; 0 or less when there is none.
    var foregroundGroup: pid_t { get }
    func start(_ program: PtyProgram, size: winsize)
    func send(_ data: ArraySlice<UInt8>)
    func resize(_ size: @autoclosure () -> winsize)
    /// Ends the program and what runs in it.
    func terminate()
}

/// SwiftTerm's own PTY. Output, exit and size go straight between the view and
/// its `LocalProcess`.
final class LocalPty: PtyBackend {
    /// The view owns this.
    private unowned let view: LocalProcessTerminalView

    init(view: LocalProcessTerminalView) {
        self.view = view
    }

    var isRunning: Bool { view.process.running }

    var pid: pid_t { view.process.shellPid }

    var foregroundGroup: pid_t {
        guard view.process.running, view.process.childfd >= 0 else { return 0 }
        return tcgetpgrp(view.process.childfd)
    }

    func start(_ program: PtyProgram, size: winsize) {
        view.startProcess(
            executable: program.executable,
            args: program.args,
            environment: program.environment,
            execName: program.execName,
            currentDirectory: program.currentDirectory
        )
    }

    func send(_ data: ArraySlice<UInt8>) {
        view.process.send(data: data)
    }

    /// The view sizes the PTY itself.
    func resize(_ size: @autoclosure () -> winsize) {}

    /// SwiftTerm's own `terminate` isn't enough: it sends only SIGTERM, which an
    /// interactive shell ignores, its pending read keeps the PTY open, so nothing
    /// is hung up, and it stops watching for the exit, so nothing reaps the shell.
    func terminate() {
        guard let process = view.process else { return }
        guard process.running, process.shellPid > 0 else {
            process.terminate()
            return
        }
        let shell = process.shellPid
        let foreground = tcgetpgrp(process.childfd)
        process.terminate()

        let reaper = DispatchSource.makeProcessSource(identifier: shell, eventMask: .exit, queue: .global(qos: .utility))
        reaper.setEventHandler { @Sendable in  // not on the main actor
            var status: Int32 = 0
            waitpid(shell, &status, 0)
            reaper.cancel()
        }
        reaper.resume()

        // What a closed terminal does. A shell passes it on to its background
        // jobs, and a stopped program needs SIGCONT to act on it.
        for group in Set([shell, foreground]) where group > 0 {
            kill(-group, SIGHUP)
            kill(-group, SIGCONT)
        }
    }
}
