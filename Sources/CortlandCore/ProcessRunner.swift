import Darwin
import Foundation

/// A lock-guarded `Data` holder so a background pipe-drain closure can publish
/// its result without mutating a captured `var` (rejected by strict concurrency).
private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newValue: Data) {
        lock.lock(); defer { lock.unlock() }
        data = newValue
    }

    var value: Data {
        lock.lock(); defer { lock.unlock() }
        return data
    }
}

public struct ProcessResult: Sendable {
    public let terminationStatus: Int32
    public let stdout: String
    public let stderr: String
    /// It ran past its time and was killed (cortlandd's async jobs say so).
    public var timedOut = false

    public init(terminationStatus: Int32, stdout: String, stderr: String) {
        self.terminationStatus = terminationStatus
        self.stdout = stdout
        self.stderr = stderr
    }

    public var succeeded: Bool {
        terminationStatus == 0
    }
}

/// Ends what's running from another thread: one thing at a time.
public final class ProcessStop: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var action: (@Sendable () -> Void)?

    public init() {}

    public var isStopped: Bool { lock.withLock { stopped } }

    /// How to end what's running now; nil once it has ended. Called at once
    /// when it's already stopped.
    func onStop(_ action: (@Sendable () -> Void)?) {
        let stopped = lock.withLock {
            self.action = action
            return self.stopped
        }
        if stopped { action?() }
    }

    public func stop() {
        let action = lock.withLock {
            stopped = true
            return self.action
        }
        action?()
    }
}

public enum ProcessRunnerError: Error {
    case executableNotFound(String)
}

public protocol ProcessRunning: Sendable {
    func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        environment: [String: String]?
    ) throws -> ProcessResult

    /// The same, with the caller choosing how long the child may run.
    func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        environment: [String: String]?,
        timeout: TimeInterval
    ) throws -> ProcessResult

    /// The same, with a file as the child's stdin, and a way to end it early.
    func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        environment: [String: String]?,
        timeout: TimeInterval,
        input: FileHandle?,
        stop: ProcessStop?
    ) throws -> ProcessResult
}

public extension ProcessRunning {
    /// Fakes that read no stdin and end at once ignore both.
    func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        environment: [String: String]?,
        timeout: TimeInterval,
        input: FileHandle?,
        stop: ProcessStop?
    ) throws -> ProcessResult {
        try run(
            executableURL: executableURL,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: environment,
            timeout: timeout
        )
    }

    /// Fakes that don't model time ignore the timeout.
    func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        environment: [String: String]?,
        timeout: TimeInterval
    ) throws -> ProcessResult {
        try run(
            executableURL: executableURL,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: environment
        )
    }

    func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil
    ) throws -> ProcessResult {
        try run(
            executableURL: executableURL,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: environment
        )
    }
}

public final class ProcessRunner: ProcessRunning {
    public static let shared = ProcessRunner()

    public static let defaultTimeout: TimeInterval = 120

    public init() {}

    public func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil
    ) throws -> ProcessResult {
        try run(
            executableURL: executableURL,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: environment,
            timeout: Self.defaultTimeout
        )
    }

    public func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        environment: [String: String]?,
        timeout: TimeInterval
    ) throws -> ProcessResult {
        try run(
            executableURL: executableURL,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: environment,
            timeout: timeout,
            input: nil,
            stop: nil
        )
    }

    public func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        environment: [String: String]?,
        timeout: TimeInterval,
        input: FileHandle?,
        stop: ProcessStop?
    ) throws -> ProcessResult {
        if stop?.isStopped == true { throw CancellationError() }
        let task = Process()
        var program = (executable: executableURL.path, arguments: arguments)
        if program.executable == SandboxedGit.executable {
            program = SandboxedGit.command(arguments, directory: currentDirectoryURL?.path)
        }
        task.executableURL = URL(fileURLWithPath: program.executable)
        task.arguments = program.arguments
        task.currentDirectoryURL = currentDirectoryURL

        var env = ProcessInfo.processInfo.environment
        if let environment { env.merge(environment) { _, new in new } }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_ASKPASS"] = "/usr/bin/true"
        if executableURL.path == SandboxedGit.executable { SandboxedGit.readRealCommits(&env) }
        task.environment = env

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        task.standardOutput = outputPipe
        task.standardError = errorPipe
        if let input { task.standardInput = input }

        let outputBox = DataBox()
        let errorBox = DataBox()
        let readGroup = DispatchGroup()

        let exited = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in exited.signal() }

        try task.run()
        stop?.onStop { task.terminate() }
        defer { stop?.onStop(nil) }

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            outputBox.set(outputPipe.fileHandleForReading.readDataToEndOfFile())
            readGroup.leave()
        }

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            errorBox.set(errorPipe.fileHandleForReading.readDataToEndOfFile())
            readGroup.leave()
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            task.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(task.processIdentifier, SIGKILL)
                exited.wait()
            }
        }
        readGroup.wait()

        return ProcessResult(
            terminationStatus: task.terminationStatus,
            stdout: String(decoding: outputBox.value, as: UTF8.self),
            stderr: String(decoding: errorBox.value, as: UTF8.self)
        )
    }

    public static func executableURL(named executableName: String, commonPaths: [String] = []) -> URL? {
        let fileManager = FileManager.default

        for path in commonPaths where fileManager.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }

        let pathValue = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for directory in pathValue.split(separator: ":") {
            let path = String(directory) + "/" + executableName
            if fileManager.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }

        return nil
    }
}
