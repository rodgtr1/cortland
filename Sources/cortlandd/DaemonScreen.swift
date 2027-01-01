import CortlandCore
import CortlandDaemonProtocol
import Foundation
import SwiftTerm

/// A session's screen, drawn by cortlandd from its replay buffer and then from
/// each output chunk, for `pane_read` and `wait_output` on a pane no window
/// shows (a headless worker, or any session while no window is attached).
final class ScreenReader {
    /// Answers nothing: what the program asks of its terminal goes to the
    /// window when one shows it.
    private final class Quiet: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private static let scrollbackLines = 5000
    private let quiet: Quiet
    let terminal: Terminal

    init(replay: Data, size: TerminalSize) {
        let quiet = Quiet()
        var options = TerminalOptions.default
        options.cols = max(2, size.cols)
        options.rows = max(1, size.rows)
        options.scrollback = Self.scrollbackLines
        self.quiet = quiet
        terminal = Terminal(delegate: quiet, options: options)
        feed(replay)
    }

    func feed(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        terminal.feed(byteArray: [UInt8](bytes))
    }

    func resize(_ size: TerminalSize) {
        guard size.cols > 0, size.rows > 0 else { return }
        terminal.resize(cols: max(2, size.cols), rows: size.rows)
    }

    /// The bottom 12 written rows of the screen, as the window's visible read:
    /// suggestion text at the cursor is marked so it can't pass for typed input.
    /// Blank rows below the last written one are dropped first, since a screen
    /// no window has sized is mostly empty below a short output. Without
    /// `markingSuggestions` nothing is marked: to look for a question on, as a
    /// menu's gray footer under the cursor isn't a suggestion.
    func visibleText(lineLimit: Int?, markingSuggestions: Bool = true) -> String {
        let cursor = terminal.getCursorLocation()
        var rows: [String] = []
        for row in 0..<terminal.rows {
            guard let line = terminal.getLine(row: row) else { continue }
            if markingSuggestions, row == cursor.y, let marked = GhostText.markedLine(line, cursorCol: cursor.x) {
                rows.append(marked)
            } else {
                rows.append(line.translateToString(trimRight: true))
            }
        }
        while let last = rows.last, last.allSatisfy({ $0.isWhitespace || $0 == "\0" }) { rows.removeLast() }
        return TerminalTranscript.lastLines(of: rows.suffix(12).joined(separator: "\n"), limit: lineLimit)
    }

    var isOnAlternateScreen: Bool { terminal.isCurrentBufferAlternate }

    var mainScreenText: String {
        String(decoding: terminal.getBufferAsData(kind: .normal), as: UTF8.self)
    }

    var alternateFrameText: String {
        String(decoding: terminal.getBufferAsData(kind: .alt), as: UTF8.self)
    }
}

/// A `wait_output` on a pane no window shows.
struct OutputWaiter {
    let clientFd: Int32
    let sessionId: String
    let needle: String
    /// The last `needle.count - 1` characters seen, so a match across two
    /// chunks is still found.
    var carry: String
    let deadlineAt: Int

    /// True once `needle` is in the carried tail and this chunk.
    mutating func feed(_ chunk: String) -> Bool {
        let haystack = carry + chunk
        if haystack.contains(needle) { return true }
        carry = String(haystack.suffix(needle.count - 1))
        return false
    }
}

extension DaemonServer {
    /// How much of the end of the replay buffer `wait_output` checks when it
    /// starts, as the window checks its recent-output buffer.
    private static let outputWaitSeedBytes = 64_000

    /// The session `raw` names when no window shows it, so cortlandd answers
    /// for it instead of the window.
    func sessionNoWindowShows(_ raw: String) -> Session? {
        guard !raw.isEmpty else { return nil }
        let id: String
        if let uuid = UUID(uuidString: raw) {
            id = uuid.uuidString.lowercased()
        } else if case .success(let resolved) = PaneNames.resolve(raw, in: paneDirectory()) {
            id = resolved
        } else {
            return nil
        }
        guard let session = findSession(paneId: id), windowClient == nil || session.client == nil else { return nil }
        return session
    }

    func screen(of session: Session) -> ScreenReader {
        if let screen = session.screen { return screen }
        let screen = ScreenReader(replay: session.replay.replay(), size: session.size)
        session.screen = screen
        return screen
    }

    // MARK: - pane_read

    func handleDaemonPaneRead(client: ControlClient, req: [String: JSONValue], session: Session) {
        let source = req["source"]?.stringValue ?? "visible"
        let format = req["format"]?.stringValue ?? "text"
        let lines = req["lines"]?.intValue
        let since = req["since"]?.stringValue
        guard source == "visible" || source == "recent",
              format == "text" || format == "json",
              req["lines"] == nil || lines.map({ (1...10_000).contains($0) }) == true,
              req["since"] == nil || since.map({ $0.count <= 128 }) == true else {
            replyControl(client, ipcFail("Invalid arguments for command: pane_read"))
            return
        }
        if format == "json" {
            replyControl(client, ipcOk(["commands": .array(commandRecords(of: session, limit: lines))]))
        } else if source == "recent" {
            let read = recentRead(of: session, since: since, lineLimit: lines)
            var result: [String: JSONValue] = ["text": .string(read.text), "cursor": .string(read.cursor)]
            if read.truncated { result["truncated"] = .bool(true) }
            replyControl(client, ipcOk(result))
        } else {
            replyControl(client, ipcOk(["text": .string(screen(of: session).visibleText(lineLimit: lines))]))
        }
    }

    /// A `recent` read, with the window's cursor rules: `<generation>:<bytes>`,
    /// where bytes counts every byte the session has written. A cursor from
    /// another generation, or one before what the replay buffer still holds,
    /// re-reads in full with `truncated`.
    func recentRead(of session: Session, since: String?, lineLimit: Int?) -> (text: String, cursor: String, truncated: Bool) {
        let total = session.totalOutputBytes
        let raw = session.replay.contents()
        let dropped = total - raw.count
        let cursor = "\(session.generation):\(total)"
        let offset = since.flatMap { TerminalTranscript.parseRecentCursor($0, generation: session.generation) }
            .flatMap { $0 >= dropped && $0 <= total ? $0 : nil }
        let stale = since != nil && offset == nil

        if let offset {
            if screen(of: session).isOnAlternateScreen {
                // A full-screen program repaints in place: what is new is the frame.
                let frame = offset >= total ? "" : TerminalTranscript.transcript(
                    screen: screen(of: session).alternateFrameText, limit: lineLimit)
                return (frame, cursor, false)
            }
            let tail = raw.suffix(from: raw.startIndex + (offset - dropped))
            return (TerminalTranscript.transcript(String(decoding: tail, as: UTF8.self), limit: lineLimit), cursor, false)
        }
        let screen = screen(of: session)
        let text = screen.isOnAlternateScreen
            ? TerminalTranscript.transcript(scrollback: screen.mainScreenText, frame: screen.alternateFrameText, limit: lineLimit)
            : TerminalTranscript.transcript(screen: screen.mainScreenText, limit: lineLimit)
        return (text, cursor, stale)
    }

    /// `pane_read --json`: the commands the replay buffer holds whole, from the
    /// shell integration's OSC 133 `C` (with the command line) to `D` (with
    /// its exit code). The replay keeps no times, so there is no duration.
    private func commandRecords(of session: Session, limit: Int?) -> [JSONValue] {
        let text = String(decoding: session.replay.contents(), as: UTF8.self)
        guard let regex = try? NSRegularExpression(
            pattern: "\u{001B}\\]133;([A-Za-z])(?:;([^\u{001B}\u{0007}]*))?(?:\u{001B}\\\\|\u{0007})") else { return [] }
        let ns = text as NSString
        var records: [JSONValue] = []
        var open: (command: String, outputStart: Int)?
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let kind = ns.substring(with: match.range(at: 1))
            let parameter = match.range(at: 2).location == NSNotFound ? nil : ns.substring(with: match.range(at: 2))
            switch kind {
            case "C":
                open = (ShellIntegrationParser.decodeCommandParameter(parameter), match.range.location + match.range.length)
            case "D":
                guard let started = open else { continue }
                open = nil
                let output = ns.substring(with: NSRange(location: started.outputStart,
                                                        length: match.range.location - started.outputStart))
                let clean = TerminalTranscript.stripANSIEscapes(TerminalTranscript.stripOSCSequences(output))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                records.append(.object([
                    "command": .string(started.command),
                    "exit_code": .number(Double(parameter.flatMap { Int($0) } ?? 0)),
                    "output": .string(clean),
                ]))
            default:
                break
            }
        }
        if let limit, limit > 0, records.count > limit { return Array(records.suffix(limit)) }
        return records
    }

    // MARK: - wait_output

    func handleDaemonWaitOutput(client: ControlClient, req: [String: JSONValue], session: Session) {
        guard let match = req["match"]?.stringValue, !match.isEmpty, match.count <= 16_384 else {
            replyControl(client, ipcFail("Invalid arguments for command: wait_output"))
            return
        }
        let timeoutMs: Int
        if let raw = req["timeout_ms"] {
            guard let v = raw.intValue, (1...3_600_000).contains(v) else {
                replyControl(client, ipcFail("Invalid arguments for command: wait_output"))
                return
            }
            timeoutMs = v
        } else {
            timeoutMs = 30_000
        }
        let seed = TerminalTranscript.stripANSIEscapes(
            String(decoding: session.replay.contents().suffix(Self.outputWaitSeedBytes), as: UTF8.self))
        if seed.contains(match) || screen(of: session).visibleText(lineLimit: nil).contains(match) {
            replyControl(client, ipcOk(["matched": .bool(true)]))
            return
        }
        guard session.exit == nil else {
            replyControl(client, ipcFail("Pane closed while waiting"))
            return
        }
        outputWaiters.append(OutputWaiter(
            clientFd: client.fd,
            sessionId: session.id,
            needle: match,
            carry: String(seed.suffix(match.count - 1)),
            deadlineAt: now() + timeoutMs
        ))
    }

    /// Feeds a session's new output to its screen and its output waiters.
    func screenAndWaitersSaw(_ output: Data, from session: Session) {
        session.totalOutputBytes += output.count
        session.screen?.feed(output)
        guard outputWaiters.contains(where: { $0.sessionId == session.id }) else { return }
        let chunk = TerminalTranscript.stripANSIEscapes(String(decoding: output, as: UTF8.self))
        for idx in outputWaiters.indices.reversed() where outputWaiters[idx].sessionId == session.id {
            guard outputWaiters[idx].feed(chunk) else { continue }
            let waiter = outputWaiters.remove(at: idx)
            if let c = controlClients[waiter.clientFd], !c.closed {
                replyControl(c, ipcOk(["matched": .bool(true)]))
            }
        }
    }

    /// The session ended or went: nothing more will match.
    func resolveOutputWaitersOnClose(sessionId: String) {
        for idx in outputWaiters.indices.reversed() where outputWaiters[idx].sessionId == sessionId {
            let waiter = outputWaiters.remove(at: idx)
            if let c = controlClients[waiter.clientFd], !c.closed {
                replyControl(c, ipcFail("Pane closed while waiting"))
            }
        }
    }

    func expireOutputWaiters(at t: Int) {
        for idx in outputWaiters.indices.reversed() where t >= outputWaiters[idx].deadlineAt {
            let waiter = outputWaiters.remove(at: idx)
            if let c = controlClients[waiter.clientFd], !c.closed {
                replyControl(c, ipcOk(["matched": .bool(false)]))
            }
        }
    }
}
