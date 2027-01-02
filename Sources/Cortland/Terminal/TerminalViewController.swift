import Cocoa
import CortlandDaemonProtocol
import CortlandIPCCore
import SwiftTerm

protocol TerminalViewControllerDelegate: AnyObject {
    func terminalDidUpdateTitle(_ terminal: TerminalViewController, directory: String, branch: String?)
    func terminalDidDetectAgentState(_ terminal: TerminalViewController, state: AgentState)
    /// The state of an agent that was running before the app was.
    func terminalDidRecoverAgentState(_ terminal: TerminalViewController, state: AgentState)
    func terminalDidUpdateCommandStatus(_ terminal: TerminalViewController, status: TerminalCommandStatus?)
    func terminalRequestsOpenURL(_ terminal: TerminalViewController, url: URL)
    func terminalRequestsOpenFile(_ terminal: TerminalViewController, path: String, line: Int?)
}

/// Classifies the raw byte sequences the terminal sends upstream to the child
/// process, so we can tell genuine keystrokes from terminal-generated reports
/// (focus / mouse) and, within mouse reports, pointer motion from button clicks.
enum MouseReportClassifier {
    /// True when `data` is purely a focus-tracking (CSI I / CSI O) or
    /// mouse-report (CSI M… / CSI <…) sequence the terminal generated on its
    /// own, rather than a genuine keystroke or paste.
    nonisolated static func isTerminalGeneratedReport(_ data: ArraySlice<UInt8>) -> Bool {
        guard data.count >= 3 else { return false }
        let bytes = Array(data)
        guard bytes[0] == 0x1B, bytes[1] == 0x5B else { return false } // ESC [
        switch bytes[2] {
        case 0x49, 0x4F:          // CSI I / CSI O — focus in / focus out
            return bytes.count == 3
        case 0x4D, 0x3C:          // CSI M / CSI < — mouse report (X10 / SGR)
            return true
        default:
            return false
        }
    }

    /// A mouse report that presses or releases a button, used to track button
    /// state. A hover (motion with no button) and a drag (motion with a button
    /// held) encode identically in the button field, so the bytes of a motion
    /// report alone can't tell them apart — only the running press/release
    /// state can.
    nonisolated enum ButtonTransition: Equatable { case press, release, none }

    /// Classifies whether `data` presses or releases a mouse button (as opposed
    /// to motion, wheel, or a non-mouse sequence). Wheel events (bit 6) are not
    /// treated as button holds.
    nonisolated static func buttonTransition(_ data: ArraySlice<UInt8>) -> ButtonTransition {
        guard data.count >= 4 else { return .none }
        let bytes = Array(data)
        guard bytes[0] == 0x1B, bytes[1] == 0x5B else { return .none } // ESC [
        switch bytes[2] {
        case 0x3C: // SGR: ESC [ < Cb ; Cx ; Cy (M|m)
            if isMouseMotionReport(data) { return .none }
            var value = 0
            var sawDigit = false
            for b in bytes[3...] {
                guard b >= 0x30, b <= 0x39 else { break }
                value = value * 10 + Int(b - 0x30)
                sawDigit = true
            }
            guard sawDigit, (value & 0x40) == 0 else { return .none } // skip wheel
            switch bytes[bytes.count - 1] {
            case 0x4D: return .press   // 'M'
            case 0x6D: return .release // 'm'
            default:   return .none
            }
        case 0x4D: // X10: ESC [ M Cb Cx Cy — no per-button release; button 3 = release
            if isMouseMotionReport(data) { return .none }
            let cb = Int(bytes[3]) - 32
            guard cb >= 0, (cb & 0x40) == 0 else { return .none } // skip wheel
            return (cb & 0x03) == 3 ? .release : .press
        default:
            return .none
        }
    }

    /// True when `data` is a mouse *motion* report (the pointer moved) rather
    /// than a button press or release. Motion is flagged by bit 5 (value 0x20)
    /// of the button field, in both SGR (`CSI < Cb ; Cx ; Cy`) and X10
    /// (`CSI M Cb Cx Cy`, each byte offset by 32) encodings. Clicks and
    /// releases leave that bit clear.
    nonisolated static func isMouseMotionReport(_ data: ArraySlice<UInt8>) -> Bool {
        guard data.count >= 4 else { return false }
        let bytes = Array(data)
        guard bytes[0] == 0x1B, bytes[1] == 0x5B else { return false } // ESC [
        switch bytes[2] {
        case 0x3C: // SGR: ESC [ < Cb ; Cx ; Cy (M | m)
            var value = 0
            var sawDigit = false
            for b in bytes[3...] {
                guard b >= 0x30, b <= 0x39 else { break }
                value = value * 10 + Int(b - 0x30)
                sawDigit = true
            }
            return sawDigit && (value & 0x20) != 0
        case 0x4D: // X10: ESC [ M Cb Cx Cy
            let cb = Int(bytes[3]) - 32
            return cb >= 0 && (cb & 0x20) != 0
        default:
            return false
        }
    }
}

/// What Cortland does with the string under a clicked cell: open it as a file
/// in the built-in editor, or hand it to the system opener as a URL.
enum TerminalLinkTarget: Equatable {
    case file(path: String, line: Int?)
    case url(URL)
}

/// Turns the string SwiftTerm reports under a clicked cell into a URL worth
/// handing to the browser.
///
/// SwiftTerm's implicit matcher is a path matcher as much as a URL one, so it
/// happily returns `developers.cloudflare.com/docs-for-agents/` — a real link
/// with no scheme. `NSWorkspace` can't open that (it fails with -50, "The
/// application can't be opened"), so a link whose first segment reads as a
/// hostname is promoted to https here. Everything else that isn't http(s) is
/// refused: file paths get their turn earlier, in the ⌘+click file handler.
enum TerminalLinkNormalizer {
    nonisolated static func openableURL(from raw: String) -> URL? {
        var candidate = raw
        // Trim punctuation that commonly trails URLs in prose.
        while let last = candidate.last, ".,;:!?".contains(last) {
            candidate.removeLast()
        }
        guard !candidate.isEmpty else { return nil }

        let lowered = candidate.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") {
            return URL(string: candidate)
        }
        // Scheme-ish text that isn't http(s) — mailto:, file:, a Windows path —
        // is none of our business. Checked before the hostname test because a
        // dotted authority with a port (`host.com:8080/x`) parses as a URL whose
        // "scheme" is the host: dots are legal scheme characters.
        guard !lowered.contains("://"),
              looksLikeHostname(candidate.prefix { $0 != "/" }) else { return nil }
        return URL(string: "https://" + candidate)
    }

    /// A dotted authority (`docs.example.com`, `example.co.uk:8080`) as opposed
    /// to a relative file path. Requires two or more labels and an alphabetic
    /// last one, so `src/main.rs` and `build/out.tar.gz` stay paths.
    nonisolated private static func looksLikeHostname(_ authority: Substring) -> Bool {
        var host = authority
        // Strip a trailing :port, but only if it really is digits.
        if let colon = host.lastIndex(of: ":") {
            let port = host[host.index(after: colon)...]
            guard !port.isEmpty, port.allSatisfy(\.isNumber) else { return false }
            host = host[..<colon]
        }

        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty,
                  label.first != "-", label.last != "-",
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
            else { return false }
        }
        guard let tld = labels.last, tld.count >= 2, tld.count <= 24,
              tld.allSatisfy({ $0.isASCII && $0.isLetter }) else { return false }
        return true
    }

    /// The one decision behind every clicked link in a terminal pane: is this
    /// text a file Cortland should open in the editor, a URL for the system
    /// opener, or nothing at all?
    ///
    /// Files win over URLs — `example.com/notes.md` is a link, but if a file by
    /// that name sits in the pane's cwd the click meant the file. "Nothing at
    /// all" matters as much as the other two: a schemeless string that isn't a
    /// file must never reach `NSWorkspace`, which answers it with -50 and a
    /// Finder alert ("The application can't be opened").
    ///
    /// `fileExists` is injected so the decision stays pure and testable.
    nonisolated static func target(
        for raw: String,
        relativeTo cwd: String,
        fileExists: (String) -> Bool
    ) -> TerminalLinkTarget? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let file = fileTarget(from: trimmed, relativeTo: cwd, fileExists: fileExists) {
            return .file(path: file.path, line: file.line)
        }
        if let url = openableURL(from: trimmed) {
            return .url(url)
        }
        // Schemes Cortland has no opinion about (mailto:, ssh://) still belong to
        // the system opener — they're the reason SwiftTerm's handler existed.
        if let url = systemSchemeURL(trimmed) {
            return .url(url)
        }
        return nil
    }

    /// A path on disk, with the `:line[:column]` suffix compilers and agents
    /// print stripped off. The unstripped form is tried first, so a file whose
    /// name really does end in `:12` still opens.
    nonisolated private static func fileTarget(
        from raw: String,
        relativeTo cwd: String,
        fileExists: (String) -> Bool
    ) -> (path: String, line: Int?)? {
        var candidate = raw
        if candidate.lowercased().hasPrefix("file://") {
            // Emitters hand these over unencoded as often as not, so the scheme
            // and authority come off by hand rather than through URL parsing.
            let afterScheme = candidate.dropFirst("file://".count)
            guard let firstSlash = afterScheme.firstIndex(of: "/") else { return nil }
            let path = String(afterScheme[firstSlash...])
            candidate = path.removingPercentEncoding ?? path
        }

        if let resolved = resolvedPath(candidate, relativeTo: cwd), fileExists(resolved) {
            return (resolved, nil)
        }

        // Peel at most two trailing `:<digits>` groups — `file.swift:120:8`.
        var stem = candidate
        var numbers: [Int] = []
        while numbers.count < 2, let colon = stem.lastIndex(of: ":") {
            let tail = stem[stem.index(after: colon)...]
            guard !tail.isEmpty, tail.allSatisfy(\.isNumber), let value = Int(tail) else { return nil }
            stem = String(stem[..<colon])
            numbers.insert(value, at: 0)
            if let resolved = resolvedPath(stem, relativeTo: cwd), fileExists(resolved) {
                return (resolved, numbers.first)
            }
        }
        return nil
    }

    nonisolated private static func resolvedPath(_ candidate: String, relativeTo cwd: String) -> String? {
        guard !candidate.isEmpty else { return nil }
        let expanded: String
        if candidate.hasPrefix("~") {
            expanded = NSString(string: candidate).expandingTildeInPath
        } else if candidate.hasPrefix("/") {
            expanded = candidate
        } else {
            guard !cwd.isEmpty else { return nil }
            expanded = URL(fileURLWithPath: cwd).appendingPathComponent(candidate).path
        }
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    /// A link with a real scheme that isn't ours to interpret. The scheme test
    /// excludes `.` deliberately: `example.com:8080/status` would otherwise read
    /// as a scheme, and requiring `//` (or mailto:/tel:) keeps a bare
    /// `note:something` out of LaunchServices. `file:` is refused — a file URL
    /// that got this far names something that isn't on disk.
    nonisolated private static func systemSchemeURL(_ raw: String) -> URL? {
        guard let colon = raw.firstIndex(of: ":") else { return nil }
        let scheme = raw[..<colon].lowercased()
        let rest = raw[raw.index(after: colon)...]
        guard let first = scheme.first, first.isASCII, first.isLetter,
              scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-") }),
              scheme != "file"
        else { return nil }
        guard rest.hasPrefix("//") || scheme == "mailto" || scheme == "tel" else { return nil }
        return URL(string: raw)
    }

    /// True when a clicked URL must be confirmed before it reaches
    /// LaunchServices. Program output chooses the link (an OSC 8 target can
    /// differ from its visible text), so only web and mail links open on a
    /// click; `ssh:`, `smb:`, or an app's own scheme launch a handler the user
    /// never saw named.
    nonisolated static func requiresOpenConfirmation(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        return !["http", "https", "mailto"].contains(scheme)
    }
}

/// Decides whether a left-button gesture over the terminal is a text selection
/// that SwiftTerm should handle itself, even though the app inside has asked
/// for mouse reports. SwiftTerm never starts a selection while its
/// `allowMouseReporting` flag is on, which left no way to copy text out of
/// Codex or any other REPL that keeps reporting enabled between turns.
/// `TerminalViewController.handleTerminalMouseDown` applies the answer.
enum SelectionGesture {
    /// True when the gesture must bypass mouse reporting and select text.
    ///
    /// On the normal screen every click and drag already belongs to Cortland
    /// (`AgentAwareTerminalView.send` drops the reports before they reach the
    /// app), so a plain drag selects there. On the alternate screen a plain
    /// drag still goes to the TUI (vim, lazygit); holding Shift claims it for
    /// selection, the same escape hatch xterm, iTerm2, and Ghostty offer.
    nonisolated static func bypassesMouseReporting(shiftHeld: Bool, isAlternateScreen: Bool) -> Bool {
        shiftHeld || !isAlternateScreen
    }

    /// True when the scroll that just completed moved lines that were already
    /// in the buffer, which is when a selection anchored to buffer indices
    /// stops naming the text the user picked. Three scrolls do that: one that
    /// trimmed a full scrollback (every later index now names the next line
    /// down), one inside a scroll region (lines shift in place), and any on
    /// the alternate screen, which has no scrollback and recycles its rows
    /// on every scroll. A scroll that only appended to a scrollback with room
    /// left leaves every index valid. `linesTop` is not public, but a
    /// scroll-invariant read of row 0 fails exactly once it is nonzero.
    nonisolated static func scrollMovedExistingLines(in terminal: Terminal) -> Bool {
        if terminal.isCurrentBufferAlternate { return true }
        let buffer = terminal.buffer
        if buffer.scrollTop != 0 || buffer.scrollBottom != terminal.rows - 1 { return true }
        return terminal.getScrollInvariantLine(row: 0) == nil
    }
}

/// Maps the `scrollback_lines` config value onto what SwiftTerm accepts.
/// SwiftTerm preallocates one slot per line of history, so "unlimited" (any
/// negative value, documented as -1) becomes a large fixed cap instead.
enum TerminalScrollback {
    /// One million lines: the slot table costs 8 MB, and the lines themselves
    /// are only allocated as output arrives.
    nonisolated static let unlimitedCap = 1_000_000

    nonisolated static func lines(forConfigured value: Int) -> Int {
        value < 0 ? unlimitedCap : value
    }
}

private final class AgentAwareTerminalView: LocalProcessTerminalView {
    var onOutput: ((String) -> Void)?
    /// Carries the keystroke's bytes so the agent-state detector can tell a
    /// prompt-answering key (Enter, option digit) from arrows or typing.
    var onInput: ((ArraySlice<UInt8>) -> Void)?
    /// What runs the pane's program and takes its input.
    lazy var pty: any PtyBackend = LocalPty(view: self)

    /// Whether a mouse button is currently held, tracked from the press/release
    /// reports we forward. Lets `send` tell a hover (motion, no button) from a
    /// drag (motion with a button held) — the two are byte-identical otherwise.
    private var mouseButtonDown = false

    /// Set while a click that belongs to Cortland rather than to the app inside
    /// is in flight — the click that switched pane focus (its job was picking a
    /// pane, not picking whatever option sat under the pointer) and any
    /// ⌘+click (its job is opening a link or file). Their mouse reports must
    /// not reach the app. Armed from the click monitors, which run before the
    /// view sees the mouse-down, and disarmed by the gesture's release.
    private var suppressFocusClickReports = false

    /// Arms the gate for the in-flight click gesture.
    func suppressReportsForClickGesture() {
        suppressFocusClickReports = true
    }

    /// Force-clears the button-held latch. The latch is normally cleared by the
    /// release report passing through `send`, but a mouse-up that Cortland
    /// swallows (a click on a link) never produces one, so the physical mouse-up
    /// handler calls this directly. Otherwise the latch stays stuck `true` and
    /// later hover motion on the alternate screen is mis-forwarded as a drag.
    /// The focus-click gate is cleared here too: a focusing click over an app
    /// with mouse reporting off produces no release report to disarm it.
    func clearMouseButtonLatch() {
        mouseButtonDown = false
        suppressFocusClickReports = false
    }

    // MARK: - Selection outlives output, until the text under it moves

    /// SwiftTerm anchors a selection to raw buffer indices, and with mouse
    /// reporting off between gestures (see `handleTerminalMouseDown`) it no
    /// longer clears the selection on every feed. That keeps a selection
    /// alive while a REPL redraws in place, which is what makes copying from
    /// Codex work at all, but once existing lines move the same indices name
    /// other text: the highlight would creep down the screen and ⌘C would
    /// copy lines the user never selected. Only `Terminal.scroll` calls this
    /// delegate method (the wheel goes through a different one), so it is
    /// exactly the moment to check.
    override func scrolled(source terminal: Terminal, yDisp: Int) {
        keepPlace(in: terminal)
        super.scrolled(source: terminal, yDisp: yDisp)
        guard selectionActive, SelectionGesture.scrollMovedExistingLines(in: terminal) else { return }
        selectNone()
    }

    // MARK: - Scrolling

    /// `[behavior] scroll_on_output` and `scroll_on_keystroke`.
    var scrollsOnOutput = false
    var scrollsOnKeystroke = true

    /// The line at the top of the view while it's scrolled up, and its row.
    /// Lines keep their identity until they drop off the top, so this finds the
    /// text again when a full scrollback moves it up a row.
    private var place: (line: BufferLine, row: Int)?
    private var scrollback = ScrollbackRows()
    private var isTakingOutput = false

    /// Notes what the person is reading, before output that could move it.
    private func notePlace() {
        let terminal = getTerminal()
        // The normal screen's place waits for a full-screen program to end.
        if terminal.isCurrentBufferAlternate { return }
        scrollback.update(from: terminal)
        place = nil
        guard !isReplaying, scrollback.isScrolledUp(terminal) else { return }
        if scrollsOnOutput {
            scroll(toPosition: 1)
        } else {
            let row = terminal.buffer.yDisp
            place = scrollback.line(row, in: terminal).map { ($0, row) }
        }
    }

    /// SwiftTerm has just scrolled a line, which always takes the view to the
    /// bottom. Goes back to the place before anything is drawn.
    private func keepPlace(in terminal: Terminal) {
        if terminal.isCurrentBufferAlternate { return }
        scrollback.update(from: terminal)
        guard let (line, row) = place else { return }
        if scrollback.line(row, in: terminal) === line {
            terminal.buffer.yDisp = row
        } else if scrollback.line(row - 1, in: terminal) === line {
            place = (line, row - 1)
            terminal.buffer.yDisp = row - 1
        } else if row == 0, scrollback.dropped > 0, let oldest = scrollback.line(0, in: terminal) {
            // It was the oldest line, and is gone: on to the next.
            place = (oldest, 0)
            terminal.buffer.yDisp = 0
        } else {
            // The program cleared the scrollback.
            place = nil
        }
    }

    /// The view's row before the last scroll that output didn't cause.
    private var rowBeforeScroll: (row: Int, event: NSEvent?)?
    /// The view's row as of the last output, scroll or resize.
    private var lastRow = 0
    private var isSendingText = false

    /// Call when the view may have moved without scrolling, as in a resize.
    func noteRow() { lastRow = getTerminal().buffer.yDisp }

    /// The person scrolled, or something scrolled for them: find, a jump to a
    /// prompt, or SwiftTerm as it sends a key.
    override func scrolled(source: TerminalView, position: Double) {
        if isTakingOutput { return }
        let terminal = getTerminal()
        rowBeforeScroll = (lastRow, NSApp.currentEvent)
        // While a program holds back a frame (CSI 2026), the view shows a copy,
        // whose last row the screen may have passed.
        if position >= 1, !terminal.isCurrentBufferAlternate {
            scrollback.update(from: terminal)
            terminal.buffer.yDisp = scrollback.liveTop(of: terminal)
        }
        noteRow()
    }

    /// Input is on its way. SwiftTerm has already scrolled to the cursor if that
    /// was out of view.
    private func scrollForKeystroke() {
        let terminal = getTerminal()
        if terminal.isCurrentBufferAlternate { return }
        if scrollsOnKeystroke {
            scrollback.update(from: terminal)
            if scrollback.isScrolledUp(terminal) { scroll(toPosition: 1) }
        } else if let before = rowBeforeScroll,
                  isSendingText || (before.event != nil && before.event === NSApp.currentEvent) {
            scrollTo(row: before.row)
        }
        rowBeforeScroll = nil
    }

    /// Runs `send`, which sends text without a key event of its own. A scroll
    /// inside it is SwiftTerm's.
    func sendingText(_ send: () -> Void) {
        rowBeforeScroll = nil
        isSendingText = true
        defer { isSendingText = false }
        send()
    }

    override func paste(_ sender: Any) {
        sendingText { super.paste(sender) }
    }

    /// The live screen's top row, wherever the view is scrolled.
    var liveTop: Int {
        let terminal = getTerminal()
        if terminal.isCurrentBufferAlternate { return terminal.buffer.yDisp }
        scrollback.update(from: terminal)
        return scrollback.liveTop(of: terminal)
    }

    /// A row of the live screen, wherever the view is scrolled.
    func liveLine(row: Int) -> BufferLine? {
        let terminal = getTerminal()
        if terminal.isCurrentBufferAlternate { return terminal.getLine(row: row) }
        return scrollback.line(liveTop + row, in: terminal)
    }

    /// Bytes of a multibyte UTF-8 rune that arrived split across PTY reads,
    /// held until the rest shows up. SwiftTerm always gets the raw slice for
    /// display; this only affects the decoded `onOutput` detection stream.
    private var utf8Carry: [UInt8] = []

    // MARK: - Cursor style

    /// `[cursor]`'s style: shown until the program chooses one, and again once
    /// it resets it.
    var configuredCursorStyle = CursorStyle.blinkBlock {
        didSet {
            if !cursorStyleScanner.programChoseStyle { getTerminal().setCursorStyle(configuredCursorStyle) }
        }
    }
    private var cursorStyleScanner = CursorStyleScanner()

    override func dataReceived(slice: ArraySlice<UInt8>) {
        // The terminal display always receives the raw bytes, untouched. It
        // gets them in parts only to put the configured cursor back after a
        // reset, before what follows it.
        notePlace()
        isTakingOutput = true
        var rest = slice
        while let end = cursorStyleScanner.endOfNextReset(in: rest) {
            super.dataReceived(slice: rest[..<end])
            getTerminal().setCursorStyle(configuredCursorStyle)
            rest = rest[end...]
        }
        if !rest.isEmpty { super.dataReceived(slice: rest) }
        isTakingOutput = false
        // SwiftTerm marks what changed by its row on the live screen, which isn't
        // where a view that is scrolled up shows it.
        if place != nil { getTerminal().updateFullScreen() }
        noteRow()
        if sharedSize != nil { fitShared() }

        guard onOutput != nil else { return }
        utf8Carry.append(contentsOf: slice)
        let prefix = Self.completeUTF8PrefixCount(utf8Carry)
        // The whole buffer is a single still-incomplete rune — wait for more.
        guard prefix > 0 else { return }
        let chunk = String(decoding: utf8Carry[0..<prefix], as: UTF8.self)
        utf8Carry.removeFirst(prefix)
        onOutput?(chunk)
    }

    /// Number of leading bytes that form complete UTF-8 sequences, holding back
    /// only a trailing multibyte sequence whose continuation bytes haven't all
    /// arrived yet. Genuinely malformed bytes (no lead found) are not held back
    /// — they're emitted and decode to U+FFFD, matching prior behavior.
    private static func completeUTF8PrefixCount(_ bytes: [UInt8]) -> Int {
        guard !bytes.isEmpty else { return 0 }
        var i = bytes.count - 1
        let lowerBound = max(0, bytes.count - 3)
        while i >= lowerBound {
            let b = bytes[i]
            if b & 0x80 == 0 { return bytes.count }          // ASCII: complete to end
            if b & 0xC0 == 0xC0 {                            // multibyte lead byte
                let expected = b >= 0xF0 ? 4 : (b >= 0xE0 ? 3 : 2)
                return (bytes.count - i) >= expected ? bytes.count : i
            }
            i -= 1                                           // continuation byte: walk to its lead
        }
        return bytes.count
    }

    /// Up while the emulator itself sends something: the answer to a program's
    /// query, a focus or mouse report. Keys and pastes don't come through here.
    private var isEmulatorSending = false

    override func send(source: Terminal, data: ArraySlice<UInt8>) {
        // The program asked long ago, and has had its answer.
        if isReplaying { return }
        // The window that sizes the program answers it. An answer from here
        // too would come twice, and take the size over.
        if sharedSize != nil, MouseReportClassifier.buttonTransition(data) == .none { return }
        isEmulatorSending = true
        defer { isEmulatorSending = false }
        super.send(source: source, data: data)
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        // Not typed either, for an agent's state or unsent input.
        if (pty as? DaemonPty)?.ignoresInput == true { return }

        // Track button state from the press/release reports we forward, so we
        // can tell a hover from a drag below.
        let transition = MouseReportClassifier.buttonTransition(data)
        switch transition {
        case .press:   mouseButtonDown = true
        case .release: mouseButtonDown = false
        case .none:    break
        }

        // The click that switched pane focus: drop its press, drag motion, and
        // release so "click to activate this pane" can't double as "answer the
        // prompt in it". Keystrokes and focus in/out reports still pass.
        if suppressFocusClickReports {
            if transition == .release {
                suppressFocusClickReports = false
                return
            }
            if transition == .press || MouseReportClassifier.isMouseMotionReport(data) {
                return
            }
        }

        // Pointer motion belongs to Cortland — selection, scrollback, link
        // hover — not to inline apps, EXCEPT a real drag-select inside an
        // alternate-screen TUI (vim, lazygit). Claude Code runs on the
        // alternate screen yet keeps motion reporting (DECSET 1003) on for its
        // hover-to-expand effect; forwarding that hover motion makes it
        // re-render on every pixel of movement, which flickers the inline tool
        // rows and — via SwiftTerm's synchronized-output (CSI 2026) snapshot —
        // could wedge the display on a stale frame while the agent waits for
        // unseen input. A hover and a drag encode identically, so we split them
        // by tracked button state: drop motion unless a button is held on the
        // alternate screen. Clicks/releases always reach the app, so selection,
        // scrollback, prompt clicks, and link hover are untouched. Companion to
        // the scroll-wheel gate in 925c08b.
        if MouseReportClassifier.isMouseMotionReport(data) {
            let dragInAltScreen = mouseButtonDown && getTerminal().isCurrentBufferAlternate
            if !dragInAltScreen { return }
        }
        // Clicks on the NORMAL screen belong to Cortland too — the same
        // decision the scroll-wheel gate makes. Claude Code and other inline
        // REPLs keep mouse reporting on, so a click that was only meant to
        // land focus (or check which pane is active) silently picked whatever
        // prompt option sat under the pointer; answering is arrows + Enter.
        // Alternate-screen TUIs (vim, lazygit) keep full click support.
        if transition != .none, !getTerminal().isCurrentBufferAlternate {
            return
        }
        // Focus and mouse reports are emitted by the emulator itself when the
        // view is focused, clicked, or hovered, and so are its answers to a
        // program's queries: the user didn't type them, so
        // they must not count as "the user is working" (that flipped a finished
        // agent back to Working whenever its tab was activated).
        let outgoing = isEmulatorSending ? data : KittyKeyboardFix.normalizeShiftedPunctuation(data)
        if !isEmulatorSending, !MouseReportClassifier.isTerminalGeneratedReport(outgoing) {
            onInput?(outgoing)
        }
        if !isEmulatorSending { scrollForKeystroke() }
        pty.send(outgoing)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        // Dictation and the character palette come here without a key event.
        sendingText { insertTypedText(string, replacementRange: replacementRange) }
    }

    private func insertTypedText(_ string: Any, replacementRange: NSRange) {
        let flags = getTerminal().keyboardEnhancementFlags
        if !flags.isEmpty, !flags.contains(.reportAllKeys),
           let text = (string as? String) ?? (string as? NSAttributedString)?.string,
           !text.isEmpty,
           !text.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }) {
            // SwiftTerm's KittyKeyboardEncoder breaks out of the plain-text fast
            // path whenever `.reportAlternates` and Shift are active, even without
            // `.reportAllKeys`. Per the Kitty keyboard protocol, plain and
            // Shift-only text keys stay plain UTF-8 unless `.reportAllKeys` is on.
            unmarkText()
            send(txt: text)
            return
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    // MARK: - Replay

    /// Up from the start of reattaching to a running program until all its past
    /// output has been through the terminal. That output draws the screen and
    /// does nothing else.
    private(set) var isReplaying = false

    /// The size layout gave the view during the replay, which keeps its own.
    private var sizeAfterReplay: NSSize?
    /// The view shows a program with a size and history of its own, which a view
    /// that has not been laid out, at 1 row by 2 columns, would wreck.
    private var ignoresEmptySize = false

    func beginReplay() {
        isReplaying = true
        ignoresEmptySize = true
    }

    /// Empties the terminal for a program whose output is about to come again
    /// from the start. Call during a replay.
    func clearForReplay() {
        selectNone()
        utf8Carry = []
        // Out of any sequence the lost connection cut short, then a full reset.
        dataReceived(slice: ArraySlice("\u{18}\u{1B}c\u{1B}[?25h".utf8))
        place = nil
        scrollback = ScrollbackRows()
        noteRow()
    }

    /// It has been laid out: a size the program can be given.
    var hasRealSize: Bool { getTerminal().rows > 1 && frame.width >= 40 && frame.height >= 20 }

    /// Takes on the size the past output was written for.
    func prepareForReplay(cols: Int, rows: Int) {
        if getTerminal().cols == cols, getTerminal().rows == rows { return }
        getTerminal().resize(cols: cols, rows: rows)
        // The frame must agree, as SwiftTerm goes back to it. A point more, so
        // that rounding doesn't lose a cell.
        let frame = getOptimalFrameSize()
        super.setFrameSize(NSSize(width: frame.width + 1, height: frame.height + 1))
    }

    /// - Parameter attached: false when there was nothing to replay after all.
    func endReplay(attached: Bool) {
        guard isReplaying else { return }
        isReplaying = false
        ignoresEmptySize = attached
        if let size = sizeAfterReplay { setFrameSize(size) }
        sizeAfterReplay = nil
    }

    override func setFrameSize(_ newSize: NSSize) {
        if ignoresEmptySize, newSize.width < 40 || newSize.height < 20 { return }
        if isReplaying {
            sizeAfterReplay = newSize
        } else if sharedSize != nil {
            paneFrame.size = newSize
            fitShared()
            pty.resize(getWindowSize())
        } else {
            super.setFrameSize(newSize)
        }
    }

    // MARK: - A size another window set

    /// The terminal keeps this size, whatever the pane's: what the program
    /// draws is for it. The pane shows its top left, or down to the cursor.
    private(set) var sharedSize: (cols: Int, rows: Int)?
    /// What layout gave the view, which is larger or smaller meanwhile.
    private var paneFrame = NSRect.zero
    /// The bottom of the rows in sight and the pane's right edge changed.
    var onFit: ((_ bottom: CGFloat) -> Void)?

    /// Nil: the pane's own size again. Not during a replay.
    func share(_ size: (cols: Int, rows: Int)?) {
        if let size {
            if sharedSize == nil { paneFrame = frame }
            sharedSize = size
            fitShared()
        } else if sharedSize != nil {
            sharedSize = nil
            layer?.mask = nil
            super.setFrameOrigin(paneFrame.origin)
            setFrameSize(paneFrame.size)
        }
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        guard sharedSize != nil else { return super.setFrameOrigin(newOrigin) }
        paneFrame.origin = newOrigin
        fitShared()
    }

    /// The pane's own size, for the program once this window sizes it.
    override func getWindowSize() -> winsize {
        guard sharedSize != nil else { return super.getWindowSize() }
        let cell = cellSize
        return winsize(ws_row: UInt16(max(1, paneFrame.height / cell.height)),
                       ws_col: UInt16(max(2, (paneFrame.width - Self.scrollerWidth) / cell.width)),
                       ws_xpixel: UInt16(max(0, paneFrame.width)), ws_ypixel: UInt16(max(0, paneFrame.height)))
    }

    /// As SwiftTerm's own.
    private static var scrollerWidth: CGFloat { NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) }

    private var cellSize: NSSize {
        let (terminal, best) = (getTerminal(), getOptimalFrameSize())
        return NSSize(width: (best.width - Self.scrollerWidth) / CGFloat(terminal.cols), height: best.height / CGFloat(terminal.rows))
    }

    /// Call when the font has changed too.
    func fitShared() {
        guard let (cols, rows) = sharedSize else { return }
        let (cell, own, terminal) = (cellSize, getWindowSize(), getTerminal())
        // A point more, so that rounding doesn't lose a cell.
        let size = NSSize(width: cell.width * CGFloat(cols) + Self.scrollerWidth + 1, height: cell.height * CGFloat(rows) + 1)
        if frame.size != size || terminal.cols != cols || terminal.rows != rows { super.setFrameSize(size) }

        // A row is left free under them, for whose size it is.
        let shownRows = min(rows, max(1, Int(own.ws_row) - 1)), shownCols = min(cols, Int(own.ws_col))
        let above = min(max(0, terminal.getCursorLocation().y - shownRows + 1), rows - shownRows)
        let origin = NSPoint(x: paneFrame.minX, y: paneFrame.maxY - size.height + CGFloat(above) * cell.height)
        if frame.origin != origin { super.setFrameOrigin(origin) }

        let isCut = shownRows < rows || shownCols < cols
        let height = CGFloat(shownRows) * cell.height
        let shown = NSRect(x: 0, y: size.height - CGFloat(above) * cell.height - height,
                           width: shownCols < cols ? CGFloat(shownCols) * cell.width : size.width, height: height)
        if !isCut {
            layer?.mask = nil
        } else if layer?.mask?.frame != shown {
            let mask = CALayer()
            mask.backgroundColor = .black
            mask.frame = shown
            layer?.mask = mask
        }
        onFit?(paneFrame.maxY - height)
    }

    override func bell(source: Terminal) {
        if !isReplaying { super.bell(source: source) }
    }

    // MARK: - Dropped files and images

    /// A remote window's pane can't take what was dropped.
    var onRefusedDrop: (() -> Void)?

    /// Neither SwiftTerm nor NSView registers for dragged types, so without
    /// this a file dragged onto a pane only gets the not-allowed cursor.
    override init(frame: CGRect) {
        super.init(frame: frame)
        registerForDraggedTypes(Self.acceptedDragTypes)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes(Self.acceptedDragTypes)
    }

    /// `NSImage.imageTypes` is exactly what `NSImage(pasteboard:)` can read, so
    /// registering it keeps the accepted set and the decode path from drifting.
    /// PNG and TIFF are named too: they are the two the image drop relies on.
    private static var acceptedDragTypes: [NSPasteboard.PasteboardType] {
        [.fileURL, .png, .tiff] + NSImage.imageTypes.map(NSPasteboard.PasteboardType.init(rawValue:))
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.dragOperation(for: sender.draggingPasteboard)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.dragOperation(for: sender.draggingPasteboard)
    }

    private static func dragOperation(for pasteboard: NSPasteboard) -> NSDragOperation {
        if !fileURLs(on: pasteboard).isEmpty { return .copy }
        return pasteboard.canReadObject(forClasses: [NSImage.self]) ? .copy : []
    }

    /// Types the dropped paths into *this* pane's PTY, whichever pane holds
    /// keyboard focus, the way iTerm2 and Terminal.app do. Raw image data (an
    /// image dragged out of a browser has no file behind it) is written to the
    /// same temp store the Cmd+V image paste uses, and its path typed instead.
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        if RemoteWindow.current != nil {
            // Neither the file nor a copy of it is on the host.
            onRefusedDrop?()
            return false
        }

        let urls = Self.fileURLs(on: pasteboard)
        if !urls.isEmpty {
            sendingText { send(txt: TerminalDropPaths.typedText(for: urls.map(\.path))) }
            return true
        }

        guard let image = NSImage(pasteboard: pasteboard),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            return false
        }
        do {
            let url = try ImagePasteStore.store(png: png)
            sendingText { send(txt: TerminalDropPaths.typedText(for: [url.path])) }
            return true
        } catch {
            Log.debug("🖼️ Failed to write dropped image: \(error)", category: "terminal")
            return false
        }
    }

    /// File URLs only: a drag out of a browser also carries a `public.url`,
    /// and typing an http address as a path would be nonsense.
    private static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }
}

class TerminalViewController: NSViewController, LocalProcessTerminalViewDelegate {
    weak var delegate: TerminalViewControllerDelegate?
    private var terminalView: LocalProcessTerminalView!
    /// Owns link activation on the terminal view's behalf. The view holds it
    /// weakly (`terminalDelegate`), so the controller keeps it alive.
    private var linkDelegateProxy: TerminalLinkDelegateProxy?
    private var config: Config
    /// The four terminal inset constraints paired with their sign, kept so
    /// applyConfig can re-apply window.padding live instead of only at setup.
    private var paddingConstraints: [(constraint: NSLayoutConstraint, sign: CGFloat)] = []
    // nonisolated(unsafe) only so deinit's off-main branch can hand the timer
    // to the main queue for invalidation; every other access is MainActor.
    nonisolated(unsafe) private var cwdTimer: Timer?
    private var currentCWD: String = "~"
    private var isUpdatingCWD = false
    /// The (cwd, branch) last sent to `terminalDidUpdateTitle`, so a branch
    /// watcher burst that changes neither doesn't repost `.terminalCWDChanged`.
    private var lastNotifiedTitle: (directory: String, branch: String?)?

    // Consolidated git access: the single entry point for asking git a question
    // (repo root, branch), spawning through the shared ProcessRunner.
    private let gitService = GitService()
    // FSEvents-backed branch tracking for the pane title, so an in-place branch
    // switch or commit (which leaves the cwd unchanged) refreshes the title
    // without polling. Points at the current cwd's repository git directory,
    // filtered to HEAD, so working-tree writes never reach it.
    private let branchWatcher = RepositoryWatcher()
    private var watchedRepoRoot: String?
    private var watchedGitDir: String?

    // SwiftTerm tracks the exact child PID; scanning `ps` for "a child of
    // this app" breaks as soon as a second tab (or any transient child
    // process) exists.
    private var shellPID: pid_t {
        pty?.pid ?? 0
    }

    private var pty: (any PtyBackend)? {
        (terminalView as? AgentAwareTerminalView)?.pty
    }

    /// Ends the pane's shell and what runs in it. SwiftTerm never
    /// does this on dealloc — `LocalProcess`'s pending DispatchIO read keeps
    /// itself, the master fd, and the child alive — so every pane/tab close
    /// path must call this or the shell (and anything it runs, like a dev
    /// server holding a port) survives invisibly until app quit.
    func terminateProcess() {
        pty?.terminate()
    }

    /// Lets go of the pane's cortlandd session and leaves it running: the
    /// agent view's worker goes on headless.
    func detachProcess() {
        (pty as? DaemonPty)?.detach()
    }
    private var initialDirectory: String?
    private let paneID: UUID
    private let initialCommand: [String]?
    private let sandboxChoice: PaneSandboxChoice
    /// How what runs here is sandboxed; nil when it isn't.
    private(set) var sandbox: PaneLaunch.SandboxState? {
        didSet {
            Self.sandboxes[paneID] = sandbox
            if sandbox != oldValue { NotificationCenter.default.post(name: .paneSandboxChanged, object: self) }
        }
    }
    /// Each pane's, closed ones too: checks asked for before one closed still
    /// run in its sandbox.
    private(set) static var sandboxes: [UUID: PaneLaunch.SandboxState] = [:]
    /// What each pane's sandbox refused, as cortlandd says, headless workers' too.
    private(set) static var refusals: [UUID: Refusals] = [:]

    static func noteRefusals(_ refused: Refusals, paneID: UUID) {
        guard refused != refusals[paneID, default: Refusals()] else { return }
        refusals[paneID] = refused.hosts.isEmpty ? nil : refused
        NotificationCenter.default.post(name: .paneSandboxChanged, object: paneID)
    }

    // Reopening a running program.

    /// The cortlandd session to reopen, until that has worked or failed.
    private var sessionToReopen: SavedSession?
    /// The reopened session, while its agent's state is not known yet.
    private var recovering: SavedSession?
    /// A session that could not be reached. The next launch tries again.
    private var unreachableSession: SavedSession?
    /// The reopened session's program had ended before.
    private var sessionHadExited = false
    private var reopenedCommand = false
    /// Called instead of running something else here when the session can't be reopened.
    var onReopenFailed: (() -> Void)?
    /// cortlandd's id for what runs here, or may, if the connection was lost.
    private(set) var daemonSessionID: String?
    /// The pane's name when it started.
    private let initialName: String?
    /// Reopening the session leaves its headless worker headless (`DaemonPty.keepHeadless`).
    private let keepHeadless: Bool
    /// Reopening it takes it from the client that has it (`DaemonPty.takesOver`).
    private let takeOver: Bool
    private var lastOutputAt = Date()
    /// Where OSC 52 copies go.
    static var clipboard = NSPasteboard.general

    /// The agent-state machine (explicit OSC 666 reports, text heuristics,
    /// quiet-period done detection, blocked-state polling), extracted so its
    /// interacting state is testable. Wired to this pane in `viewDidLoad`.
    private let agentStateDetector = AgentStateDetector()
    /// The last state `agentStateDetector` delivered, so a change can be judged
    /// as a turn start (see `TurnSnapshotService.startsTurn`).
    private var lastAgentState: AgentState = .idle
    /// What cortlandd last said of the state while the pane was attaching (`takeDaemonState`).
    private var stateWhileAttaching: (state: AgentState?, changedAtMs: Int64, apply: () -> Void)?
    /// When the current turn asked for its turn snapshot; nil when the
    /// current turn took none.
    private(set) var turnSnapshotRequestedAt: Date?
    /// Buffered OSC 133/666 sequence extraction from the output stream.
    private var shellIntegrationParser = ShellIntegrationParser()
    private var pendingDetectionOutput = ""
    private var detectionFlushScheduled = false
    private var automationOutput = ""
    // Monotonic UTF-8 byte count of everything ever appended to
    // `automationOutput` over this shell's lifetime — the offset a `pane_read`
    // cursor encodes. `automationOutputDroppedBytes` tracks how many of those
    // leading bytes the rolling-buffer trim has since evicted, so the invariant
    // `dropped + automationOutput.utf8.count == total` holds; a `since` cursor
    // pointing before `dropped` can no longer be served as a delta.
    private var automationOutputTotalBytes = 0
    private var automationOutputDroppedBytes = 0

    private var findBar: TerminalFindBar?
    private var alternateScrollAccumulator: CGFloat = 0

    // Dev-server detection
    private var serverBannerDetector = ServerBannerDetector()
    private var detectedServerURL: URL?

    // The pane's one advisory bar (see showBanner): at most one showing at a time.
    private var bannerView: NSView?
    private var bannerDismissWork: DispatchWorkItem?

    // True once this pane has warned about a stale agent-status helper, so a hook
    // firing on every prompt doesn't re-raise the same banner all session.
    private var warnedStaleAgentStatusHelper = false

    // True once the shell has produced any output (prompt drawn). Gates
    // `sendOnShellReady` so a startup command waits for the prompt, not a timer.
    private var hasProducedOutput = false
    private var pendingStartupCommand: String?

    // Shell integration (OSC 7 + OSC 133) state
    private var hasShellIntegration = false
    private var promptMarkRows: [Int] = []
    private static let maxPromptMarks = 500

    // Per-command record capture (OSC 133 C..D windows), surfaced by
    // `cortland-ctl pane read --json` for agent-legible command history.
    private var commandRecorder = CommandRecorder()

    init(
        config: Config,
        initialDirectory: String? = nil,
        paneID: UUID = UUID(),
        command: [String]? = nil,
        sandbox: PaneSandboxChoice = PaneSandboxChoice(),
        session: SavedSession? = nil,
        name: String? = nil,
        keepHeadless: Bool = false,
        takeOver: Bool = false
    ) {
        initialName = name
        sandboxChoice = sandbox
        self.keepHeadless = keepHeadless
        self.takeOver = takeOver
        sessionToReopen = DaemonPty.link == nil ? nil : session
        self.config = config
        self.initialDirectory = initialDirectory
        self.paneID = paneID
        self.initialCommand = command?.isEmpty == false ? command : nil
        super.init(nibName: nil, bundle: nil)
        // Record an authoritative Session Recall ledger entry when Cortland
        // launches an agent (claude/codex): we know the cwd + branch first-hand
        // here, so the session list can later backfill logs that never recorded
        // a cwd. Fire-and-forget, background, and a no-op for non-agent commands.
        if let argv = self.initialCommand, RemoteWindow.current == nil {
            let cwd = initialDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
            SessionLaunchLedger.record(command: argv, cwd: cwd)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        self.view = NSView()
        self.view.wantsLayer = true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The detector already delivers state changes async on the main queue
        // and deduped, so the delegate is called directly here.
        agentStateDetector.onStateChange = { [weak self] state in
            guard let self else { return }
            let previous = self.lastAgentState
            self.lastAgentState = state
            let startsTurn = TurnSnapshotService.startsTurn(
                from: previous,
                to: state,
                hookAuthoritative: self.agentStateDetector.hasExplicitStatus
            )
            // Any turn start resets this, so a turn that took no snapshot never
            // inherits an earlier turn's.
            if state == .working, previous == .done || previous == .idle {
                self.turnSnapshotRequestedAt = startsTurn ? Date() : nil
                RiskBaselines.shared.takeUp(paneID: self.paneID)
            }
            if startsTurn {
                self.snapshotTurn(startedAt: self.turnSnapshotRequestedAt ?? Date(),
                                  isSessionStart: TurnSnapshotService.isSessionStart(from: previous))
            }
            self.delegate?.terminalDidDetectAgentState(self, state: state)
        }
        agentStateDetector.readVisibleScreen = { [weak self] in
            // Past output going by isn't what's on screen now.
            guard let self, !self.isReplaying else { return "" }
            return self.readVisibleScreenText(forPrompts: true)
        }
        // A change under the repo (commit, checkout, stage) can flip the branch
        // without moving the cwd, so refresh the title from FSEvents rather than
        // waiting for the next cwd change.
        branchWatcher.onChange = { [weak self] in
            self?.updateTitle()
        }
        setupTerminal()
        startConfiguredProcess()
        startCWDTracking()
        if RemoteWindow.current != nil {
            NotificationCenter.default.addObserver(self, selector: #selector(applySharedSize), name: .otherWindowsChanged, object: nil)
        }
        TerminalEventCoordinator.shared.register(self)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(fontZoomChanged),
            name: FontZoom.didChangeNotification,
            object: nil
        )
    }

    /// Saves this pane's working tree as the new turn's starting point, off
    /// the main thread. Failures are logged by the service and never reach
    /// agent state handling.
    private func snapshotTurn(startedAt: Date, isSessionStart: Bool) {
        guard RemoteWindow.current == nil else { return }
        let paneID = self.paneID
        let cwd = currentCWD
        TurnSnapshotService.queue.async {
            guard let snapshot = TurnSnapshotService.shared.snapshotTurn(paneID: paneID, workingDirectory: cwd, isSessionStart: isSessionStart)
            else { return }
            // What the risky change alarm compares the turn's end with.
            guard let baseline = RiskBaselines.shared.capture(paneID: paneID, workingDirectory: cwd, snapshot: snapshot) else { return }
            DispatchQueue.main.async { RiskCenter.shared.turnStarted(paneID: paneID, at: startedAt, baseline: baseline) }
        }
    }

    @objc private func fontZoomChanged() {
        terminalView.font = terminalFont(for: config)
        (terminalView as? AgentAwareTerminalView)?.fitShared()
    }

    /// The configured font with the app-wide zoom scale applied.
    func terminalFont(for config: Config) -> NSFont {
        let size = CGFloat(Double(config.font.size) * FontZoom.shared.scale)
        return NSFont(name: config.font.family, size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// A ⌘+click is Cortland's gesture — it opens a link in the browser or a
    /// file in the editor — so none of its mouse reports may reach the app in
    /// this terminal. `handleTerminalMouseUp` already swallows the release, but
    /// the press ran ahead of it and was forwarded: on the alternate screen
    /// (where Claude Code sits with mouse reporting on) the agent saw a plain
    /// click on the same link and opened it itself, so one ⌘+click landed two
    /// browser tabs. The xterm protocol has no bit for Command, so the app
    /// could not tell that click apart from an ordinary one.
    ///
    /// This also decides, before SwiftTerm sees the press, whether the gesture
    /// selects text or is reported to the app (see `SelectionGesture`).
    /// SwiftTerm's mouse handlers are not overridable, and its only switch
    /// between the two is `allowMouseReporting`, so the flag is set here for
    /// the whole gesture and stays put until the next press decides again.
    /// Leaving it off between gestures is deliberate: SwiftTerm clears the
    /// selection on every feed while the flag is on, which would wipe a
    /// selection the moment a live REPL redraws its spinner.
    ///
    /// Always returns the event: SwiftTerm still needs the mouse-down for
    /// selection, and the pane-activation monitor still needs to see it. Only
    /// the reports going upstream to the child process are gated.
    func handleTerminalMouseDown(_ event: NSEvent) -> NSEvent? {
        guard let window = view.window,
              event.window === window,
              let terminalView = terminalView,
              !terminalView.isHiddenOrHasHiddenAncestor else { return event }

        let pointInView = terminalView.convert(event.locationInWindow, from: nil)
        guard terminalView.bounds.contains(pointInView) else { return event }

        terminalView.allowMouseReporting = !SelectionGesture.bypassesMouseReporting(
            shiftHeld: event.modifierFlags.contains(.shift),
            isAlternateScreen: terminalView.getTerminal().isCurrentBufferAlternate
        )

        if event.modifierFlags.contains(.command) {
            (terminalView as? AgentAwareTerminalView)?.suppressReportsForClickGesture()
        }
        return event
    }

    /// Owns link/file activation over the terminal. ⌘+click opens file paths
    /// in the built-in editor and URLs in the external browser. When the release
    /// lands on a link/file the event is swallowed so SwiftTerm's own handler
    /// can't ALSO open it — that handler opens links in the *external* browser
    /// (NSWorkspace.open) and fired even on stray clicks that SwiftTerm
    /// resolved to a URL, which is what made links open seemingly on hover.
    ///
    /// `wasDrag` is threaded in from `TerminalEventCoordinator` (a drag is a
    /// selection, never a link click). Returns nil to swallow the release, or the
    /// event to let SwiftTerm handle it. Self-filters to releases over this pane.
    func handleTerminalMouseUp(_ event: NSEvent, wasDrag: Bool) -> NSEvent? {
        guard let window = view.window,
              event.window === window,
              let terminalView = terminalView,
              // Hidden tabs share window coordinates with the visible one;
              // without this, an invisible terminal swallows the click.
              !terminalView.isHiddenOrHasHiddenAncestor else { return event }

        // The physical button is now up, so clear the held-button latch directly.
        // When we swallow this release below (a click on a link), SwiftTerm never
        // forwards a release report to clear it via `send`, which would otherwise
        // leave the latch stuck and mis-forward later hover motion as a drag (M9).
        (terminalView as? AgentAwareTerminalView)?.clearMouseButtonLatch()

        let pointInView = terminalView.convert(event.locationInWindow, from: nil)
        guard terminalView.bounds.contains(pointInView) else { return event }

        // A drag is a selection — let SwiftTerm finish it normally.
        guard !wasDrag else { return event }

        let terminal = terminalView.getTerminal()
        guard terminal.cols > 0, terminal.rows > 0 else { return event }

        let cellWidth = max(1, terminalView.bounds.width / CGFloat(terminal.cols))
        let cellHeight = max(1, terminalView.bounds.height / CGFloat(terminal.rows))
        let col = min(terminal.cols - 1, max(0, Int(pointInView.x / cellWidth)))
        let row = min(terminal.rows - 1, max(0, Int((terminalView.bounds.height - pointInView.y) / cellHeight)))

        let hasCommand = event.modifierFlags.contains(.command)

        // With links off, a ⌘+click is still kept from the app inside, which
        // could open the link itself.
        guard config.behavior.allowHyperlinks else { return hasCommand ? nil : event }

        if hasCommand, handleCommandClick(col: col, row: row) {
            return nil
        }
        if let target = linkTargetUnderClick(col: col, row: row) {
            // Only a deliberate ⌘+click opens anything.
            if hasCommand {
                activate(target)
                return nil
            }
            // A plain click is swallowed over a URL so the link can never open on
            // its own, but passes through over a file path: path-like text is
            // everywhere in a TUI, and its clicks belong to the app inside.
            if case .url = target { return nil }
            return event
        }
        // Not on a link/file: let SwiftTerm handle the click normally.
        return event
    }

    private func linkTargetUnderClick(col: Int, row: Int) -> TerminalLinkTarget? {
        // Ask SwiftTerm for the link at this cell: it spans wrapped rows (so a
        // path or URL broken across lines is returned whole, not just the clicked
        // fragment) and understands OSC 8 hyperlinks.
        guard let candidate = terminalView.getTerminal().link(
            at: .screen(Position(col: col, row: row)),
            mode: .explicitAndImplicit
        ), !candidate.isEmpty else { return nil }

        return linkTarget(for: candidate)
    }

    /// Every link activation in a terminal pane funnels through here: the
    /// ⌘+click handler above, and SwiftTerm's own opener via
    /// `TerminalLinkDelegateProxy`. Nothing else may act on a clicked string —
    /// SwiftTerm's default handler passes raw terminal text to `NSWorkspace`,
    /// which answers a schemeless path with -50 and a Finder alert.
    func activateLink(_ raw: String) {
        guard config.behavior.allowHyperlinks, let target = linkTarget(for: raw) else { return }
        activate(target)
    }

    /// The terminal view passes this on once it has handled it itself.
    /// Pressing ⌘ is what makes it look for links under the pointer.
    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        if !config.behavior.allowHyperlinks { stopLinkHover() }
    }

    /// Ends SwiftTerm's ⌘-hover: the underline and the address it shows. It has
    /// no setting that turns them off, but the pointer leaving does it.
    private func stopLinkHover() {
        terminalView.mouseExited(with: NSEvent())
    }

    private func linkTarget(for raw: String) -> TerminalLinkTarget? {
        TerminalLinkNormalizer.target(
            for: raw,
            relativeTo: currentCWD,
            fileExists: { RemoteWindow.current == nil && Self.isOpenableFile($0) }
        )
    }

    private func activate(_ target: TerminalLinkTarget) {
        switch target {
        case .file(let path, let line):
            delegate?.terminalRequestsOpenFile(self, path: path, line: line)
        case .url(let url):
            delegate?.terminalRequestsOpenURL(self, url: url)
        }
    }

    nonisolated private static func isOpenableFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return exists && !isDirectory.boolValue
    }

    /// SwiftTerm's scrollWheel only ever scrolls the scrollback buffer, which
    /// breaks full-screen (alternate-buffer) apps:
    ///  - alternate-screen apps WITH mouse reporting want the wheel as xterm
    ///    button 4/5 so they can scroll their own viewport;
    ///  - alternate-screen apps WITHOUT mouse reporting (vim, less) have no
    ///    scrollback, so wheel events should become arrow keys.
    /// On the NORMAL screen we always scroll our own scrollback — even when the
    /// app (e.g. Claude Code) keeps mouse reporting on for clicks — so scrolling
    /// over an inline prompt can't silently pick an option. Plain shells fall
    /// through to normal scrollback scrolling too. Dispatched from
    /// `TerminalEventCoordinator`; self-filters to scrolls over this pane.
    func handleScrollWheelEvent(_ event: NSEvent) -> NSEvent? {
        guard let window = view.window,
              event.window === window,
              let terminalView = terminalView,
              // Hidden tabs share window coordinates with the visible one;
              // without this, an invisible terminal handles the scroll.
              !terminalView.isHiddenOrHasHiddenAncestor else { return event }

        let terminal = terminalView.getTerminal()
        let reportsMouse = terminal.mouseMode != .off
        // Only hijack the wheel for full-screen (alternate-buffer) apps. Claude
        // Code and other normal-screen REPLs keep mouse reporting on to catch
        // clicks, so forwarding the wheel to them turns a scroll over an inline
        // prompt into a silent selection. On the normal screen the wheel scrolls
        // our own scrollback instead — which IS the app's output — matching
        // Ghostty/iTerm/xterm.
        guard terminal.isCurrentBufferAlternate else { return event }

        // Only handle events over this terminal's view.
        let pointInView = terminalView.convert(event.locationInWindow, from: nil)
        guard terminalView.bounds.contains(pointInView) else { return event }

        let lines: Int
        if event.hasPreciseScrollingDeltas {
            // Trackpad: accumulate pixel deltas into whole cell rows.
            let cellHeight = max(1, terminalView.bounds.height / CGFloat(max(1, terminal.rows)))
            alternateScrollAccumulator += event.scrollingDeltaY
            let wholeLines = Int(alternateScrollAccumulator / cellHeight)
            guard wholeLines != 0 else { return nil }
            alternateScrollAccumulator -= CGFloat(wholeLines) * cellHeight
            lines = wholeLines
        } else {
            guard event.deltaY != 0 else { return nil }
            lines = Int(event.deltaY.rounded(.awayFromZero))
        }

        let scrollingUp = lines > 0
        let count = min(10, abs(lines))

        if reportsMouse {
            // Send wheel events at the hovered cell (xterm buttons 4/5).
            let col = min(terminal.cols - 1, max(0, Int(pointInView.x / max(1, terminalView.bounds.width / CGFloat(max(1, terminal.cols))))))
            let cellHeight = max(1, terminalView.bounds.height / CGFloat(max(1, terminal.rows)))
            let row = min(terminal.rows - 1, max(0, Int((terminalView.bounds.height - pointInView.y) / cellHeight)))
            let buttonFlags = terminal.encodeButton(
                button: scrollingUp ? 4 : 5,
                release: false,
                shift: event.modifierFlags.contains(.shift),
                meta: event.modifierFlags.contains(.option),
                control: event.modifierFlags.contains(.control)
            )
            for _ in 0..<count {
                terminal.sendEvent(buttonFlags: buttonFlags, x: col, y: row)
            }
        } else {
            // Alternate screen without mouse reporting: arrow keys.
            let sequence = terminal.applicationCursor
                ? (scrollingUp ? "\u{1B}OA" : "\u{1B}OB")
                : (scrollingUp ? "\u{1B}[A" : "\u{1B}[B")
            terminalView.send(txt: String(repeating: sequence, count: count))
        }
        return nil
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // Resume CWD polling for a tab that was hidden (no-op once shell
        // integration is detected — OSC 7 then pushes the cwd and the timer
        // stays off for good). Gate on the process still running rather than a
        // bare shellPID: SwiftTerm never clears shellPid after exit, so without
        // this a hide/show would restart a 1Hz poll against a dead PID.
        if !hasShellIntegration, cwdTimer == nil, isProcessRunning {
            startCWDTracking()
        }
        // Focus terminal after view appears
        focusTerminal()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        // A hidden tab's title/branch doesn't need live updates, so stop the 1Hz
        // CWD poll while it's offscreen. (Blocked-state polling is intentionally
        // left running: it's what surfaces a background un-hooked agent's
        // permission prompt as a dock bounce while you're looking elsewhere.)
        cwdTimer?.invalidate()
        cwdTimer = nil
    }

    private func setupTerminal() {
        let font = terminalFont(for: config)

        Log.debug("🔤 Terminal font: \(font.fontName) size: \(font.pointSize)", category: "terminal")

        let agentAwareTerminalView = AgentAwareTerminalView(frame: view.bounds)
        agentAwareTerminalView.onOutput = { [weak self] output in
            if self?.isReplaying == true {
                self?.appendReplay(output)
                return
            }
            DispatchQueue.main.async {
                self?.lastOutputAt = Date()
                self?.appendAutomationOutput(output)
                self?.queueAgentDetection(output)
            }
        }
        agentAwareTerminalView.onInput = { [weak self] data in
            let bytes = [UInt8](data)
            // Read now, not on the hop: the flag is up only during the send.
            let programmatic = self?.isProgrammaticSend ?? false
            if Thread.isMainThread {
                if !programmatic { self?.hidePointerWhileTyping() }
                self?.handleTerminalInput(bytes[...], programmatic: programmatic)
            } else {
                DispatchQueue.main.async {
                    self?.handleTerminalInput(bytes[...], programmatic: programmatic)
                }
            }
        }
        agentAwareTerminalView.onRefusedDrop = { [weak self] in self?.setNotice(RemoteWindow.noImagesText) }
        terminalView = agentAwareTerminalView
        terminalView.translatesAutoresizingMaskIntoConstraints = false
        terminalView.font = font
        terminalView.useBrightColors = config.font.boldIsBright
        agentAwareTerminalView.configuredCursorStyle = config.cursor.style
        agentAwareTerminalView.scrollsOnOutput = config.behavior.scrollOnOutput
        agentAwareTerminalView.scrollsOnKeystroke = config.behavior.scrollOnKeystroke

        // Keep the first 16 ANSI colors themed, but leave 256-color indexes on
        // the standard xterm cube so CLI theme pickers render selected colors faithfully.
        terminalView.terminal.ansi256PaletteStrategy = .xterm
        // SwiftTerm creates the terminal with its own 500-line default; the
        // configured history was never handed over until now.
        terminalView.terminal.changeScrollback(TerminalScrollback.lines(forConfigured: config.behavior.scrollbackLines))
        // OSC 52 copies from the program inside the pane; SwiftTerm parses the
        // sequence but never reaches the pasteboard on macOS (see ClipboardEscape).
        ClipboardEscape.install(on: terminalView.terminal, pasteboard: Self.clipboard) { [weak self] in
            guard let self else { return false }
            return config.behavior.clipboardWrite && !isReplaying
        }
        applyThemeColors()

        // Apply background based on blur configuration
        terminalView.wantsLayer = true
        applyTerminalAppearance(config)

        // Set delegate to receive process events
        terminalView.processDelegate = self

        // Take the view's own TerminalViewDelegate slot so link activation can't
        // fall through to SwiftTerm's NSWorkspace default (see the proxy).
        let linkProxy = TerminalLinkDelegateProxy(view: terminalView) { [weak self] link in
            self?.activateLink(link)
        }
        linkProxy.onSizeChanged = { [weak self, weak agentAwareTerminalView] in
            guard let view = agentAwareTerminalView else { return }
            view.noteRow()
            view.pty.resize(view.getWindowSize())
            self?.reopenOnHostIfSized()
        }
        agentAwareTerminalView.onFit = { [weak self] in self?.showSizeBadge(under: $0) }
        linkProxy.onBell = { [weak self] in
            if self?.config.behavior.audibleBell == true { AudibleBell.ring() }
        }
        terminalView.terminalDelegate = linkProxy
        linkDelegateProxy = linkProxy

        view.addSubview(terminalView)

        // Apply padding from config. Keep the constraints (with their edge sign)
        // so applyConfig can update the inset when window.padding changes.
        let padding = CGFloat(config.window.padding)
        let top = terminalView.topAnchor.constraint(equalTo: view.topAnchor, constant: padding)
        let leading = terminalView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: padding)
        let trailing = terminalView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -padding)
        let bottom = terminalView.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -padding)
        paddingConstraints = [(top, 1), (leading, 1), (trailing, -1), (bottom, -1)]
        NSLayoutConstraint.activate([top, leading, trailing, bottom])
    }

    /// Re-applies `window.padding` to the terminal inset constraints.
    private func applyPadding(_ config: Config) {
        let padding = CGFloat(config.window.padding)
        for entry in paddingConstraints {
            entry.constraint.constant = entry.sign * padding
        }
    }

    static var workerLaunchScript: String { PaneLaunch.workerLaunchScript }

    static func codexApprovalReviewer(command: [String], flags: [String]) -> String? {
        PaneLaunch.codexApprovalReviewer(command: command, flags: flags)
    }

    private func startConfiguredProcess() {
        if let link = DaemonPty.link, link.remote != nil { return startOnHost(through: link) }
        let homeDirectory = FileManager.default.homeDirectoryForCurrentUser.path
        let baseEnv = Terminal.getEnvironmentVariables()
        let extraEnv = TestProcess.isRunning ? TestProcess.shellEnvironment : []
        let shell = PaneLaunch.configuredShell(
            program: config.shell.program,
            arguments: config.shell.args,
            loginShell: getShell(),
            home: homeDirectory,
            log: { Log.error($0, category: "terminal") }
        )
        let sandboxConfig = config.sandbox ?? SandboxConfig()
        let sandboxRequest = sandboxChoice.sandboxed ?? sandboxConfig.enabled ? PaneLaunch.SandboxRequest(
            config: sandboxConfig, allowNetwork: sandboxChoice.allowNetwork,
            daemonSocketPath: DaemonPty.launcher?.socketPath ?? "", within: sandboxChoice.within,
            extraReadOnly: sandboxChoice.extraReadOnly
        ) : nil
        let plan = PaneLaunch.build(PaneLaunch.Request(
            paneID: paneID.uuidString.lowercased(),
            shell: shell.path,
            shellArguments: shell.arguments,
            shellIntegration: config.shell.integration,
            startDirectory: initialDirectory,
            homeDirectory: homeDirectory,
            command: initialCommand,
            baseEnvironment: baseEnv,
            extraEnvironment: extraEnv,
            socketPath: Self.socketPath,
            termProgramVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
            approvalMode: AgentApprovalState.mode,
            approvalModeFilePath: AgentApprovalState.modeFileURL.path,
            shimDirectoryPath: ShellIntegration.shimDirectoryURL.path,
            sandbox: sandboxRequest
        ))

        let startDirectory = plan.workingDirectory
        currentCWD = startDirectory

        startProgram(PtyProgram(
            executable: plan.executable,
            args: plan.args,
            environment: plan.environment,
            execName: plan.execName,
            currentDirectory: startDirectory,
            command: initialCommand,
            sessionID: paneID.uuidString.lowercased(),
            name: initialName,
            sandbox: plan.sandbox,
            sandboxMeta: plan.sandboxMeta
        ))

        // Publish the initial title/CWD once the process is up. If OSC 7 already
        // reported a real directory within this window (fast shell integration),
        // it owns currentCWD now — don't stomp it back to the start directory.
        // The title publish itself stays unconditional: this is the only
        // initialization path, since the OSC 7 handler only publishes on a cwd
        // *change* and the shell usually starts right where the pane did.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            if !self.hasShellIntegration {
                self.currentCWD = startDirectory
            }
            self.updateTitle()
        }
    }

    /// Runs the pane's program in cortlandd when that's switched on and works,
    /// else in this process. A sandboxed one only in cortlandd.
    private func startProgram(_ program: PtyProgram) {
        guard let view = terminalView as? AgentAwareTerminalView else { return }
        sandbox = sessionToReopen == nil ? program.sandbox : sandboxChoice.running
        if let launcher = DaemonPty.launcher {
            let pty = DaemonPty(
                launcher: launcher,
                onOutput: { [weak view] in view?.dataReceived(slice: $0) },
                onExit: { [weak self] code in
                    if code != nil { self?.daemonSessionID = nil }  // else it may still be there
                    self?.programDidExit(code: code)
                },
                onFailure: { [weak self, weak view] reason, input in
                    guard let view else { return }
                    if program.sandbox != nil {
                        self?.unreachableSession = self?.sessionToReopen
                        let onReopenFailed = self?.sessionToReopen == nil ? nil : self?.onReopenFailed
                        self?.abandonReopening()
                        if let onReopenFailed { return onReopenFailed() }
                        self?.refuseUnsandboxed(program, reason: reason)
                        return
                    }
                    Log.error("cortlandd: \(reason); running the pane in the app", category: "terminal")
                    let wasReopening = self?.sessionToReopen != nil
                    self?.unreachableSession = self?.sessionToReopen
                    self?.abandonReopening()
                    if wasReopening, let onReopenFailed = self?.onReopenFailed { return onReopenFailed() }
                    view.pty = LocalPty(view: view)
                    view.pty.start(program, size: view.getWindowSize())
                    // What was typed for a program that isn't here must not run in a shell.
                    if !input.isEmpty, !wasReopening { view.pty.send(input[...]) }
                }
            )
            pty.onStart = { [weak self] id in
                guard let self else { return }
                daemonSessionID = id
                NotificationCenter.default.post(name: .terminalSessionStarted, object: self)
            }
            pty.keepHeadless = keepHeadless
            pty.takesOver = takeOver
            view.pty = pty
            if let session = sessionToReopen {
                reopen(session, in: pty, view: view) { [weak self] reason in
                    Log.info("cortlandd: \(reason); starting a shell", category: "terminal")
                    self?.abandonReopening()
                    if let onReopenFailed = self?.onReopenFailed { return onReopenFailed() }
                    self?.startProgram(program)
                }
                return
            }
        } else if program.sandbox != nil {
            return refuseUnsandboxed(program, reason: "it is turned off")
        }
        view.pty.start(program, size: view.getWindowSize())
    }

    // MARK: - On a remote window's host

    /// Reattaches once the pane has a size to send.
    private var hostReopening: (() -> Void)?

    /// Starts the pane's program on the window's host, or takes up the one
    /// there. A failure leaves the pane empty: nothing runs on this Mac.
    private func startOnHost(through link: DaemonLink) {
        guard let view = terminalView as? AgentAwareTerminalView else { return }
        currentCWD = initialDirectory ?? "~"
        let pty = hostPty(through: link, in: view)
        guard let session = sessionToReopen else {
            pty.start(onHost: HostProgram(paneID: paneID.uuidString.lowercased(), name: initialName, command: initialCommand,
                                          directory: initialDirectory, sandbox: sandboxChoice),
                      size: view.getWindowSize())
            return
        }
        sandbox = sandboxChoice.running
        updateTitle()
        takeUp(session, in: pty, view: view, through: link)
    }

    /// Attaches to the host's `session` once the pane has a size to send.
    private func takeUp(_ session: SavedSession, in pty: DaemonPty, view: AgentAwareTerminalView, through link: DaemonLink) {
        // At the pane's own size, until the host says that another window sizes it.
        view.share(nil)
        sizeBadge.isHidden = true
        hostReopening = { [weak self, weak pty, weak view] in
            guard let self, let pty, let view else { return }
            reopen(session, in: pty, view: view, size: view.getWindowSize()) { [weak self] in
                self?.hostRefused($0, through: link)
            }
        }
        reopenOnHostIfSized()
    }

    /// A new connection to the host for the pane, in place of any it had.
    private func hostPty(through link: DaemonLink, in view: AgentAwareTerminalView) -> DaemonPty {
        let pty = DaemonPty(
            link: link,
            onOutput: { [weak view] in view?.dataReceived(slice: $0) },
            onExit: { [weak self] code in
                if code != nil { self?.daemonSessionID = nil }
                self?.programDidExit(code: code)
            },
            onFailure: { [weak self] reason, _ in self?.hostRefused(reason, through: link) }
        )
        pty.onAway = { [weak self] in self?.hostWentAway() }
        pty.onStart = { [weak self, weak pty] id in
            guard let self else { return }
            daemonSessionID = id
            if !hasShellIntegration, let directory = pty?.startedIn { currentCWD = directory }
            updateTitle()
            if pty?.startedSandboxed == true { readSandbox(of: id, through: link) }
            NotificationCenter.default.post(name: .terminalSessionStarted, object: self)
        }
        pty.keepHeadless = keepHeadless
        // One left by a connection that dropped counts as attached.
        pty.takesOver = true
        (view.pty as? DaemonPty)?.detach()
        view.pty = pty
        return pty
    }

    // MARK: - Another window's size

    /// Whose size the terminal has, when it's another window's.
    let sizeBadge = TerminalSizeBadge()

    private var sharedSize: OtherWindows.Size? {
        savedSession.flatMap { RemoteWindow.current?.others.sizes[$0.id] }
    }

    /// Takes on the size that another window gave the session, or goes back to
    /// the pane's own. While the host is away, the last screen stays as it is.
    @objc private func applySharedSize() {
        guard let view = terminalView as? AgentAwareTerminalView, !view.isReplaying, hostReopening == nil, !isAway else { return }
        let size = sharedSize
        if size == nil { sizeBadge.isHidden = true }
        view.share(size.map { ($0.cols, $0.rows) })
    }

    private func showSizeBadge(under bottom: CGFloat) {
        guard let sharedSize else { return }
        if sizeBadge.superview == nil { view.addSubview(sizeBadge, positioned: .above, relativeTo: terminalView) }
        sizeBadge.show(sharedSize.badge, under: bottom, width: view.bounds.width)
    }

    // MARK: - While the host is away

    /// The pane was here when its host went away: it's taken up again, not reopened.
    private var isReturning = false
    /// The session ended while the host was away.
    private var endedWhileAway = false

    /// The pane keeps its last screen, and its agent's state, until the window
    /// has its host again (`hostReturned`).
    private func hostWentAway() {
        (terminalView as? AgentAwareTerminalView)?.endReplay(attached: true)
        sizeBadge.isHidden = true
        agentStateDetector.pause()
        pendingDetectionOutput = ""
        pendingStartupCommand = nil
        askHostAgain()
    }

    /// Only this pane may have lost its connection. When the window has too,
    /// it brings the pane back itself.
    private func askHostAgain() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, isAway, RemoteWindow.current?.isConnected == true, let link = DaemonPty.link else { return }
            DaemonConnection.ask(.list, through: link) { [weak self] answer in
                guard let self, isAway, RemoteWindow.current?.isConnected == true else { return }
                if case .sessionList(let list)? = answer { hostReturned(list) } else { askHostAgain() }
            }
        }
    }

    /// The host can't be reached for what runs here, or may run here.
    private var isAway: Bool { (pty as? DaemonPty)?.isAway == true }

    /// The host is back, with these sessions: takes up the pane's again.
    func hostReturned(_ list: SessionList) {
        guard isAway, let link = DaemonPty.link, let view = terminalView as? AgentAwareTerminalView else { return }
        let known = savedSession
        // Without one, the host never said whether it started the program.
        guard let found = list.sessions.first(where: {
            known.map(\.id) == $0.sessionId
                || (known == nil && $0.meta?["paneId"]?.stringValue?.lowercased() == paneID.uuidString.lowercased())
        }) else { return endedMeanwhile(started: known != nil) }
        if known == nil { sandbox = PaneLaunch.SandboxState(meta: found.meta ?? [:]) }
        isReturning = true
        let pty = hostPty(through: link, in: view)
        pty.returns = true
        takeUp(known ?? SavedSession(id: found.sessionId, command: startedWithCommand ? true : nil),
               in: pty, view: view, through: link)
    }

    /// The host no longer has the session, so the last screen is all there is.
    private func endedMeanwhile(started: Bool) {
        isReturning = false
        abandonReopening()
        daemonSessionID = nil
        (pty as? DaemonPty)?.detach()
        (terminalView as? AgentAwareTerminalView)?.dataReceived(slice: ArraySlice(
            (started ? Self.endedAwayText : "This pane didn't start: the connection was lost.\r\n").utf8))
        programDidExit(code: nil)
    }

    static let endedAwayText = "\r\n[This session ended while the window was disconnected]\r\n"

    /// Before the past output comes again: none of what it says is there twice.
    private func forgetOutput() {
        (terminalView as? AgentAwareTerminalView)?.clearForReplay()
        automationOutput = ""
        automationOutputTotalBytes = 0
        automationOutputDroppedBytes = 0
        hostGeneration = Self.newGeneration()
        promptMarkRows = []
        commandRecorder = CommandRecorder()
        shellIntegrationParser = ShellIntegrationParser()
    }

    /// The next turn of the main queue, as layout may go on to size it again.
    private func reopenOnHostIfSized() {
        guard hostReopening != nil, (terminalView as? AgentAwareTerminalView)?.hasRealSize == true else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let reopen = hostReopening else { return }
            hostReopening = nil
            reopen()
        }
    }

    private func hostRefused(_ reason: String, through link: DaemonLink) {
        Log.error("cortlandd on the host: \(reason)", category: "terminal")
        if isReturning { return endedMeanwhile(started: true) }
        let wasReopening = sessionToReopen != nil
        abandonReopening()
        if wasReopening, let onReopenFailed { return onReopenFailed() }
        (terminalView as? AgentAwareTerminalView)?.dataReceived(slice: ArraySlice("This pane didn't start: \(reason)\r\n".utf8))
        programDidExit(code: 127)
    }

    /// How the host sandboxed a program it started.
    private func readSandbox(of session: String, through link: DaemonLink) {
        DaemonConnection.ask(.list, through: link) { [weak self] answer in
            guard case .sessionList(let list)? = answer,
                  let info = list.sessions.first(where: { $0.sessionId == session }) else { return }
            self?.sandbox = PaneLaunch.SandboxState(meta: info.meta ?? [:])
        }
    }

    /// A program was running in the shell as the pane was reopened, until its
    /// next prompt.
    private var hostWasBusy = false

    /// The pane stays, saying why nothing runs in it: run in this process, its
    /// program would have no cortlandd to say that it's sandboxed.
    private func refuseUnsandboxed(_ program: PtyProgram, reason: String) {
        Log.error("cortlandd: \(reason); a sandboxed pane wasn't started", category: "terminal")
        sandbox = program.sandbox
        // Later, as the pane may still be loading.
        DispatchQueue.main.async { [weak self] in
            guard let self, let view = terminalView as? AgentAwareTerminalView else { return }
            view.dataReceived(slice: ArraySlice(("This pane didn't start: sandboxed panes run only in cortlandd, "
                + "Cortland's background service, which isn't available (\(reason)).\r\n").utf8))
            programDidExit(code: 127)
        }
    }

    // MARK: - Reopening a running program

    /// The program's past output is still to come, or coming.
    var isReplaying: Bool {
        (terminalView as? AgentAwareTerminalView)?.isReplaying == true
    }

    private func reopen(_ session: SavedSession, in pty: DaemonPty, view: AgentAwareTerminalView, size: winsize? = nil,
                        unavailable: @escaping (String) -> Void) {
        view.beginReplay()
        // Read where the cursor is at that moment; the parser only gets to read
        // them once a whole piece of output is on the screen.
        view.getTerminal().registerOscHandler(code: 133) { [weak self] in self?.handleReplayedCommandMark($0) }
        reopenedCommand = session.command == true
        // A pane that was here has its agent's state, from the host.
        if !isReturning || daemonSessionID == nil { recovering = session }

        pty.onAttach = { [weak self, weak view, weak pty] size, exited in
            self?.sessionToReopen = nil
            self?.daemonSessionID = session.id
            self?.isNewHere = self?.isReturning == false
            if self?.isReturning == true {
                self?.isReturning = false
                self?.endedWhileAway = exited
                self?.forgetOutput()
            } else {
                self?.sessionHadExited = exited
            }
            self?.hostWasBusy = pty?.attachedBusy == true
            view?.prepareForReplay(cols: size.cols, rows: size.rows)
            let heard = self?.stateWhileAttaching
            self?.stateWhileAttaching = nil
            if let daemonState = pty?.attachedAgentState {
                if let self, !self.keepHeadless, RemoteWindow.current == nil {
                    RiskCenter.shared.turnGoesOn(paneID: self.paneID, baseline: daemonState.turn?["baseline"])
                }
                if daemonState.hasUnsentInput == true {
                    self?.recoverUnsentInput()
                }
                if let parsed = AgentState(rawValue: daemonState.state),
                   daemonState.hookAuthoritative || parsed != .idle {
                    self?.recovering = nil
                    self?.agentStateDetector.recover(parsed, hookAuthoritative: daemonState.hookAuthoritative,
                                                     gated: daemonState.gated == true)
                    self?.lastAgentState = parsed
                    if parsed != .idle {
                        self?.delegate?.terminalDidRecoverAgentState(self!, state: parsed)
                    }
                }
            }
            if let heard {
                let was = pty?.attachedAgentState
                let isNewer = was.map { heard.changedAtMs > $0.changedAtMs
                    || (heard.changedAtMs == $0.changedAtMs && heard.state?.rawValue == $0.state) } ?? true
                if isNewer { heard.apply() }
            }
        }
        pty.onReplayDone = { [weak self] in self?.replayDidFinish() }
        pty.onUnavailable = unavailable
        pty.attach(to: session.id, size: size)
    }

    /// The session it took up wasn't in this pane before.
    private var isNewHere = false

    private func abandonReopening() {
        sessionToReopen = nil
        recovering = nil
        stateWhileAttaching = nil
        reopenedCommand = false
        (terminalView as? AgentAwareTerminalView)?.endReplay(attached: false)
    }

    /// Past output, already on the screen: kept for reading, and otherwise only
    /// passed through what would misread the live output to come without it.
    private func appendReplay(_ output: String) {
        bufferOutput(output)
        _ = shellIntegrationParser.consumeCommandMarks(from: output)
        _ = shellIntegrationParser.consumeAgentStatuses(from: output)
        _ = serverBannerDetector.detectServerURL(in: output)
    }

    private func handleReplayedCommandMark(_ data: ArraySlice<UInt8>) {
        guard isReplaying else { return }
        markShellIntegrationDetected()
        let fields = String(decoding: data, as: UTF8.self).split(separator: ";", maxSplits: 1)
        switch fields.first {
        case "A":
            notePromptMark()
        case "C":
            commandRecorder.commandStarted(
                command: ShellIntegrationParser.decodeCommandParameter(fields.dropFirst().first.map(String.init)),
                promptRow: promptMarkRows.last, at: nil
            )
        case "D":
            commandRecorder.commandForgotten()
        default:
            break
        }
    }

    private func replayDidFinish() {
        (terminalView as? AgentAwareTerminalView)?.endReplay(attached: true)
        applySharedSize()
        if isNewHere { NotificationCenter.default.post(name: .terminalSessionReopened, object: self) }
        updateTitle()
        if !automationOutput.isEmpty { flushStartupCommand() }
        lastOutputAt = Date()
        recoverAgentState(by: Date() + 3)
    }

    /// Works out the agent's state from the screen once the program has redrawn
    /// it: hooks reported to nobody while the app was gone.
    private func recoverAgentState(by deadline: Date) {
        guard let recovering else { return }
        guard Date() >= deadline || Date().timeIntervalSince(lastOutputAt) >= 0.5 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.recoverAgentState(by: deadline)
            }
            return
        }
        // At a shell's prompt, the screen only shows what an agent left there.
        let shown = startedWithCommand || hasForegroundProgram
            ? AgentStateDetector.state(onScreen: readVisibleScreenText()) : nil
        finishRecovery(as: shown ?? (recovering.agentState == AgentState.working.rawValue ? .done : .idle))
    }

    /// Takes on the agent's state without alerts. Nil: as it was saved.
    private func finishRecovery(as state: AgentState? = nil) {
        guard let saved = recovering else { return }
        recovering = nil
        let state = state ?? saved.agentState.flatMap(AgentState.init) ?? .idle
        agentStateDetector.recover(state, hookAuthoritative: saved.hooks == true
            && (state != .idle || startedWithCommand || hasForegroundProgram))
        lastAgentState = state
        if state != .idle { delegate?.terminalDidRecoverAgentState(self, state: state) }
    }

    /// What the next launch needs to reopen what runs here in cortlandd.
    var savedSession: SavedSession? {
        if let saved = recovering ?? unreachableSession { return saved }
        guard let daemonSessionID else { return nil }
        let state = agentStateDetector.state
        return SavedSession(id: daemonSessionID, command: startedWithCommand ? true : nil,
                            agentState: state == .idle ? nil : state.rawValue,
                            hooks: agentStateDetector.hasExplicitStatus ? true : nil)
    }

    static var socketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/cortland/cortland.sock").path
    }

    // Returns the shell associated with the current account
    private func getShell() -> String {
        let bufsize = sysconf(_SC_GETPW_R_SIZE_MAX)
        guard bufsize != -1 else {
            return "/bin/bash"
        }
        let buffer = UnsafeMutablePointer<Int8>.allocate(capacity: bufsize)
        defer {
            buffer.deallocate()
        }
        var pwd = passwd()
        // getpwuid_r writes the address of `pwd` (or NULL when there's no entry)
        // into `result`; it must not be a heap allocation we own — the old
        // `.allocate(capacity: 1)` here was never freed.
        var result: UnsafeMutablePointer<passwd>?

        if getpwuid_r(getuid(), &pwd, buffer, bufsize, &result) != 0 || result == nil {
            return "/bin/bash"
        }
        return String(cString: pwd.pw_shell)
    }

    private func startCWDTracking() {
        cwdTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateCWD() }
        }
    }

    private func updateCWD() {
        guard shellPID > 0 else { return }
        guard !isUpdatingCWD else { return }

        isUpdatingCWD = true
        let pid = shellPID
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let cwd = CWDDetector.getCWD(for: pid)

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.isUpdatingCWD = false

                // Only refresh the title (which spawns git for the branch)
                // when the directory actually changed.
                if let cwd = cwd, cwd != self.currentCWD {
                    self.currentCWD = cwd
                    self.updateTitle()
                }
            }
        }
    }

    private func updateTitle() {
        // Read the main-actor cwd once here and pass it into the background
        // git lookup, rather than touching `currentCWD` from the off-main closure.
        let cwd = currentCWD
        if RemoteWindow.current != nil {
            // The folder is on the host, so no git here. The window keeps its title.
            if cwd != "~", lastNotifiedTitle?.directory != cwd {
                lastNotifiedTitle = (cwd, nil)
                delegate?.terminalDidUpdateTitle(self, directory: cwd, branch: nil)
            }
            return
        }
        let cwdURL = URL(fileURLWithPath: cwd)
        let basename = cwdURL.lastPathComponent.isEmpty ? "~" : cwdURL.lastPathComponent

        DispatchQueue.global(qos: .background).async { [weak self] in
            guard let self = self else { return }
            // Single git entry point: resolve the repo root, then read the
            // branch. A nil root means the cwd isn't in a repository, so the
            // title shows just the directory (no bogus "(unknown)").
            let repositoryRoot = self.gitService.repositoryRoot(from: cwd)
            let branch = repositoryRoot.flatMap { try? self.gitService.currentBranch(repositoryRoot: $0) }
            let gitDir = repositoryRoot.flatMap { GitStatusModel.gitDirectory(forRoot: $0) }

            // GitService reports a detached HEAD already parenthesized as
            // "(sha)"; unwrap it so neither the window title nor the tab title
            // (both add their own parens) ends up double-wrapped as "((sha))".
            let label = Self.titleBranchLabel(branch)

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                // Lookups for several cwds can be in flight at once (a fast `cd`
                // sequence), and the background queue is concurrent, so they can
                // finish out of order. Drop any result whose cwd is no longer the
                // current one: applying it would leave a stale title and — worse,
                // since nothing re-polls until the cwd changes again — a branch
                // watcher permanently attached to the previous repo.
                guard cwd == self.currentCWD else { return }

                // Update window title
                if let label = label, !label.isEmpty {
                    self.view.window?.title = "\(basename) (\(label)) - Cortland"
                } else {
                    self.view.window?.title = "\(basename) - Cortland"
                }

                // Point the FSEvents watcher at the current repo so an in-place
                // branch change refreshes the title without polling.
                self.updateBranchWatch(repositoryRoot: repositoryRoot, gitDir: gitDir)

                // Notify delegate for tab title updates, only on a real change:
                // the branch watcher calls this on every file-change burst, and
                // each notification ends in a main-thread `git rev-parse`.
                guard let delegate = self.delegate else { return }
                if let last = self.lastNotifiedTitle, last == (cwd, label) { return }
                self.lastNotifiedTitle = (cwd, label)
                delegate.terminalDidUpdateTitle(self, directory: cwd, branch: label)
            }
        }
    }

    /// Normalizes `GitService.currentBranch` output for display in a title that
    /// wraps it in parens: a detached HEAD arrives as "(sha)", so strip the
    /// paired parens to avoid "((sha))". Real branch names never arrive already
    /// parenthesized.
    nonisolated private static func titleBranchLabel(_ branch: String?) -> String? {
        guard let branch = branch else { return nil }
        if branch.hasPrefix("("), branch.hasSuffix(")"), branch.count >= 2 {
            return String(branch.dropFirst().dropLast())
        }
        return branch
    }

    /// (Re)targets the branch watcher when the pane's repository changes. A no-op
    /// when the root and git dir are unchanged so an FSEvents-driven `updateTitle`
    /// doesn't tear down and rebuild the very stream that triggered it. With a
    /// `gitDir` it watches only that directory's HEAD; without one, the root.
    private func updateBranchWatch(repositoryRoot: String?, gitDir: String?) {
        guard repositoryRoot != watchedRepoRoot || gitDir != watchedGitDir else { return }
        watchedRepoRoot = repositoryRoot
        watchedGitDir = gitDir
        if repositoryRoot != nil, let gitDir {
            branchWatcher.start(paths: [gitDir], filter: { GitWatchFilter.isBranchEvent($0, gitDir: gitDir) })
        } else if let repositoryRoot {
            branchWatcher.start(root: repositoryRoot)
        } else {
            branchWatcher.stop()
        }
    }

    private func handleProcessTerminated() {
        cwdTimer?.invalidate()
        cwdTimer = nil
        if startedWithCommand {
            // A directly launched worker has no parent shell to return to.
            // Keep the finished pane actionable for waiters and the dashboard.
            agentStateDetector.markWorkerFinished()
        } else {
            agentStateDetector.reset()
        }
    }

    // MARK: - LocalProcessTerminalViewDelegate Methods

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        // Terminal has been resized - SwiftTerm handles this automatically
    }

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        // Don't update the window title - we use tab titles instead
        // The window title stays as "Cortland"
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        // OSC 7 command received - update current directory
        // The directory comes as a file:// URL, convert to path
        guard let directory = directory else { return }

        let newCWD: String
        if let url = URL(string: directory), url.scheme == "file" {
            newCWD = url.path
        } else if directory.hasPrefix("file://") {
            // Shell integration emits the path unencoded; URL parsing fails
            // for paths with spaces, so strip the scheme and host manually.
            let afterScheme = directory.dropFirst("file://".count)
            if let firstSlash = afterScheme.firstIndex(of: "/") {
                newCWD = String(afterScheme[firstSlash...])
            } else {
                return
            }
        } else {
            newCWD = directory
        }

        // The shell is reporting its own directory — polling is redundant.
        markShellIntegrationDetected()

        if newCWD != currentCWD {
            currentCWD = newCWD
            if !isReplaying { updateTitle() }
        }
    }

    /// Once the shell proves it has integration (OSC 7 or OSC 133), stop
    /// the CWD polling timer — updates now arrive for free.
    private func markShellIntegrationDetected() {
        guard !hasShellIntegration else { return }
        hasShellIntegration = true
        cwdTimer?.invalidate()
        cwdTimer = nil
    }

    func processTerminated(source: TerminalView, exitCode waitStatus: Int32?) {
        // SwiftTerm passes waitpid's raw status (exit 3 arrives as 768). Decode
        // it as Linux does: the exit code, or -1 when a signal ended it.
        programDidExit(code: waitStatus.map { $0 & 0x7f == 0 ? ($0 >> 8) & 0xff : -1 })
    }

    private func programDidExit(code exitCode: Int32?) {
        (terminalView as? AgentAwareTerminalView)?.endReplay(attached: true)
        if endedWhileAway {
            endedWhileAway = false
            (terminalView as? AgentAwareTerminalView)?.dataReceived(slice: ArraySlice(Self.endedAwayText.utf8))
        }
        if sessionHadExited, exitCode != nil {
            // Nothing happened just now.
            cwdTimer?.invalidate()
            cwdTimer = nil
            finishRecovery(as: startedWithCommand || recovering?.agentState == AgentState.working.rawValue ? .done : .idle)
        } else {
            finishRecovery()
            handleProcessTerminated()
        }
        // A worker's lead hears that its program ended (WorkerDesk).
        NotificationCenter.default.post(
            name: .terminalProcessDidExit, object: self,
            userInfo: exitCode.map { ["exitCode": Int($0)] }
        )
        if let exitCode = exitCode {
            Log.debug("Shell process terminated with exit code: \(exitCode)", category: "terminal")
        } else {
            Log.debug("Shell process vanished unexpectedly", category: "terminal")
        }
    }

    private func queueAgentDetection(_ output: String) {
        if isAway { return }
        // Coalesce high-throughput output into ~10Hz detection passes so the
        // regex scanning doesn't run once per output chunk.
        pendingDetectionOutput += output

        // Under an output flood (>16KB inside one 100ms window) the buffer used
        // to be suffix()-trimmed, dropping its prefix unseen — and any OSC
        // 133/666 mark in that prefix with it (missed command records, missed
        // agent-state transitions). Flush through detection early instead:
        // memory stays just as bounded and the mark consumers see every byte.
        // Any already-scheduled flush finds an empty buffer and no-ops.
        if pendingDetectionOutput.utf8.count > 16_000 {
            let chunk = pendingDetectionOutput
            pendingDetectionOutput = ""
            detectAgentState(from: chunk)
            return
        }

        guard !detectionFlushScheduled else { return }
        detectionFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self else { return }
            self.detectionFlushScheduled = false
            let chunk = self.pendingDetectionOutput
            self.pendingDetectionOutput = ""
            guard !chunk.isEmpty else { return }
            self.detectAgentState(from: chunk)
        }
    }

    /// Queues `text` to be sent once the shell has produced its first output
    /// (i.e. the prompt is drawn). Replaces fixed-delay guesses for commands that
    /// must wait for shell startup. If output already arrived, sends immediately.
    func sendOnShellReady(_ text: String) {
        if hasProducedOutput {
            send(text: text + "\n")
        } else {
            pendingStartupCommand = text
        }
    }

    private func appendAutomationOutput(_ output: String) {
        bufferOutput(output)

        // First output means the shell is up and has drawn its prompt — flush any
        // command queued via sendOnShellReady().
        flushStartupCommand()

        if !outputMatchers.isEmpty {
            feedOutputMatchers(strippedChunk: TerminalText.stripANSIEscapes(output))
        }
    }

    private func flushStartupCommand() {
        hasProducedOutput = true
        if let pending = pendingStartupCommand {
            pendingStartupCommand = nil
            send(text: pending + "\n")
        }
    }

    private func bufferOutput(_ output: String) {
        let bytesBefore = automationOutput.utf8.count
        TerminalText.appendBounded(output, to: &automationOutput, cap: 64_000)
        // Advance the monotonic cursor by what we appended, and fold whatever
        // the bounded-append trimmed off the front into the evicted-bytes total
        // so `dropped + automationOutput.utf8.count == total` stays invariant.
        let appended = output.utf8.count
        automationOutputTotalBytes += appended
        automationOutputDroppedBytes += bytesBefore + appended - automationOutput.utf8.count

        // While a command is running (between OSC 133 C and D), accumulate its
        // output for the command-record history. ANSI is stripped at finalize.
        //
        // The alternate screen is read here, at processing time, rather than
        // when the bytes arrived: this runs on the main queue one dispatch after
        // the PTY read, and the flag flips mid-stream when the TUI switches
        // buffers. So the on/off boundary is only accurate to a chunk — a chunk
        // that both leaves the alt screen and prints a summary is captured
        // whole, one that prints and then enters it is dropped whole. That's the
        // right trade: the alternative is re-scanning every chunk for the
        // enter/leave escapes to split it, at real cost, to salvage bytes that
        // sit either side of a redraw frame.
        commandRecorder.appendOutput(
            output, onAlternateScreen: terminalView.getTerminal().isCurrentBufferAlternate)
    }

    private func detectAgentState(from output: String) {
        for mark in shellIntegrationParser.consumeCommandMarks(from: output) {
            handleCommandMark(kind: mark.kind, parameter: mark.parameter)
        }
        detectDevServer(in: output)

        // An explicit OSC 666 report (even an unknown token) supersedes the
        // text heuristics for this chunk.
        let statuses = shellIntegrationParser.consumeAgentStatuses(from: output)
        if !statuses.isEmpty {
            for status in statuses {
                applyAgentStatusReport(token: status)
            }
            return
        }
        if recovering != nil { return }

        agentStateDetector.processHeuristics(chunk: output)
    }

    // MARK: - Cmd+click file opening

    private static let filePathTokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "((?:~|\\.{1,2})?/?[A-Za-z0-9_@+.\\-]+(?:/[A-Za-z0-9_@+.\\-]+)*)(?::(\\d+))?"
    )

    /// Cmd+click: if the clicked cell sits on a file path (optionally with
    /// `:line`), open it in the built-in editor. Returns true when handled.
    private func handleCommandClick(col: Int, row: Int) -> Bool {
        guard let line = terminalView.getTerminal().getLine(row: row) else { return false }
        let text = line.translateToString(trimRight: true)
        guard !text.isEmpty else { return false }

        guard let regex = Self.filePathTokenRegex else { return false }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))

        for match in matches {
            // The clicked column must fall inside this token.
            guard match.range.location <= col, col < match.range.location + match.range.length else { continue }

            let candidate = nsText.substring(with: match.range(at: 1))
            var lineNumber: Int?
            if match.range(at: 2).location != NSNotFound {
                lineNumber = Int(nsText.substring(with: match.range(at: 2)))
            }

            // Require something path-like, not a bare word.
            guard candidate.contains("/") || candidate.contains(".") else { continue }

            guard let resolved = resolveFilePath(candidate) else { continue }
            delegate?.terminalRequestsOpenFile(self, path: resolved, line: lineNumber)
            return true
        }
        return false
    }

    private func resolveFilePath(_ candidate: String) -> String? {
        guard RemoteWindow.current == nil else { return nil }
        let expanded: String
        if candidate.hasPrefix("~") {
            expanded = NSString(string: candidate).expandingTildeInPath
        } else if candidate.hasPrefix("/") {
            expanded = candidate
        } else {
            expanded = URL(fileURLWithPath: currentCWD).appendingPathComponent(candidate).path
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    // MARK: - Dev-server detection

    private func detectDevServer(in output: String) {
        // The host's localhost isn't this Mac's.
        guard RemoteWindow.current == nil else { return }
        guard let serverURL = serverBannerDetector.detectServerURL(in: output) else { return }
        showServerBanner(for: serverURL)
    }

    private func showServerBanner(for url: URL) {
        detectedServerURL = url
        let host = url.host ?? "localhost"
        let port = url.port.map { ":\($0)" } ?? ""
        showBanner(title: "Open \(host)\(port) in browser", action: #selector(serverBannerOpenClicked))
    }

    // MARK: - Pane advisory banner

    /// The pane's advisory bar: a small non-modal strip at the top of the
    /// terminal with one primary action and a ✕, auto-dismissing after 20s. It
    /// is the app's lightest way to tell the user something about *this* pane —
    /// the dev-server offer uses it, and so does the stale-helper warning below.
    /// One at a time: a second call replaces whatever is showing.
    ///
    /// `action` nil makes the title itself the dismiss button, for a banner that
    /// only has something to say.
    private func showBanner(title: String, action: Selector?) {
        hideBanner()

        let banner = NSView()
        banner.wantsLayer = true
        banner.layer?.backgroundColor = Theme.shared.palette.surface0.cgColor
        banner.layer?.cornerRadius = 6
        banner.layer?.borderWidth = 1
        banner.layer?.borderColor = Theme.shared.palette.surface1.cgColor
        banner.translatesAutoresizingMaskIntoConstraints = false

        let titleButton = NSButton(
            title: title,
            target: self,
            action: action ?? #selector(bannerDismissClicked)
        )
        titleButton.bezelStyle = .inline
        titleButton.isBordered = false
        titleButton.contentTintColor = action == nil ? AppTheme.mutedText : AppTheme.accent
        titleButton.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        titleButton.translatesAutoresizingMaskIntoConstraints = false

        let closeButton = NSButton(
            title: "✕",
            target: self,
            action: #selector(bannerDismissClicked)
        )
        closeButton.bezelStyle = .inline
        closeButton.isBordered = false
        closeButton.contentTintColor = AppTheme.mutedText
        closeButton.font = NSFont.systemFont(ofSize: 11)
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        banner.addSubview(titleButton)
        banner.addSubview(closeButton)
        view.addSubview(banner)

        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            banner.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            banner.heightAnchor.constraint(equalToConstant: 30),

            titleButton.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 10),
            titleButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),

            closeButton.leadingAnchor.constraint(equalTo: titleButton.trailingAnchor, constant: 8),
            closeButton.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -8),
            closeButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor)
        ])

        bannerView = banner

        let dismissWork = DispatchWorkItem { [weak self] in
            self?.hideBanner()
        }
        bannerDismissWork = dismissWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: dismissWork)
    }

    /// Also forgets the notice it may have shown (it auto-dismisses, or
    /// another banner replaces it), so `setNotice` can show it again.
    private func hideBanner() {
        noticeText = nil
        bannerDismissWork?.cancel()
        bannerDismissWork = nil
        bannerView?.removeFromSuperview()
        bannerView = nil
    }

    @objc private func serverBannerOpenClicked() {
        if let url = detectedServerURL {
            delegate?.terminalRequestsOpenURL(self, url: url)
        }
        hideBanner()
    }

    @objc private func bannerDismissClicked() {
        hideBanner()
    }

    // MARK: - Stale agent-status helper

    /// A status hook running against this pane reported over an older wire
    /// protocol than this build speaks: its `cortland-agent-status` binary
    /// predates part of the contract, so some of what it reports (or fails to)
    /// is going nowhere — silently, because a hook must never disrupt the agent.
    ///
    /// Said once per pane, not once per report: the hook fires on every prompt,
    /// tool call, and stop.
    func noteStaleAgentStatusHelper(reportedVersion: Int) {
        guard !warnedStaleAgentStatusHelper else { return }
        warnedStaleAgentStatusHelper = true

        Log.error(
            "Pane \(paneID.uuidString): agent-status hook reported wire protocol "
                + "v\(reportedVersion), but this build speaks v\(AgentStatusReport.protocolVersion). "
                + "The installed cortland-agent-status is stale — relaunch Cortland to refresh "
                + "~/.local/bin, or re-run scripts/install-agent-status-hooks.",
            category: "ipc"
        )
        // Not "reinstall from Preferences → Agents": that installer dedups hooks
        // by binary name, so it leaves an existing ~/.local/bin hook entry (and
        // its stale binary) exactly where it is. Relaunching runs the self-heal,
        // and the installer script rebuilds the binary in place; both fix the
        // hook where it already points. The log line names the versions.
        showBanner(title: "Agent status helper is out of date — relaunch Cortland or re-run the installer", action: nil)
    }

    // MARK: - Shell integration (OSC 133 command marks)

    private func handleCommandMark(kind: String, parameter: String?) {
        markShellIntegrationDetected()

        switch kind {
        case "A":
            hostWasBusy = false
            notePromptMark()
        case "C":
            // Command started — clear the previous command's status and begin
            // capturing a new record. The shell integration carries the command
            // line base64-encoded in the C parameter (`133;C;<base64>`).
            commandRecorder.commandStarted(
                command: ShellIntegrationParser.decodeCommandParameter(parameter),
                promptRow: promptMarkRows.last
            )
            delegate?.terminalDidUpdateCommandStatus(self, status: nil)
        case "D":
            let exitCode = parameter.flatMap { Int($0) } ?? 0
            let status = commandRecorder.commandFinished(exitCode: exitCode)
            delegate?.terminalDidUpdateCommandStatus(self, status: status)
            // The foreground command exited and the shell is back at its
            // prompt — whatever agent was running here (Ctrl+C'd, quit, or
            // crashed) is gone, so drop the tab from the agents panel.
            agentStateDetector.reset()
        default:
            break
        }
    }

    /// Remembers where a prompt was drawn, for jump-to-prompt navigation.
    private func notePromptMark() {
        guard let row = absoluteCursorRow() else { return }
        promptMarkRows.append(row)
        if promptMarkRows.count > Self.maxPromptMarks {
            promptMarkRows.removeFirst(promptMarkRows.count - Self.maxPromptMarks)
        }
    }

    /// The most recently finished commands (oldest first), capped to `limit`
    /// when given. Surfaced over IPC for `cortland-ctl pane read --json`.
    func recentCommandRecords(limit: Int? = nil) -> [TerminalCommandRecord] {
        commandRecorder.recentRecords(limit: limit)
    }

    /// The cursor's absolute row in the scrollback buffer.
    private func absoluteCursorRow() -> Int? {
        guard let view = terminalView as? AgentAwareTerminalView else { return nil }
        return view.liveTop + view.getTerminal().buffer.y
    }

    /// Scrolls so the most recent prompt above the current view lands at the top.
    func scrollToPreviousPrompt() {
        let currentTop = terminalView.getTerminal().buffer.yDisp
        guard let target = promptMarkRows.last(where: { $0 < currentTop }) else {
            terminalView.scrollUp(lines: terminalView.getTerminal().rows)
            return
        }
        terminalView.scrollUp(lines: currentTop - target)
    }

    /// Scrolls so the next prompt below the current view lands at the top.
    func scrollToNextPrompt() {
        let currentTop = terminalView.getTerminal().buffer.yDisp
        guard let target = promptMarkRows.first(where: { $0 > currentTop }) else {
            terminalView.scrollDown(lines: terminalView.getTerminal().rows)
            return
        }
        terminalView.scrollDown(lines: target - currentTop)
    }

    /// Called synchronously on the main thread when the person types or clears
    /// unsent input, before bytes are sent to the PTY, so `cortlandd` can mirror
    /// today's exact typing rules (excluding programmatic sends, focus, and mouse).
    /// `mayAddText`: the keys may have brought text in.
    var onTypingStateChanged: ((_ hasUnsentInput: Bool, _ typed: Bool, _ mayAddText: Bool) -> Void)?

    func handleTerminalInput(_ bytes: ArraySlice<UInt8>, programmatic: Bool) {
        agentStateDetector.handleUserInput(bytes: bytes)
        // Text Cortland typed itself (send(text:), send(key:)) isn't the
        // person typing.
        if programmatic {
            // But its Enter sends what they typed, and its Ctrl+C clears it.
            if bytes.count == 1, let key = bytes.first, key == 0x0D || key == 0x03 {
                let wasUnsent = hasUnsentInput
                typedInput.clear()
                if wasUnsent { onTypingStateChanged?(false, false, false) }
            }
            return
        }
        lastKeyAt = Date()
        typedInput.handle(bytes)
        onTypingStateChanged?(hasUnsentInput, true, TypedInput.mayAddText(bytes))
    }

    // MARK: - Messages from other panes

    /// Up while `send(text:)` / `send(key:)` hands bytes to the terminal
    /// view, which reports them through `onInput` synchronously; those bytes
    /// don't count as the person typing. A flag, not a count, so a send the
    /// view filters out (a focus or mouse report) can't leave one behind.
    private var isProgrammaticSend = false

    private func sendProgrammatically(_ text: String) {
        isProgrammaticSend = true
        defer { isProgrammaticSend = false }
        (terminalView as? AgentAwareTerminalView)?.sendingText { terminalView.send(txt: text) }
    }

    static var hidePointer: () -> Void = { NSCursor.setHiddenUntilMouseMoves(true) }

    /// `[behavior] mouse_autohide`. Called for input Cortland didn't send, which
    /// can also be a paste or a drop: only a key typed here counts, and one
    /// with ⌘ is a shortcut.
    private func hidePointerWhileTyping() {
        guard config.behavior.mouseAutohide, isTerminalFocused,
              let event = NSApp.currentEvent, event.type == .keyDown, event.window === view.window,
              !event.modifierFlags.contains(.command) else { return }
        Self.hidePointer()
    }

    /// When the person last pressed a key in this pane.
    private(set) var lastKeyAt: Date?

    /// Marks this pane as starting with an unknown draft reported by `cortlandd`
    /// across a reopen, so typing and backspacing or programmatic sends cannot
    /// clear it; only Enter, Ctrl+C, Ctrl+U, or Esc clears it.
    func recoverUnsentInput() {
        typedInput.markUnknown()
    }

    /// The person typed or pasted something here and hasn't sent it (Enter),
    /// or cleared it (Ctrl+C, Ctrl+U, Esc, or deleting it). A message from another pane waits
    /// meanwhile, or it would be glued onto their text and sent with it.
    var hasUnsentInput: Bool { !typedInput.isEmpty }

    private var typedInput = TypedInput()

    /// The person is typing here: a key in the last moment, or unsent input.
    var isBeingTypedIn: Bool {
        hasUnsentInput || lastKeyAt.map { Date().timeIntervalSince($0) < 1.5 } ?? false
    }

    /// A question is on screen with no hook to say so; mail and check
    /// failures wait (`AgentStateDetector.isAskingWithoutHook`).
    var isAskingWithoutHook: Bool { agentStateDetector.isAskingWithoutHook }

    /// The pane's program is still running (a worker's command, or the shell).
    var isProcessRunning: Bool {
        pty?.isRunning == true
    }

    /// The pane was started to run a command rather than a shell.
    var startedWithCommand: Bool {
        initialCommand != nil || reopenedCommand
    }

    /// Something other than the shell holds the terminal's foreground, such
    /// as an agent CLI started from the prompt.
    var hasForegroundProgram: Bool {
        guard let pty else { return false }
        if RemoteWindow.current != nil { return hostWasBusy || isCommandRunning || agentStateDetector.state != .idle }
        let group = pty.foregroundGroup
        return group > 0 && group != pty.pid
    }

    /// The pane's program runs in cortlandd.
    var runsInDaemon: Bool {
        pty is DaemonPty && isProcessRunning
    }

    /// True whenever this pane's backend is `DaemonPty` (even right after exit).
    var isDaemonBacked: Bool {
        pty is DaemonPty
    }

    static func defaultBaseEnvironment() -> [String] {
        Terminal.getEnvironmentVariables()
    }

    /// Quitting can leave what runs here running: it isn't a shell at its prompt.
    var canRunOnAfterQuit: Bool {
        runsInDaemon && (startedWithCommand || hasForegroundProgram)
    }

    /// The name of the program holding the terminal's foreground, or nil when
    /// that is the shell. Continue in Fresh Session reads it to pick the agent.
    var foregroundProgramName: String? {
        guard hasForegroundProgram, let pty, pty.foregroundGroup > 0 else { return nil }
        var name = [CChar](repeating: 0, count: 256)
        guard proc_name(pty.foregroundGroup, &name, UInt32(name.count)) > 0 else { return nil }
        return String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    /// A one-line notice at the top of the pane, or nil to take it down.
    func setNotice(_ text: String?) {
        if let text {
            guard noticeText != text else { return }
            showBanner(title: text, action: nil)
            noticeText = text
        } else if noticeText != nil {
            noticeText = nil
            hideBanner()
        }
    }

    private(set) var noticeText: String?

    /// `forPrompts`: to look for a question on. It ends at the last row with
    /// anything on it, as cortlandd's read does: a program that doesn't fill the
    /// screen draws its menu above blank rows. And nothing is marked as a
    /// suggestion, since a menu's gray footer under the cursor isn't one.
    private func readVisibleScreenText(forPrompts: Bool = false) -> String {
        let terminal = terminalView.getTerminal()
        let cursor = terminal.getCursorLocation()
        var lines: [String] = []
        // Interactive dialogs live at the bottom. Restricting the scan keeps a
        // prompt higher in the viewport's scrollback from looking current.
        var end = terminal.rows
        if forPrompts, let view = terminalView as? AgentAwareTerminalView {
            func isBlank(_ row: Int) -> Bool {
                view.liveLine(row: row)?.translateToString(trimRight: true).allSatisfy { $0.isWhitespace || $0 == "\0" } ?? true
            }
            while end > 0, isBlank(end - 1) { end -= 1 }
        }
        for row in max(0, end - 12)..<end {
            // What the program shows now, even while the person is scrolled up.
            if let line = (terminalView as? AgentAwareTerminalView)?.liveLine(row: row) {
                // Dim/gray suggestion text at the cursor (Claude Code's
                // autosuggest, shell autosuggestions) reads identically to
                // typed input once flattened; mark it so agents monitoring
                // this pane don't attribute it to the user.
                if !forPrompts, row == cursor.y, let marked = GhostText.markedLine(line, cursorCol: cursor.x) {
                    lines.append(marked)
                } else {
                    lines.append(line.translateToString(trimRight: true))
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    func getCurrentWorkingDirectory() -> String {
        return currentCWD
    }

    // MARK: - Copy/Paste Support
    // SwiftTerm's LocalProcessTerminalView already handles copy/paste through the responder chain
    // These methods ensure the terminal view receives the copy/paste commands

    @objc func copy(_ sender: Any?) {
        terminalView.copy(sender as Any)
    }

    @objc func paste(_ sender: Any?) {
        terminalView.paste(sender as Any)
    }

    func send(text: String) {
        // Send text to the terminal
        guard !text.isEmpty else { return }
        sendProgrammatically(text)
    }

    /// Pastes a picture on `pasteboard` that has no text beside it: a running
    /// program gets Ctrl+V, which tells Claude Code and Codex to read the
    /// clipboard themselves; at a prompt, or without shell integration, the
    /// quoted path of a temp PNG is typed. False when there's nothing to paste.
    func pastePicture(from pasteboard: NSPasteboard) -> Bool {
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            return false
        }
        if RemoteWindow.current != nil {
            // Neither the path nor this Mac's clipboard is on the host.
            guard NSImage.canInit(with: pasteboard) else { return false }
            setNotice(RemoteWindow.noImagesText)
            return true
        }
        guard let image = NSImage(pasteboard: pasteboard),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            return false
        }
        if isCommandRunning {
            // As the person's own key: the agent's input box may hold the picture now.
            (terminalView as? AgentAwareTerminalView)?.sendingText { terminalView.send(txt: "\u{16}") }
            return true
        }

        let url: URL
        do {
            url = try ImagePasteStore.store(png: png)
        } catch {
            Log.debug("📋 Failed to write pasted image: \(error)", category: "terminal")
            return false
        }
        send(text: "'\(url.path)'")
        return true
    }

    /// Types `text` as a paste, bracketed when the program asked for it. Not
    /// the view's own paste, which sends what is on the person's clipboard.
    func send(pasting text: String) {
        guard !text.isEmpty else { return }
        let bytes = TerminalPaste.encode(text, bracketed: terminalView.getTerminal().bracketedPasteMode)
        sendProgrammatically(String(decoding: bytes, as: UTF8.self))
    }

    /// Pastes `text`, then presses Enter. Agent TUIs take a burst of typed
    /// bytes for a paste and turn an Enter close behind it into a newline, so
    /// the text is marked as a paste and Enter follows on its own, later.
    func submit(pasting text: String) {
        // Not an Enter alone, should the host be back by then.
        if (pty as? DaemonPty)?.ignoresInput == true { return }
        send(pasting: text)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) {
            _ = self.send(key: "enter")
        }
    }

    /// An agent hook reported this pane's state over the control socket instead
    /// of as an OSC 666 escape in the output stream — the route taken when the
    /// hook process has no controlling terminal to write the escape to (Claude
    /// Code spawns its hooks detached). Same authority as the in-band report.
    ///
    /// Takes the hook's raw status token, not a mapped state: some tokens
    /// ("gated") carry more than the state they map to, and the detector is the
    /// one parser for both transports. `decided`: cortlandd took it already.
    func applyAgentStatusReport(token: String, decided: Bool = false) {
        if AgentStateDetector.state(fromStatus: token) != nil { finishRecovery() }
        agentStateDetector.handleStatusToken(token, decided: decided)
    }

    /// The pane needs you, with agy's menu on its screen.
    var isAtAgyMenu: Bool { agentStateDetector.isAtAgyMenu }

    /// Reports a state Cortland itself knows the agent to be in — the edit-gate
    /// desk parking a pane on its hook. Carries the same authority as a hook's
    /// own report, because the agent really is blocked in that hook.
    /// True when the pane's latest state change was a gated-approval escalation
    /// detected by screen polling.
    var lastTransitionWasGatedEscalation: Bool {
        agentStateDetector.lastTransitionWasGatedEscalation
    }

    func applyAgentStatusReport(_ state: AgentState) {
        finishRecovery()
        agentStateDetector.handleStatusReport(state)
    }

    /// Applies what cortlandd's control channel says of the agent's state. While
    /// the pane is still attaching, on a connection of its own, that waits: the
    /// answer has the state as of the attach, and only what's newer counts, so a
    /// turn that ends in between ends here too.
    func takeDaemonState(_ state: AgentState?, changedAtMs: Int64, apply: @escaping () -> Void) {
        guard isViewLoaded, sessionToReopen != nil, RemoteWindow.current == nil else { return apply() }
        stateWhileAttaching = (state, changedAtMs, apply)
    }

    /// Applies an authoritative state update pushed by `cortlandd` over the
    /// window control channel (Step 2a).
    func applyDaemonAgentState(_ state: AgentState, hookAuthoritative: Bool, gated: Bool = false) {
        recovering = nil
        if hookAuthoritative {
            agentStateDetector.handleStatusReport(state, gated: gated)
        } else {
            agentStateDetector.recover(state, hookAuthoritative: false)
            lastAgentState = state
            delegate?.terminalDidRecoverAgentState(self, state: state)
        }
    }

    @discardableResult
    func send(key: String) -> Bool {
        let sequence: String
        switch key.lowercased() {
        case "enter", "return": sequence = "\r"
        case "tab": sequence = "\t"
        case "escape", "esc": sequence = "\u{1B}"
        case "backspace": sequence = "\u{7F}"
        case "ctrl-c", "control-c": sequence = "\u{03}"
        case "ctrl-d", "control-d": sequence = "\u{04}"
        case "up": sequence = terminalView.getTerminal().applicationCursor ? "\u{1B}OA" : "\u{1B}[A"
        case "down": sequence = terminalView.getTerminal().applicationCursor ? "\u{1B}OB" : "\u{1B}[B"
        case "right": sequence = terminalView.getTerminal().applicationCursor ? "\u{1B}OC" : "\u{1B}[C"
        case "left": sequence = terminalView.getTerminal().applicationCursor ? "\u{1B}OD" : "\u{1B}[D"
        default: return false
        }
        sendProgrammatically(sequence)
        return true
    }

    var shellProcessID: pid_t {
        shellPID
    }

    func visibleScreenText(lineLimit: Int? = nil) -> String {
        TerminalText.lastLines(of: readVisibleScreenText(), limit: lineLimit)
    }

    /// Copies what a `recent` read needs off this pane, cheaply, so the caller can
    /// normalize it on a background queue: the rolling raw buffer with its cursor
    /// counters (scoped to this pane's shell PID, so a cursor minted by a previous
    /// shell reads as truncated) plus the interpreted line buffer. See
    /// `TerminalText.recentRead` for the delta/truncation semantics.
    func recentReadSnapshot(since: String?) -> TerminalText.RecentReadSnapshot {
        TerminalText.recentReadSnapshot(
            terminal: terminalView.getTerminal(),
            buffer: automationOutput,
            total: automationOutputTotalBytes,
            dropped: automationOutputDroppedBytes,
            generation: RemoteWindow.current == nil ? Int(shellPID) : hostGeneration,
            since: since)
    }

    /// In place of the shell's pid, which a remote pane doesn't have.
    private var hostGeneration = newGeneration()

    private static func newGeneration() -> Int { Int.random(in: 1...Int(Int32.max)) }

    /// The recent-output buffer with just the CSI escapes stripped — the shape the
    /// `wait output` matchers are fed chunk by chunk. Pane reads normalize much
    /// harder (`TerminalText.transcript`); the matchers deliberately don't, so a
    /// needle can't fall into a seam between this seed and the chunks appended
    /// after it.
    private func matcherSeedText() -> String {
        TerminalText.stripANSIEscapes(automationOutput)
    }

    // MARK: - Streaming output match (for `wait output`)

    /// A pending `wait output` request: an incremental matcher plus the callback
    /// to fire when it hits.
    private struct OutputMatcher {
        var matcher: StreamingMatcher
        let onMatch: () -> Void
    }
    private var outputMatchers: [UUID: OutputMatcher] = [:]

    /// Registers `needle` to fire `onMatch` once it appears in the output
    /// stream. Returns nil (and does not register) when the needle is already
    /// present in the current buffer, so the caller can resolve immediately.
    func registerOutputMatcher(_ needle: String, onMatch: @escaping () -> Void) -> UUID? {
        // What a program printed before it was reopened doesn't count until it is
        // all there.
        let replaying = isReplaying
        if !replaying, matcherSeedText().contains(needle) || visibleScreenText().contains(needle) {
            return nil
        }
        let id = UUID()
        let matcher = StreamingMatcher(needle: needle, seed: replaying ? "" : matcherSeedText())
        outputMatchers[id] = OutputMatcher(matcher: matcher, onMatch: onMatch)
        return id
    }

    func cancelOutputMatcher(_ id: UUID) {
        outputMatchers[id] = nil
    }

    /// Feeds a freshly stripped output chunk to every pending matcher. Callbacks
    /// are collected and fired after the loop so an onMatch that cancels a
    /// matcher can't mutate `outputMatchers` mid-iteration.
    private func feedOutputMatchers(strippedChunk: String) {
        guard !outputMatchers.isEmpty else { return }
        var fired: [() -> Void] = []
        for id in Array(outputMatchers.keys) {
            guard var entry = outputMatchers[id] else { continue }
            if entry.matcher.feed(strippedChunk) {
                outputMatchers.removeValue(forKey: id)
                fired.append(entry.onMatch)
            } else {
                outputMatchers[id] = entry
            }
        }
        for onMatch in fired { onMatch() }
    }

    func focusTerminal() {
        view.window?.makeFirstResponder(terminalView)
    }

    /// The in-flight click's purpose was switching pane focus; its mouse
    /// reports must not reach the app in this terminal. Called by the
    /// pane-activation monitor before the view processes the mouse-down.
    func suppressMouseReportsForFocusClick() {
        (terminalView as? AgentAwareTerminalView)?.suppressReportsForClickGesture()
    }

    /// True when keyboard input is actually going to this terminal (not an
    /// editor, browser, find bar, or sidebar field).
    var isTerminalFocused: Bool {
        guard let responder = view.window?.firstResponder as? NSView else { return false }
        return responder === terminalView || responder.isDescendant(of: terminalView)
    }

    /// True when shell integration is active and a command (e.g. nvim) is
    /// running in the foreground. A pasted picture reaches it as Ctrl+V.
    var isCommandRunning: Bool {
        hasShellIntegration && commandRecorder.isCommandInFlight
    }

    // MARK: - Scrollback search

    func showFindBar() {
        if findBar == nil {
            let bar = TerminalFindBar()
            bar.delegate = self
            bar.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
                bar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16)
            ])
            findBar = bar
        }
        findBar?.isHidden = false
        findBar?.focusSearchField()
    }

    func hideFindBar() {
        guard let findBar = findBar, !findBar.isHidden else { return }
        findBar.isHidden = true
        terminalView.clearSearch()
        focusTerminal()
    }

    func applyConfig(_ newConfig: Config) {
        Log.debug("🔄 Applying config to terminal: font=\(newConfig.font.family) size=\(newConfig.font.size) blur=\(newConfig.window.enableBlur)", category: "terminal")
        let scrollbackChanged = newConfig.behavior.scrollbackLines != config.behavior.scrollbackLines
        self.config = newConfig

        if scrollbackChanged {
            terminalView.terminal.changeScrollback(TerminalScrollback.lines(forConfigured: newConfig.behavior.scrollbackLines))
        }

        // Update font (respecting the current app-wide zoom)
        terminalView.font = terminalFont(for: newConfig)
        (terminalView as? AgentAwareTerminalView)?.fitShared()
        terminalView.useBrightColors = newConfig.font.boldIsBright
        if let view = terminalView as? AgentAwareTerminalView {
            view.configuredCursorStyle = newConfig.cursor.style
            view.scrollsOnOutput = newConfig.behavior.scrollOnOutput
            view.scrollsOnKeystroke = newConfig.behavior.scrollOnKeystroke
            view.noteRow()
        }
        if !newConfig.behavior.allowHyperlinks { stopLinkHover() }

        applyThemeColors()
        applyTerminalAppearance(newConfig)
        applyPadding(newConfig)

        // Force terminal to refresh
        terminalView.setNeedsDisplay(terminalView.bounds)
    }

    /// Install the active theme's ANSI palette, foreground and cursor colors.
    /// Called at setup and again whenever the theme changes.
    private func applyThemeColors() {
        terminalView.installColors(Theme.shared.ansiColors)
        terminalView.nativeForegroundColor = Theme.shared.palette.text
        terminalView.caretColor = Theme.shared.palette.rosewater
    }

    private func applyTerminalAppearance(_ config: Config) {
        let baseColor = Theme.shared.palette.base

        if config.window.enableBlur {
            let alpha = CGFloat(max(0.0, min(1.0, config.window.opacity)))
            Log.debug("🎨 Setting terminal background alpha to \(alpha)", category: "terminal")
            let backgroundColor = baseColor.withAlphaComponent(alpha)
            view.layer?.backgroundColor = backgroundColor.cgColor
            view.layer?.isOpaque = false
            // Clear native background so the translucent container layer (and
            // the window blur behind it) shows through. Do NOT set
            // terminal.backgroundColor to an opaque color here: it is kept in
            // sync with nativeBackgroundColor by SwiftTerm, so an opaque value
            // would repaint every default cell opaque and defeat the blur.
            terminalView.nativeBackgroundColor = .clear
            terminalView.layer?.backgroundColor = NSColor.clear.cgColor
            terminalView.layer?.isOpaque = false
            terminalView.alphaValue = 1.0
        } else {
            view.layer?.backgroundColor = baseColor.cgColor
            view.layer?.isOpaque = true
            terminalView.nativeBackgroundColor = baseColor
            terminalView.layer?.backgroundColor = baseColor.cgColor
            terminalView.layer?.isOpaque = true
            terminalView.alphaValue = 1.0
        }
    }

    deinit {
        // The timers are main-run-loop scheduled and the event-monitor teardown
        // is main-thread-only. deinit is nonisolated: assumeIsolated is only safe
        // while the final release lands on the main thread. If a future off-main
        // strong capture ever deallocates us elsewhere, hop the cleanup to main
        // (self is gone by then, so prune the coordinator's now-nil entry).
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                cwdTimer?.invalidate()
                TerminalEventCoordinator.shared.unregister(self)
            }
        } else {
            // A future off-main last-release can't run the MainActor teardown
            // here, so hand the timer to the main queue and invalidate it
            // there. It must not just be abandoned: repeating timers are
            // retained by the run loop indefinitely, so a leaked one would
            // fire no-ops at 1Hz for the app's lifetime. The event monitor is
            // pruned the same way (self is gone by then, so its weak entry in
            // the coordinator reads nil). The agent-state detector's timers are
            // its own deinit's responsibility.
            let timer = cwdTimer
            DispatchQueue.main.async {
                timer?.invalidate()
                TerminalEventCoordinator.shared.pruneDeallocated()
            }
        }
    }
}

extension TerminalViewController: TerminalFindBarDelegate {
    func findBar(_ bar: TerminalFindBar, searchChanged term: String) {
        terminalView.clearSearch()
        guard !term.isEmpty else { return }
        terminalView.findNext(term)
    }

    func findBar(_ bar: TerminalFindBar, findNext term: String) {
        terminalView.findNext(term)
    }

    func findBar(_ bar: TerminalFindBar, findPrevious term: String) {
        terminalView.findPrevious(term)
    }

    func findBarDidClose(_ bar: TerminalFindBar) {
        hideFindBar()
    }
}

extension Notification.Name {
    /// A terminal's `sandbox` changed; the object is its view controller. Or what
    /// a pane's sandbox refused did; the object is the pane's id.
    static let paneSandboxChanged = Notification.Name("CortlandPaneSandboxChanged")
}
