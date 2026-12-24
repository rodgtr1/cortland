import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import Darwin
import Foundation
import JavaScriptCore
import XCTest

/// What Cortland runs for a proof (CortlandProof's ProofSite): a command
/// part's `run` (CORTLAND_PROOF=1, output capped at 16 KB), and a screenshot
/// part's steps, driven over the DevTools protocol on a pipe. The browser
/// here is a stand-in that speaks the protocol on fds 3 and 4, as Chrome
/// does with --remote-debugging-pipe; the site is python3's http.server.
final class ProofSiteTests: XCTestCase {
    private var root: URL!
    private var processes: [Process] = []

    private static var binaryDirectory: URL {
        Bundle(for: ProofSiteTests.self).bundleURL.deletingLastPathComponent()
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland-proofsite-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for p in processes where p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        processes = []
        try? FileManager.default.removeItem(at: root)
    }

    private let tidy: (Data) -> String = { String(decoding: $0, as: UTF8.self) }

    private func env(_ extra: [String: String] = [:]) -> [String: String] {
        ["PATH": "/usr/bin:/bin", "HOME": root.path, "CORTLAND_PROOF": "1"].merging(extra) { _, b in b }
    }

    // MARK: - Commands

    func testCommandRunsWithCortlandProofSetInTheCheckout() throws {
        let ran = ProofSite.runCommand("printf 'p=%s in %s' \"$CORTLAND_PROOF\" \"$(basename \"$PWD\")\"", root: root.path,
                                       env: env(), timeoutSeconds: 10, tidy: tidy)
        XCTAssertEqual(ran.state, "passed")
        XCTAssertEqual(ran.exitCode, 0)
        XCTAssertEqual(ran.output, "p=1 in \(root.lastPathComponent)")
        XCTAssertFalse(ran.cut)
    }

    func testCommandOutputIsCappedAtSixteenKBKeepingHeadAndTail() throws {
        let ran = ProofSite.runCommand("echo START; head -c 200000 /dev/zero | tr '\\0' x; echo; echo END", root: root.path,
                                       env: env(), timeoutSeconds: 20, tidy: tidy)
        XCTAssertEqual(ran.state, "passed")
        XCTAssertTrue(ran.cut)
        XCTAssertLessThanOrEqual(ran.output.utf8.count, Proof.maxCommandOutput + 200)
        XCTAssertTrue(ran.output.hasPrefix("START"))
        XCTAssertTrue(ran.output.hasSuffix("END\n"))
        XCTAssertEqual(ran.kept.count, 2)
        XCTAssertEqual(ran.outputFile, "", "none asked for")
    }

    func testAllOfACommandsOutputIsSavedInItsFileAndNoFileWhenItPrintsNothing() throws {
        let folder = root.appendingPathComponent("files").path
        let spec = ProofSite.helperSpec(commands: ["echo START; head -c 200000 /dev/zero | tr '\\0' x; echo; echo END", "true"],
                                        root: root.path, env: env(), timeoutSeconds: 20, outDir: folder)
        let ran = ProofSite.runSpec(spec, tidy: tidy)
        XCTAssertTrue(ran[0].cut)
        XCTAssertEqual(ran[0].outputFile, folder + "/command-1.txt")
        XCTAssertEqual(try String(contentsOfFile: ran[0].outputFile, encoding: .utf8),
                       "START\n" + String(repeating: "x", count: 200_000) + "\nEND\n")
        XCTAssertEqual(ran[1].outputFile, "")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["command-1.txt"])
    }

    func testAVeryLongOutputIsSavedToItsEnd() throws {
        let file = root.appendingPathComponent("long.txt").path
        let ran = ProofSite.runCommand("head -c 70000000 /dev/zero | tr '\\0' x; echo; echo LAST-LINE", root: root.path,
                                       env: env(), timeoutSeconds: 60, outputFile: file, tidy: tidy)
        XCTAssertEqual(ran.state, "passed")
        XCTAssertEqual(ran.outputFile, file)
        XCTAssertLessThanOrEqual(ran.output.utf8.count, Proof.maxCommandOutput + 200, "only the card's part is cut")
        let saved = try Data(contentsOf: URL(fileURLWithPath: file), options: .mappedIfSafe)
        XCTAssertEqual(saved.count, 70_000_000 + "\nLAST-LINE\n".utf8.count)
        XCTAssertEqual(String(decoding: saved.suffix(11), as: UTF8.self), "\nLAST-LINE\n")
    }

    func testCommandFailsTimesOutAndLeavesNothingRunning() throws {
        let failed = ProofSite.runCommand("echo nope; exit 3", root: root.path, env: env(), timeoutSeconds: 10, tidy: tidy)
        XCTAssertEqual(failed.state, "failed")
        XCTAssertEqual(failed.exitCode, 3)

        let start = Date()
        let slow = ProofSite.runCommand("sleep 30", root: root.path, env: env(), timeoutSeconds: 1, tidy: tidy)
        XCTAssertEqual(slow.state, "timedOut")
        XCTAssertLessThan(Date().timeIntervalSince(start), 6)

        // What it started in the background goes with it.
        let marker = root.appendingPathComponent("bg.pid").path
        let quick = ProofSite.runCommand("sleep 30 & echo $! > '\(marker)'; echo started", root: root.path, env: env(),
                                         timeoutSeconds: 10, tidy: tidy)
        XCTAssertEqual(quick.state, "passed")
        let pid = try XCTUnwrap(Int32(String(contentsOfFile: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        usleep(200_000)
        XCTAssertNotEqual(kill(pid, 0), 0, "the background sleep was killed with its group")
    }

    // MARK: - The helper (cortlandd --proof-run, --proof-wait)

    private func runHelper(_ args: [String], timeout: TimeInterval = 60) throws -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = Self.binaryDirectory.appendingPathComponent("cortlandd")
        p.arguments = args
        p.environment = env()
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        processes.append(p)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let deadline = Date() + timeout
        while p.isRunning && Date() < deadline { usleep(20_000) }
        XCTAssertFalse(p.isRunning, "the helper ended")
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func testHelperRunsTheCommandsItIsGivenAndDeletesTheSpec() throws {
        let spec = ProofSite.helperSpec(commands: ["printf \"proof=$CORTLAND_PROOF\"", "exit 4"], root: root.path,
                                        env: env(), timeoutSeconds: 10)
        let path = root.appendingPathComponent("spec.json").path
        try JSONEncoder().encode(JSONValue.object(spec)).write(to: URL(fileURLWithPath: path))
        let (status, out) = try runHelper(["--proof-run", path])
        XCTAssertEqual(status, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "the spec is read once and deleted")
        guard case .object(let o)? = try? JSONDecoder().decode(JSONValue.self, from: Data(out.utf8)) else {
            return XCTFail("not JSON: \(out)")
        }
        let results = (o["results"]?.arrayValue ?? []).compactMap(\.objectValue).map(Proof.ranFromJSON)
        XCTAssertEqual(results.map(\.state), ["passed", "failed"])
        XCTAssertEqual(results.first?.output, "proof=1")
        XCTAssertEqual(results.last?.exitCode, 4)
    }

    private func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &len) } }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    private func site(_ port: Int) throws -> URL {
        let dir = root.appendingPathComponent("site")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "<h1>Hi</h1><input id=name>".write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        return dir
    }

    private var serveCommand: (Int) -> String { { "exec /usr/bin/python3 -m http.server \($0) --bind 127.0.0.1" } }

    func testProofWaitAnswersOnlyOnceSomethingIsThere() throws {
        let port = freePort()
        let url = "http://127.0.0.1:\(port)/"
        XCTAssertEqual(try runHelper(["--proof-wait", url, "0"]).status, 1, "nothing answers yet")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/bin/sh")
        server.arguments = ["-c", serveCommand(port)]
        server.currentDirectoryURL = try site(port)
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        processes.append(server)
        let (status, out) = try runHelper(["--proof-wait", url, "20"])
        XCTAssertEqual(status, 0)
        XCTAssertEqual(out.trimmingCharacters(in: .whitespacesAndNewlines), "200")
    }

    // MARK: - Screenshots

    /// A stand-in browser: answers the DevTools calls ProofSite makes, on fds
    /// 3 (in) and 4 (out). FAKE_MODE: ok, die-navigate, fail-expect, not-field.
    private static let fakeBrowser = #"""
#!/usr/bin/python3
import base64, json, os, sys
mode = os.environ.get("FAKE_MODE", "ok")
png = base64.b64encode(bytes.fromhex(
    "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489"
    "0000000d49444154789c6360f8cfc00000030101009b5f8d3a0000000049454e44ae426082")).decode()
buf = b""
def send(o):
    data = (json.dumps(o) + "\0").encode()
    while data:
        n = os.write(4, data)
        data = data[n:]
def answer(m):
    method = m.get("method", "")
    p = m.get("params", {})
    if method == "Target.createTarget": return {"targetId": "T1"}
    if method == "Target.attachToTarget": return {"sessionId": "S1"}
    if method == "Page.navigate":
        if mode == "die-navigate": os._exit(3)
        return {"frameId": "F1"}
    if method == "Page.captureScreenshot": return {"data": png}
    if method == "Runtime.evaluate":
        e = p.get("expression", "")
        if e == "document.readyState": v = "complete"
        elif "getEntriesByType" in e: v = {"status": 200, "url": "http://site/"}
        elif e.startswith("(function(sel, mode)"): v = {"found": True, "x": 10, "y": 10}
        elif e.startswith("(function(w)"):
            v = {"ok": False, "seen": "nope"} if mode == "fail-expect" else {"ok": True}
            if mode == "not-field": v = {"error": "not a form field (an input, textarea or select)"}
        elif "__cortlandReload &&" in e: v = True
        else: v = None
        return {"result": {"type": "object", "value": v}}
    return {}
while True:
    chunk = os.read(3, 65536)
    if not chunk: break
    buf += chunk
    while b"\0" in buf:
        raw, buf = buf.split(b"\0", 1)
        m = json.loads(raw)
        send({"id": m["id"], "result": answer(m)})
"""#

    private func fakeBrowserPath() throws -> String {
        let path = root.appendingPathComponent("fakebrowser.py").path
        try Self.fakeBrowser.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    private func shootOptions(mode: String, port: Int, serve: String? = nil) throws -> ProofSite.ShootOptions {
        var o = ProofSite.ShootOptions()
        o.serve = ProofSite.ServeOptions(command: serve ?? serveCommand(port), workDir: try site(port).path,
                                         env: env(["FAKE_MODE": mode]), url: "http://127.0.0.1:\(port)",
                                         readyTimeoutSeconds: 20)
        o.browser = try fakeBrowserPath()
        o.outDir = root.appendingPathComponent("shots").path
        o.stepTimeoutMs = 600
        return o
    }

    private let steps: [Proof.Step] = [
        Proof.Step(action: "open", value: "/"),
        Proof.Step(action: "click", value: "text=Hi"),
        Proof.Step(action: "type", value: "Ada", into: "#name"),
        Proof.Step(action: "wait", ms: 20),
        Proof.Step(action: "reload"),
        Proof.Step(action: "expect", value: "h1", text: "Hi"),
        Proof.Step(action: "gone", value: ".error"),
        Proof.Step(action: "shot", value: "Done"),
    ]

    func testShootRunsEveryStepAndSavesTheShots() throws {
        let results = ProofSite.shoot(try shootOptions(mode: "ok", port: freePort()), [steps])
        XCTAssertEqual(results.count, 1)
        let ran = try XCTUnwrap(results.first)
        XCTAssertEqual(ran.state, "passed", ran.note)
        XCTAssertEqual(ran.shots.map(\.label), ["Done"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: ran.shots[0].path))
        XCTAssertGreaterThan(ran.durationMs, 0)
    }

    func testAnExpectThatNeverHoldsFailsAtItsStepWithAShotOfThePage() throws {
        let results = ProofSite.shoot(try shootOptions(mode: "fail-expect", port: freePort()), [steps])
        let ran = try XCTUnwrap(results.first)
        XCTAssertEqual(ran.state, "failed")
        XCTAssertEqual(ran.failedStep, 5)
        XCTAssertTrue(ran.note.contains("expected h1 to show \"Hi\"; it shows \"nope\""), ran.note)
        XCTAssertEqual(ran.shots.filter(\.failure).count, 1)
    }

    func testAValueCheckOnANonFieldFailsAtOnce() throws {
        var o = try shootOptions(mode: "not-field", port: freePort())
        o.stepTimeoutMs = 20_000
        let step = Proof.Step(action: "expect", value: "#first", field: "x")
        let ran = try XCTUnwrap(ProofSite.shoot(o, [[Proof.Step(action: "open", value: "/"), step]]).first)
        XCTAssertEqual(ran.state, "failed")
        XCTAssertEqual(ran.failedStep, 1)
        XCTAssertTrue(ran.note.contains("#first is not a form field"), ran.note)
        XCTAssertLessThan(ran.durationMs, 10_000, "it doesn't poll for the step's whole time")
    }

    /// The check script itself, run in JavaScriptCore on stand-in elements (no
    /// test here has a real page): #secret is a password field, #name a text
    /// field, #first an <li>.
    private func runCheck(_ step: Proof.Step) throws -> [String: Any] {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript(#"""
        const Node = {TEXT_NODE: 3, ELEMENT_NODE: 1};
        const box = {checkVisibility: () => true, getBoundingClientRect: () => ({width: 9, height: 9}), childNodes: []};
        const page = {
          '#secret': [{...box, tagName: 'INPUT', type: 'password', value: 'hunter2'}],
          '#name': [{...box, tagName: 'INPUT', type: 'text', value: 'Ada'}],
          '#first': [{...box, tagName: 'LI', value: 0, childNodes: [{nodeType: 3, data: 'One'}]}],
        };
        page['.mixed'] = [...page['#first'], ...page['#name']];
        const document = {querySelectorAll: s => page[s] || []};
        """#)
        let got = js.evaluateScript(ProofSite.checkScript(step))
        XCTAssertNil(js.exception, js.exception?.toString() ?? "")
        return try XCTUnwrap(got?.toDictionary() as? [String: Any])
    }

    func testATextCheckNeverReadsAPasswordField() throws {
        let text = try runCheck(Proof.Step(action: "expect", value: "#secret", text: "hunter2"))
        XCTAssertEqual(text["ok"] as? Bool, false)
        XCTAssertEqual(text["seen"] as? String, "")
        let value = try runCheck(Proof.Step(action: "expect", value: "#secret", field: "hunter2"))
        XCTAssertEqual(value["ok"] as? Bool, true)
        let name = try runCheck(Proof.Step(action: "expect", value: "#name", text: "Ada"))
        XCTAssertEqual(name["ok"] as? Bool, true)
    }

    func testAValueCheckOnANonFieldIsAnError() throws {
        let first = try runCheck(Proof.Step(action: "expect", value: "#first", field: "One"))
        XCTAssertEqual(first["error"] as? String,
                       #"not a form field (an input, textarea or select), so it has no value; "text" checks what it shows"#)
        let mixed = try runCheck(Proof.Step(action: "expect", value: ".mixed", field: "Ada"))
        XCTAssertEqual(mixed["ok"] as? Bool, true, "one match that is a field is enough")
    }

    func testABrowserThatDiesEndsTheRun() throws {
        let results = ProofSite.shoot(try shootOptions(mode: "die-navigate", port: freePort()), [steps, steps])
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].state, "failed")
        XCTAssertTrue(results[0].note.contains("stopped"), results[0].note)
        XCTAssertEqual(results[1].state, "error")
        XCTAssertTrue(results[1].note.hasPrefix("it didn't run"), results[1].note)
    }

    func testNoBrowserOrNoSiteMeansNoScreenshots() throws {
        var o = try shootOptions(mode: "ok", port: freePort())
        o.browser = ""
        XCTAssertTrue(ProofSite.shoot(o, [steps]).allSatisfy { $0.state == "error" && $0.note.contains("no Chromium-family browser") })

        let dead = try shootOptions(mode: "ok", port: freePort(), serve: "echo broken; exit 3")
        let ran = try XCTUnwrap(ProofSite.shoot(dead, [steps]).first)
        XCTAssertEqual(ran.state, "error")
        XCTAssertTrue(ran.note.contains("the site didn't start: its command ended (exit 3)"), ran.note)
        XCTAssertTrue(ran.note.contains("broken"), ran.note)
    }

    func testASiteAlreadyAnsweringIsNotTheCheckoutsSite() throws {
        let port = freePort()
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sh")
        other.arguments = ["-c", serveCommand(port)]
        other.currentDirectoryURL = try site(port)
        other.standardOutput = FileHandle.nullDevice
        other.standardError = FileHandle.nullDevice
        try other.run()
        processes.append(other)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/"))
        XCTAssertNotNil(ProofSite.waitFor(url, timeout: 20).status)
        let ran = try XCTUnwrap(ProofSite.shoot(try shootOptions(mode: "ok", port: port), [steps]).first)
        XCTAssertEqual(ran.state, "error")
        XCTAssertTrue(ran.note.contains("something already answers"), ran.note)
    }

    func testHelperTakesScreenshotsToo() throws {
        let o = try shootOptions(mode: "ok", port: freePort())
        let spec = ProofSite.helperSpec(shots: o, parts: [steps])
        let path = root.appendingPathComponent("shots.json").path
        try JSONEncoder().encode(JSONValue.object(spec)).write(to: URL(fileURLWithPath: path))
        let (status, out) = try runHelper(["--proof-run", path])
        XCTAssertEqual(status, 0)
        guard case .object(let obj)? = try? JSONDecoder().decode(JSONValue.self, from: Data(out.utf8)) else {
            return XCTFail("not JSON: \(out)")
        }
        let results = (obj["results"]?.arrayValue ?? []).compactMap(\.objectValue).map(Proof.ranFromJSON)
        XCTAssertEqual(results.map(\.state), ["passed"], results.first?.note ?? "")
        XCTAssertEqual(results.first?.shots.count, 1)
    }
}
