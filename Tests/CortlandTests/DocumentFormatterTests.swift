import XCTest
@testable import Cortland
@testable import CortlandCore

/// Format Document: the buffer goes through an external formatter found in the
/// project or on the search path, and comes back as one small undoable edit.
/// The formatters here are stand-in shell scripts, so the tests exercise the
/// lookup and the stdin/stdout plumbing without needing Prettier installed.
/// What the formatters' sandbox allows is in SandboxLiveTests.
@MainActor
final class DocumentFormatterTests: XCTestCase {
    private let fm = FileManager.default
    private var tempDir: URL!
    private var confinement = DocumentFormatter.Confinement()

    override func setUpWithError() throws {
        tempDir = fm.temporaryDirectory.appendingPathComponent("sk-format-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        confinement.home = tempDir.path + "/home"
        // macOS allows no sandbox in a sandbox, and these mostly run in one.
        confinement.sandboxExec = SandboxCaller.selfSandboxed ? try installPassThrough() : PaneLaunch.sandboxExec
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: tempDir)
    }

    /// Writes an executable script named `name` into `directory`.
    private func installTool(_ name: String, in directory: URL, script: String) throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try "#!/bin/sh\n\(script)\n".write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// In place of sandbox-exec: notes its arguments and environment, and runs
    /// the command without a sandbox.
    private func installPassThrough() throws -> String {
        let box = tempDir.appendingPathComponent("box")
        try installTool("sandbox-exec", in: box, script: """
        printf '%s\\n' "$@" >> '\(box.path)/arguments'; /usr/bin/env >> '\(box.path)/environment'
        shift 2; exec "$@"
        """)
        return box.appendingPathComponent("sandbox-exec").path
    }

    private func format(_ text: String, fileURL: URL, searchPath: String) -> DocumentFormatter.Outcome {
        DocumentFormatter.format(text, fileURL: fileURL, searchPath: searchPath, confinement: confinement)
    }

    private func prettierConfigMissing(for fileURL: URL, searchPath: String) -> Bool {
        DocumentFormatter.prettierConfigMissing(for: fileURL, searchPath: searchPath, confinement: confinement)
    }

    private func searchPath(_ directory: URL) -> String {
        "\(directory.path):/usr/bin:/bin"
    }

    // MARK: - Tool table

    func testKnownExtensionsMapToTheirFormatter() {
        XCTAssertEqual(DocumentFormatter.tools(forExtension: "ts").map(\.name), ["prettier"])
        XCTAssertEqual(DocumentFormatter.tools(forExtension: "rs").map(\.name), ["rustfmt"])
        XCTAssertEqual(DocumentFormatter.tools(forExtension: "py").map(\.name), ["ruff", "black"])
        XCTAssertTrue(DocumentFormatter.tools(forExtension: "txt").isEmpty)
    }

    // MARK: - Running

    func testFormatPipesTheBufferThroughTheToolOnTheSearchPath() throws {
        let bin = tempDir.appendingPathComponent("bin")
        try installTool("gofmt", in: bin, script: "tr a-z A-Z")
        let file = tempDir.appendingPathComponent("main.go")

        let outcome = format("package main\n", fileURL: file, searchPath: searchPath(bin))

        XCTAssertEqual(outcome, .formatted("PACKAGE MAIN\n"))
    }

    func testProjectLocalNodeModulesWinsOverTheSearchPath() throws {
        let bin = tempDir.appendingPathComponent("bin")
        try installTool("prettier", in: bin, script: "cat >/dev/null; echo global")
        try installTool(
            "prettier",
            in: tempDir.appendingPathComponent("project/node_modules/.bin"),
            script: "cat >/dev/null; echo local"
        )
        let source = tempDir.appendingPathComponent("project/src/deep")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)

        let outcome = format(
            "x\n", fileURL: source.appendingPathComponent("a.ts"), searchPath: searchPath(bin))

        XCTAssertEqual(outcome, .formatted("local\n"))
    }

    func testOnlyPrettierIsTakenFromTheProjectsNodeModules() throws {
        let localBin = tempDir.appendingPathComponent("project/node_modules/.bin")
        try installTool("gofmt", in: localBin, script: "echo planted")
        try installTool("prettier", in: localBin, script: "cat")
        let project = tempDir.appendingPathComponent("project")
        let emptyPath = tempDir.appendingPathComponent("empty").path

        let gofmt = DocumentFormatter.Tool(name: "gofmt", arguments: [])
        XCTAssertNil(DocumentFormatter.executable(
            for: gofmt, fileURL: project.appendingPathComponent("main.go"), searchPath: emptyPath))

        let prettier = DocumentFormatter.Tool(name: "prettier", arguments: [])
        XCTAssertEqual(
            DocumentFormatter.executable(
                for: prettier, fileURL: project.appendingPathComponent("a.ts"), searchPath: emptyPath)?.path,
            localBin.appendingPathComponent("prettier").path
        )
    }

    func testTheFilePathReachesTheToolAndItRunsInTheFilesDirectory() throws {
        let bin = tempDir.appendingPathComponent("bin")
        // `ls` of a relative name only succeeds from the file's directory.
        try installTool("prettier", in: bin, script: "cat >/dev/null; echo \"$1 $2\"; ls a.css")
        let file = tempDir.appendingPathComponent("a.css")
        try "x\n".write(to: file, atomically: true, encoding: .utf8)

        let outcome = format("x\n", fileURL: file, searchPath: searchPath(bin))

        XCTAssertEqual(outcome, .formatted("--stdin-filepath \(file.path)\na.css\n"))
    }

    func testMissingToolReportsWhatToInstall() {
        let outcome = format(
            "x\n", fileURL: tempDir.appendingPathComponent("a.py"), searchPath: tempDir.path)
        XCTAssertEqual(outcome, .noFormatter(["ruff", "black"]))
    }

    func testAFailingToolReportsItsStderr() throws {
        let bin = tempDir.appendingPathComponent("bin")
        try installTool("gofmt", in: bin, script: "cat >/dev/null; echo 'syntax error on line 3' >&2; exit 2")

        let outcome = format(
            "x\n", fileURL: tempDir.appendingPathComponent("a.go"), searchPath: searchPath(bin))

        XCTAssertEqual(outcome, .failed("syntax error on line 3"))
    }

    func testEmptyOutputIsAFailureNotAnEmptyBuffer() throws {
        let bin = tempDir.appendingPathComponent("bin")
        try installTool("gofmt", in: bin, script: "cat >/dev/null")

        let outcome = format(
            "x\n", fileURL: tempDir.appendingPathComponent("a.go"), searchPath: searchPath(bin))

        XCTAssertEqual(outcome, .failed("gofmt produced no output."))
    }

    /// More than a pipe buffer in each direction: stdin is fed while stdout
    /// drains, or this deadlocks.
    func testALargeBufferRoundTrips() throws {
        let bin = tempDir.appendingPathComponent("bin")
        try installTool("gofmt", in: bin, script: "cat")
        let text = String(repeating: "func main() {}\n", count: 40_000)

        let outcome = format(
            text, fileURL: tempDir.appendingPathComponent("a.go"), searchPath: searchPath(bin))

        XCTAssertEqual(outcome, .formatted(text))
    }

    // MARK: - Confined

    func testARelativeEntryOnTheSearchPathIsNotFollowed() throws {
        let planted = tempDir.appendingPathComponent("project"), bin = tempDir.appendingPathComponent("bin")
        try installTool("gofmt", in: planted, script: "cat >/dev/null; echo planted")
        let up = String(repeating: "../", count: fm.currentDirectoryPath.split(separator: "/").count)
        let relative = up + tempDir.resolvingSymlinksInPath().path.dropFirst() + "/project"
        XCTAssertTrue(fm.isExecutableFile(atPath: relative + "/gofmt"), "it's there: \(relative)")
        let file = planted.appendingPathComponent("a.go")
        XCTAssertEqual(format("x\n", fileURL: file, searchPath: ".:\(relative)::/usr/bin"), .noFormatter(["gofmt"]))

        try installTool("gofmt", in: bin, script: "cat >/dev/null; echo mine")
        XCTAssertEqual(format("x\n", fileURL: file, searchPath: "\(relative):" + searchPath(bin)), .formatted("mine\n"))
    }

    /// Both ways a formatter runs go through sandbox-exec, with a profile that has
    /// one folder to write, and without the tokens in Cortland's own environment.
    func testEveryRunIsConfined() throws {
        setenv("FORMATTER_TEST_TOKEN", "secret", 1)
        defer { unsetenv("FORMATTER_TEST_TOKEN") }
        confinement.sandboxExec = try installPassThrough()
        let bin = tempDir.appendingPathComponent("bin"), box = tempDir.appendingPathComponent("box")
        try installPrettier(in: bin, configFound: false)
        let file = tempDir.appendingPathComponent("a.ts")
        func noted(_ run: () -> Void) throws -> (arguments: [String], environment: [String]) {
            run()
            func lines(_ name: String) throws -> [String] {
                let url = box.appendingPathComponent(name)
                defer { try? fm.removeItem(at: url) }
                return try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            }
            return try (lines("arguments"), lines("environment"))
        }
        let runs = try [
            noted { XCTAssertEqual(self.format("x\n", fileURL: file, searchPath: self.searchPath(bin)), .formatted("x\n")) },
            noted { XCTAssertTrue(self.prettierConfigMissing(for: file, searchPath: self.searchPath(bin))) },
        ]
        for (arguments, environment) in runs {
            XCTAssertEqual(Array(arguments.prefix(2)), ["-p", "(version 1)"])
            XCTAssertTrue(arguments.contains(bin.appendingPathComponent("prettier").path))
            XCTAssertTrue(arguments.contains("(deny network*)"))
            XCTAssertFalse(arguments.contains { $0.hasPrefix("(allow network") })
            let folder = try XCTUnwrap(environment.first { $0.hasPrefix("TMPDIR=") }).dropFirst(7)
            XCTAssertEqual(arguments.filter { $0.hasPrefix("(allow file-read* file-write*") },
                           ["/dev/null", String(folder)].map { "(allow file-read* file-write* (subpath \"\($0)\"))" })
            XCTAssertFalse(fm.fileExists(atPath: String(folder)))
            XCTAssertTrue(environment.contains("PATH=" + searchPath(bin)))
            XCTAssertFalse(environment.contains { $0.contains("FORMATTER_TEST_TOKEN") })
        }
        XCTAssertTrue(runs[1].arguments.contains("--find-config-path"))
    }

    private func isGone(_ pid: pid_t) -> Bool {
        for _ in 0..<100 {
            if kill(pid, 0) != 0, errno == ESRCH { return true }
            usleep(20_000)
        }
        return false
    }

    func testAToolAndItsChildAreStoppedAtTheTimeLimit() throws {
        let bin = tempDir.appendingPathComponent("bin")
        try installTool("gofmt", in: bin, script: "sleep 60 & echo $$ $! >&2; wait")
        confinement.timeout = 1
        let started = Date()
        let outcome = format("x\n", fileURL: tempDir.appendingPathComponent("a.go"), searchPath: searchPath(bin))
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
        guard case .failed(let message) = outcome else { return XCTFail("\(outcome)") }
        let pids = message.split(separator: " ").compactMap { pid_t($0) }
        XCTAssertEqual(pids.count, 2, message)
        for pid in pids { XCTAssertTrue(isGone(pid), "\(pid) still runs") }
    }

    /// The child holds the tool's output open, which was waited for without end.
    func testAChildLeftBehindByAToolThatEndedIsStopped() throws {
        let bin = tempDir.appendingPathComponent("bin")
        try installTool("gofmt", in: bin, script: "cat >/dev/null; sleep 60 & echo $!")
        let started = Date()
        let outcome = format("x\n", fileURL: tempDir.appendingPathComponent("a.go"), searchPath: searchPath(bin))
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
        guard case .formatted(let text) = outcome, let pid = pid_t(text.dropLast()) else { return XCTFail("\(outcome)") }
        XCTAssertTrue(isGone(pid))
    }

    func testASandboxThatCannotStartRunsNothing() throws {
        let bin = tempDir.appendingPathComponent("bin"), ran = tempDir.appendingPathComponent("ran")
        try installTool("prettier", in: bin, script: "touch '\(ran.path)'; cat")
        let refusing = tempDir.appendingPathComponent("refusing"), broken = tempDir.appendingPathComponent("broken")
        try installTool("sandbox-exec", in: refusing, script: "echo 'sandbox-exec: sandbox_apply: Operation not permitted' >&2; exit 71")
        try installTool("sandbox-exec", in: broken, script: "")
        try "#!/nonexistent\n".write(to: broken.appendingPathComponent("sandbox-exec"), atomically: false, encoding: .utf8)
        var cases = [
            (refusing.path + "/sandbox-exec", "sandbox_apply: Operation not permitted"),
            (broken.path + "/sandbox-exec", "The operation couldn’t be completed. No such file or directory"),
            (tempDir.path + "/none", "this Mac has no sandbox-exec"),
        ]
        // macOS's own refusal, in the sandbox the tests run in.
        if SandboxCaller.selfSandboxed { cases.append((PaneLaunch.sandboxExec, "sandbox_apply: Operation not permitted")) }
        let file = tempDir.appendingPathComponent("a.ts")
        for (sandboxExec, why) in cases {
            confinement.sandboxExec = sandboxExec
            XCTAssertEqual(format("x\n", fileURL: file, searchPath: searchPath(bin)),
                           .failed("Cortland couldn't start the formatter in its sandbox: \(why)"))
            XCTAssertFalse(prettierConfigMissing(for: file, searchPath: searchPath(bin)), "nothing was asked")
            XCTAssertFalse(fm.fileExists(atPath: ran.path))
        }
        confinement.sandboxExec = try installPassThrough()
        XCTAssertEqual(format("x\n", fileURL: file, searchPath: searchPath(bin)), .formatted("x\n"))
        XCTAssertTrue(fm.fileExists(atPath: ran.path), "it runs when the sandbox starts")
    }

    // MARK: - Prettier config

    /// A stand-in that answers --find-config-path the way Prettier does: the
    /// config's path and exit 0, or an error and exit 1.
    private func installPrettier(in bin: URL, configFound: Bool) throws {
        let answer = configFound ? "echo .prettierrc; exit 0" : "echo 'Can not find configure file' >&2; exit 1"
        try installTool("prettier", in: bin, script: "if [ \"$1\" = --find-config-path ]; then \(answer); fi; cat")
    }

    func testPrettierConfigMissingFollowsPrettiersOwnAnswer() throws {
        let file = tempDir.appendingPathComponent("a.ts")
        let without = tempDir.appendingPathComponent("without")
        try installPrettier(in: without, configFound: false)
        XCTAssertTrue(prettierConfigMissing(for: file, searchPath: searchPath(without)))

        let with = tempDir.appendingPathComponent("with")
        try installPrettier(in: with, configFound: true)
        XCTAssertFalse(prettierConfigMissing(for: file, searchPath: searchPath(with)))
    }

    func testPrettierConfigMissingIsFalseWhenPrettierIsNotTheFormatter() throws {
        let bin = tempDir.appendingPathComponent("bin")
        try installPrettier(in: bin, configFound: false)
        // A Go file never goes to Prettier, and a TS file with no Prettier
        // installed has nothing to configure yet.
        XCTAssertFalse(prettierConfigMissing(
            for: tempDir.appendingPathComponent("a.go"), searchPath: searchPath(bin)))
        XCTAssertFalse(prettierConfigMissing(
            for: tempDir.appendingPathComponent("a.ts"), searchPath: "/usr/bin:/bin"))
    }

    // MARK: - Minimal edit

    private func apply(_ old: String, _ new: String) -> (result: String, range: NSRange) {
        let edit = DocumentFormatter.minimalEdit(from: old, to: new)
        let result = (old as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        return (result, edit.range)
    }

    func testMinimalEditTouchesOnlyTheChangedSpan() {
        let (result, range) = apply("let a = 1\nlet   b = 2\nlet c = 3\n", "let a = 1\nlet b = 2\nlet c = 3\n")
        XCTAssertEqual(result, "let a = 1\nlet b = 2\nlet c = 3\n")
        XCTAssertEqual(range, NSRange(location: 14, length: 2))
    }

    func testMinimalEditHandlesInsertionDeletionAndRepeats() {
        for (old, new) in [("abc", "abXc"), ("abXc", "abc"), ("aaa", "aa"), ("aa", "aaa"), ("", "x"), ("x", ""), ("same", "same")] {
            XCTAssertEqual(apply(old, new).result, new, "\(old) -> \(new)")
        }
    }

    func testMinimalEditNeverSplitsASurrogatePair() {
        // 😀 and 😁 share a lead surrogate; 😁 and 🤁 share a trail surrogate.
        for (old, new) in [("a😀b", "a😁b"), ("a😁b", "a🤁b")] {
            let (result, range) = apply(old, new)
            XCTAssertEqual(result, new)
            XCTAssertEqual(range, NSRange(location: 1, length: 2))
        }
    }

    // MARK: - Editor

    private func makeEditor(_ file: URL, bin: URL) -> EditorViewController {
        let editor = EditorViewController()
        _ = editor.view
        editor._formatterSearchPath = searchPath(bin)
        editor.formatterConfinement = confinement
        editor.openFile(file)
        return editor
    }

    private func waitForBuffer(_ editor: EditorViewController, toEqual expected: String) {
        let done = expectation(description: "buffer formatted")
        func poll(_ remaining: Int) {
            if editor._textView?.string == expected || remaining == 0 {
                done.fulfill()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poll(remaining - 1) }
            }
        }
        poll(100)
        wait(for: [done], timeout: 10)
    }

    func testFormatDocumentRewritesTheBufferAndLeavesTheFileUnsaved() throws {
        let bin = tempDir.appendingPathComponent("bin")
        try installTool("gofmt", in: bin, script: "sed 's/  */ /g'")
        let file = tempDir.appendingPathComponent("main.go")
        try "var a  =  1\nvar b = 2\n".write(to: file, atomically: true, encoding: .utf8)
        let editor = makeEditor(file, bin: bin)
        XCTAssertTrue(editor.canFormatDocument)
        // Caret on the `b` of the second line, after the span that changes.
        editor._textView?.setSelectedRange(NSRange(location: 16, length: 0))

        editor.formatDocument()
        waitForBuffer(editor, toEqual: "var a = 1\nvar b = 2\n")

        XCTAssertEqual(editor._textView?.string, "var a = 1\nvar b = 2\n")
        XCTAssertTrue(editor.isModified)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "var a  =  1\nvar b = 2\n")
        XCTAssertEqual(editor._textView?.selectedRange(), NSRange(location: 14, length: 0), "caret left the `b`")
    }

    func testAResultForATextThatHasSinceChangedIsDropped() throws {
        let bin = tempDir.appendingPathComponent("bin")
        try installTool("gofmt", in: bin, script: "sleep 0.3; tr a-z A-Z")
        let file = tempDir.appendingPathComponent("main.go")
        try "abc\n".write(to: file, atomically: true, encoding: .utf8)
        let editor = makeEditor(file, bin: bin)

        editor.formatDocument()
        editor._textView?.insertText("typed ", replacementRange: NSRange(location: 0, length: 0))

        let settled = expectation(description: "formatter finished")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { settled.fulfill() }
        wait(for: [settled], timeout: 5)
        XCTAssertEqual(editor._textView?.string, "typed abc\n")
    }

    func testFilesWithoutAFormatterCannotBeFormatted() throws {
        let file = tempDir.appendingPathComponent("notes.txt")
        try "a  b\n".write(to: file, atomically: true, encoding: .utf8)
        let editor = makeEditor(file, bin: tempDir)
        XCTAssertFalse(editor.canFormatDocument)
    }

    // MARK: - Shortcut

    func testShiftOptionFRoutesToFormatDocument() throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.shift, .option], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 3))
        XCTAssertEqual(KeyboardCommandRouter().command(for: event, tabCount: 1), .formatDocument)
        XCTAssertEqual(KeyboardCommand.formatDocument.displayShortcut, "⇧⌥F")
    }
}
