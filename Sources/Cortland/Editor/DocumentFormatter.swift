import Foundation

/// Format Document for the GUI editor. Cortland ships no formatter of its own:
/// the buffer is piped through the one the project already uses (Prettier,
/// rustfmt, gofmt, ...), run from the file's directory so it picks up the
/// project's own config (.prettierrc, rustfmt.toml, .swift-format).
///
/// The project can choose what code that runs (its own Prettier, a config that is
/// a script, a plugin), and an agent in a sandbox can write the project. So every
/// formatter runs in a sandbox that reads what a sandboxed pane could, writes
/// only to a temporary folder of its own, and has no network.
nonisolated enum DocumentFormatter {
    struct Tool: Sendable, Equatable {
        /// Executable name, looked up on the search path (and, for Prettier
        /// only, first in node_modules/.bin above the file).
        let name: String
        /// Arguments that make the tool read stdin and write stdout. `{file}`
        /// stands for the file's path, which formatters use to pick a parser
        /// and find their config.
        let arguments: [String]
    }

    enum Outcome: Sendable, Equatable {
        case formatted(String)
        /// None of these tools is installed.
        case noFormatter([String])
        case failed(String)
    }

    /// The sandbox formatters run in.
    struct Confinement: Sendable {
        /// `[sandbox]`, for what the person's sandboxed panes can read.
        var config = SandboxConfig()
        var home = NSHomeDirectory()
        /// Test hooks: macOS allows no sandbox in a sandbox, where the tests run.
        var sandboxExec = PaneLaunch.sandboxExec
        var timeout: TimeInterval = 15
    }

    /// The sandbox couldn't start, so the tool didn't run.
    private struct SandboxFailure: Error { let why: String }

    private static let prettierExtensions: Set<String> = [
        "js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts",
        "json", "jsonc", "json5", "css", "scss", "less", "html", "htm", "vue",
        "md", "markdown", "mdx", "yaml", "yml", "graphql", "gql"
    ]

    /// The formatters to try for a file extension (lowercased), in order.
    /// Empty when the editor has nothing to offer for that file type.
    static func tools(forExtension ext: String) -> [Tool] {
        if prettierExtensions.contains(ext) {
            return [Tool(name: "prettier", arguments: ["--stdin-filepath", "{file}"])]
        }
        switch ext {
        case "swift":
            // xcrun finds the swift-format inside Xcode's toolchain, which is
            // not on PATH, and falls back to PATH for a Homebrew install.
            return [Tool(name: "xcrun", arguments: ["swift-format", "format", "--assume-filename", "{file}", "-"])]
        case "rs":
            // rustfmt on stdin does not read the edition from Cargo.toml and
            // defaults to 2015, which rejects `async fn`.
            return [Tool(name: "rustfmt", arguments: ["--edition", "2021", "--emit", "stdout"])]
        case "go":
            return [Tool(name: "gofmt", arguments: [])]
        case "py":
            return [
                Tool(name: "ruff", arguments: ["format", "--stdin-filename", "{file}", "-"]),
                Tool(name: "black", arguments: ["--quiet", "--stdin-filename", "{file}", "-"])
            ]
        default:
            return []
        }
    }

    /// Where `tool` lives for a file at `fileURL`: the directories of
    /// `searchPath`, except that Prettier first looks in the nearest
    /// node_modules/.bin above the file (the project's pinned Prettier wins
    /// over a global one). Only Prettier gets that walk: a cloned repo could
    /// otherwise ship its own `gofmt` or `xcrun` and have it run on Format.
    static func executable(for tool: Tool, fileURL: URL, searchPath: String) -> URL? {
        let fileManager = FileManager.default
        var directory = fileURL.deletingLastPathComponent().standardizedFileURL
        while tool.name == "prettier" {
            let local = directory.appendingPathComponent("node_modules/.bin/\(tool.name)")
            if fileManager.isExecutableFile(atPath: local.path) { return local }
            // deletingLastPathComponent on "/" yields "/..", never "/" again.
            if directory.path == "/" { break }
            directory = directory.deletingLastPathComponent()
        }
        // A relative entry, such as ".", would find what the project put there.
        for entry in searchPath.split(separator: ":") where entry.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: String(entry)).appendingPathComponent(tool.name)
            if fileManager.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// Runs the formatter for `fileURL` over `text`. Blocks until the tool
    /// exits, so call it off the main thread.
    static func format(_ text: String, fileURL: URL, searchPath: String = shellSearchPath,
                       confinement: Confinement = Confinement()) -> Outcome {
        let tools = tools(forExtension: fileURL.pathExtension.lowercased())
        guard let (tool, executable) = tools.lazy
            .compactMap({ tool in
                Self.executable(for: tool, fileURL: fileURL, searchPath: searchPath).map { (tool, $0) }
            })
            .first
        else {
            return .noFormatter(tools.map(\.name))
        }

        let arguments = tool.arguments.map { $0 == "{file}" ? fileURL.path : $0 }
        do {
            let result = try runConfined(executable, arguments: arguments, input: text, searchPath: searchPath,
                                         directory: fileURL.deletingLastPathComponent(), confinement)
            guard result.status == 0 else {
                let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failed(message.isEmpty ? "\(tool.name) exited with status \(result.status)." : message)
            }
            // A formatter that prints nothing for a non-empty file did not
            // format it; never trade the buffer for an empty one.
            if result.stdout.isEmpty, !text.isEmpty {
                return .failed("\(tool.name) produced no output.")
            }
            return .formatted(result.stdout)
        } catch let failure as SandboxFailure {
            return .failed("Cortland couldn't start the formatter in its sandbox: \(failure.why)")
        } catch {
            return .failed("Could not run \(tool.name): \(error.localizedDescription)")
        }
    }

    /// Whether Prettier would format `fileURL` with nothing but its built-in
    /// defaults: no .prettierrc, prettier.config.*, or package.json "prettier"
    /// key anywhere above the file. Prettier itself is asked, since it owns
    /// the list of places a config can live. False for files Prettier does
    /// not format, and when Prettier is not installed. Blocks; call it off
    /// the main thread.
    static func prettierConfigMissing(for fileURL: URL, searchPath: String = shellSearchPath,
                                      confinement: Confinement = Confinement()) -> Bool {
        guard let tool = tools(forExtension: fileURL.pathExtension.lowercased()).first,
              tool.name == "prettier",
              let executable = executable(for: tool, fileURL: fileURL, searchPath: searchPath)
        else { return false }

        // Prints the config's path and exits 0, or exits non-zero when the
        // search comes up empty.
        guard let result = try? runConfined(
            executable, arguments: ["--find-config-path", fileURL.path], input: "", searchPath: searchPath,
            directory: fileURL.deletingLastPathComponent(), confinement
        ) else { return false }
        return result.status != 0
    }

    /// The PATH an interactive shell would have. An app launched from Finder
    /// inherits a bare system PATH with no Homebrew, nvm, or cargo on it, so
    /// the user's shell is asked once. Falls back to the app's own PATH.
    static let shellSearchPath: String = {
        let inherited = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        // printenv rather than `echo $PATH`: fish holds PATH as a list.
        guard let result = try? run(
            URL(fileURLWithPath: shell),
            arguments: ["-ilc", "/usr/bin/printenv PATH"],
            input: "",
            environment: ProcessInfo.processInfo.environment,
            directory: nil,
            timeout: 5
        ), result.status == 0 else {
            return inherited
        }
        // Shell startup files can print to stdout; PATH is the last line.
        let lastLine = result.stdout
            .split(whereSeparator: \.isNewline)
            .last
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let path = lastLine, path.contains("/") else { return inherited }
        return path
    }()

    /// The smallest single replacement that turns `old` into `new`: everything
    /// between their common prefix and common suffix. Applying this instead of
    /// swapping the whole buffer keeps the caret and scroll position where they
    /// were and gives undo one small step.
    static func minimalEdit(from old: String, to new: String) -> (range: NSRange, replacement: String) {
        let oldUnits = Array(old.utf16)
        let newUnits = Array(new.utf16)
        let limit = min(oldUnits.count, newUnits.count)

        var prefix = 0
        while prefix < limit, oldUnits[prefix] == newUnits[prefix] { prefix += 1 }
        // Never cut between the halves of a surrogate pair.
        if prefix > 0, UTF16.isLeadSurrogate(oldUnits[prefix - 1]) { prefix -= 1 }

        var suffix = 0
        while suffix < limit - prefix,
              oldUnits[oldUnits.count - 1 - suffix] == newUnits[newUnits.count - 1 - suffix] {
            suffix += 1
        }
        if suffix > 0, UTF16.isTrailSurrogate(oldUnits[oldUnits.count - suffix]) { suffix -= 1 }

        let range = NSRange(location: prefix, length: oldUnits.count - prefix - suffix)
        let replacement = (new as NSString).substring(
            with: NSRange(location: prefix, length: newUnits.count - prefix - suffix)
        )
        return (range, replacement)
    }

    // MARK: - Process

    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    /// Runs a tool in the formatters' sandbox, and stops all it started once it
    /// ends or its time is up. Throws `SandboxFailure` when the tool didn't run
    /// because the sandbox didn't start.
    private static func runConfined(
        _ executable: URL, arguments: [String], input: String, searchPath: String, directory: URL, _ confinement: Confinement
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        guard FileManager.default.isExecutableFile(atPath: confinement.sandboxExec) else {
            throw SandboxFailure(why: "this Mac has no sandbox-exec")
        }
        // Only the folder around it has its links followed: another program could
        // put a link in its place, and the sandbox mustn't open what that leads to.
        let folder = Sandbox.realPath(NSTemporaryDirectory()) + "/cortland-format-" + UUID().uuidString
        guard mkdir(folder, 0o700) == 0 else {
            throw SandboxFailure(why: "its temporary folder: \(String(cString: strerror(errno)))")
        }
        defer { try? FileManager.default.removeItem(atPath: folder) }

        // The child gets the same search path the lookup used: Prettier's
        // launcher is an `env node` script and needs to find node.
        var (sandbox, environment) = PaneLaunch.readOnlySandbox(
            config: confinement.config, directory: directory.path, home: confinement.home, writing: folder,
            environment: ProcessInfo.processInfo.environment)
        environment["PATH"] = searchPath
        let result = try run(
            URL(fileURLWithPath: confinement.sandboxExec),
            arguments: ["-p", sandbox.profile, executable.path] + arguments,
            input: input,
            environment: environment,
            directory: directory,
            timeout: confinement.timeout,
            stopAll: { group in
                killpg(group, SIGKILL)
                Sandbox.stopAll(writing: folder)
            }
        )
        // sandbox-exec becomes the tool, or says why not and exits with one of these.
        let own = "sandbox-exec: "
        guard [EX_USAGE, EX_DATAERR, EX_OSERR].contains(result.status), result.stderr.hasPrefix(own) else { return result }
        let why = result.stderr.dropFirst(own.count).prefix { !$0.isNewline }
        guard why.hasPrefix("execvp() of ") else { throw SandboxFailure(why: String(why)) }
        // The sandbox started and the tool didn't: as Process says it.
        let code = (1..<sys_nerr).first { why.hasSuffix(": " + String(cString: strerror($0))) } ?? ENOENT
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    /// - Parameter stopAll: stops what the program, whose process group it's given,
    ///   left running. Nil leaves that alone: a shell's startup files may start
    ///   programs that are meant to stay.
    private static func run(
        _ executable: URL,
        arguments: [String],
        input: String,
        environment: [String: String],
        directory: URL?,
        timeout: TimeInterval,
        stopAll: ((pid_t) -> Void)? = nil
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch where stopAll != nil && directory.map({ FileManager.default.fileExists(atPath: $0.path) }) != false {
            // The program is sandbox-exec, and its folder is there.
            throw SandboxFailure(why: error.localizedDescription)
        }

        // Feed stdin and drain both outputs concurrently: a formatter streams
        // output while it is still reading, and any one of the three pipes
        // filling up would otherwise stall the other two.
        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)
        let inputData = Data(input.utf8)
        queue.async(group: group) {
            // A tool that exits without reading closes the pipe; that failure
            // shows up as its exit status, so the write error is not reported.
            try? stdin.fileHandleForWriting.write(contentsOf: inputData)
            try? stdin.fileHandleForWriting.close()
        }
        queue.async(group: group) { outBox.data = stdout.fileHandleForReading.readDataToEndOfFile() }
        queue.async(group: group) { errBox.data = stderr.fileHandleForReading.readDataToEndOfFile() }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                exited.wait()
            }
        }
        if let stopAll {
            // Process starts a program in a group of its own.
            stopAll(process.processIdentifier)
            // Nothing should hold the pipes now. Never wait forever if something does.
            guard group.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileReadUnknown) }
        } else {
            group.wait()
        }

        return (
            process.terminationStatus,
            String(data: outBox.data, encoding: .utf8) ?? "",
            String(data: errBox.data, encoding: .utf8) ?? ""
        )
    }
}
