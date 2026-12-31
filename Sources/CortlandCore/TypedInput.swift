import Foundation

/// What the person has typed into a pane's prompt and not yet sent or cleared,
/// judged from the bytes their keys produce. Shared by the window and cortlandd
/// so mail never lands in the middle of unsent input.
public struct TypedInput: Sendable, Equatable {
    /// How many characters are there, or nil when there may be some but the keys
    /// don't say how many (a paste, a completion, an edit away from the end).
    private var characters: Int? = 0

    public init() {}

    public var isEmpty: Bool { characters == 0 }

    public mutating func clear() { characters = 0 }

    /// Marks the prompt as holding an unknown amount of unsent text (such as a
    /// draft that survived a window disconnect or reopen). Typing and backspacing
    /// cannot clear it; only Enter, Ctrl+C, Ctrl+U, or Esc clears it.
    public mutating func markUnknown() { characters = nil }

    public mutating func handle(_ bytes: ArraySlice<UInt8>) {
        guard let first = bytes.first else { return }
        if first == 0x1B, bytes.count > 1 {
            if Self.isTerminalGeneratedReport(bytes) {
                return
            }
            if let key = Self.kittyKey(bytes) {
                handle(key)
            } else if bytes.starts(with: Array("\u{1B}[200~".utf8)) {
                characters = nil
            } else {
                edit()
            }
        } else if bytes.count == 1, first < 0x20 {
            handleControl(first)
        } else if bytes.count == 1, first == 0x7F {
            backspace()
        } else if String(decoding: bytes, as: UTF8.self).unicodeScalars.count == 1 {
            type()
        } else {
            // Coalesced input (e.g. "ls\r"): if it ends with a submit/clear byte,
            // the prompt was sent/cleared rather than left with unknown unsent text.
            if let lastClearIdx = bytes.lastIndex(where: { $0 == 0x0D || $0 == 0x0A || $0 == 0x03 || $0 == 0x15 }) {
                let after = bytes.index(after: lastClearIdx)
                if after == bytes.endIndex {
                    clear()
                } else {
                    characters = nil
                }
            } else {
                characters = nil
            }
        }
    }

    /// Focus reports (`CSI I` / `CSI O`) and mouse reports (`CSI M ...` / `CSI < ... M/m`).
    public static func isTerminalGeneratedReport(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard bytes.starts(with: [0x1B, 0x5B]), bytes.count >= 3 else { return false }
        let third = bytes[bytes.index(bytes.startIndex, offsetBy: 2)]
        if bytes.count == 3, third == UInt8(ascii: "I") || third == UInt8(ascii: "O") {
            return true
        }
        if third == UInt8(ascii: "M"), bytes.count == 6 {
            return true
        }
        if third == UInt8(ascii: "<"), let last = bytes.last,
           last == UInt8(ascii: "M") || last == UInt8(ascii: "m") {
            return true
        }
        return false
    }

    /// Whether these keys may bring text into the box. When in doubt, yes: no
    /// only for keys known to move, delete, send or clear, and for releases.
    public static func mayAddText(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard let first = bytes.first, !isTerminalGeneratedReport(bytes) else { return false }
        if first == 0x1B, bytes.count > 1 {
            if let key = kittyKey(bytes) { return mayAddText(key) }
            let rest = String(decoding: bytes.dropFirst(), as: UTF8.self)
            // Alt+B, F, D and Backspace: by the word.
            if ["b", "f", "d", "\u{7F}", "\u{08}"].contains(rest) { return false }
            // Left, Right, Home, End, Shift+Tab, Delete and Page Up/Down, with
            // any modifiers. Up and Down may bring back an earlier prompt.
            return rest.range(of: #"^(O[CDFH]|\[(1;[0-9:]+)?[CDFH]|\[Z|\[[1345678](;[0-9:]+)?~)$"#,
                              options: .regularExpression) == nil
        }
        return !bytes.allSatisfy(removesOrMoves)
    }

    /// Ctrl+A to Ctrl+F, Backspace, Ctrl+K, Ctrl+L, Enter, Ctrl+U, Ctrl+W, Esc.
    private static func removesOrMoves(_ byte: UInt8) -> Bool {
        [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x08, 0x0B, 0x0C, 0x0D, 0x15, 0x17, 0x1B, 0x7F].contains(byte)
    }

    private static func mayAddText(_ key: KittyKey) -> Bool {
        if key.isRelease { return false }
        switch key.code {
        case 13, 57414: return key.modifiers != 0  // Enter sends; with a modifier it may add a line
        case 27, 127: return false
        case 0x61...0x7A where key.modifiers == 4: return !removesOrMoves(UInt8(key.code) & 0x1F)
        // Functional keys: the keypad's may type, but for its Left and Right.
        case 0xE000...0xF8FF: return (57399...57427).contains(key.code) && ![57417, 57418].contains(key.code)
        default: return true
        }
    }

    private mutating func type() { characters = characters.map { $0 + 1 } }

    private mutating func backspace() { characters = characters.map { max(0, $0 - 1) } }

    /// A key that adds no text, but may move the cursor or delete: later
    /// backspaces can't be counted on, unless there is nothing there.
    private mutating func edit() {
        if !isEmpty { characters = nil }
    }

    private mutating func handleControl(_ byte: UInt8) {
        switch byte {
        case 0x0D, 0x0A, 0x03, 0x15, 0x1B: clear()      // Enter, Ctrl+C, Ctrl+U, Esc
        case 0x08: backspace()
        case 0x09, 0x16, 0x19, 0x1F: characters = nil   // Tab, Ctrl+V, Ctrl+Y, Ctrl+_: may insert text
        default: edit()
        }
    }

    /// A key in the Kitty keyboard protocol, which Claude Code turns on: Esc,
    /// Ctrl+C, and Ctrl+U arrive this way there, as `CSI code;modifiers u`.
    private struct KittyKey {
        let code: UInt32
        /// Shift 1, Alt 2, Ctrl 4, and up; without the lock keys' bits.
        let modifiers: Int
        let isRelease: Bool
    }

    private static func kittyKey(_ bytes: ArraySlice<UInt8>) -> KittyKey? {
        guard bytes.starts(with: [0x1B, 0x5B]), bytes.last == UInt8(ascii: "u") else { return nil }
        let fields = String(decoding: bytes.dropFirst(2).dropLast(), as: UTF8.self)
            .split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.split(separator: ":", omittingEmptySubsequences: false) }
        guard let code = fields.first?.first.flatMap({ UInt32($0) }) else { return nil }
        let modifierField = fields.count > 1 ? fields[1] : []
        let modifiers = modifierField.first.flatMap { Int($0) } ?? 1
        return KittyKey(code: code, modifiers: (modifiers - 1) & 0x3F,
                        isRelease: modifierField.count > 1 && modifierField[1] == "3")
    }

    private mutating func handle(_ key: KittyKey) {
        if key.isRelease { return }
        let plain = key.modifiers == 0, plainOrShift = key.modifiers & ~1 == 0
        switch key.code {
        case 13 where plain, 57414 where plain, 27 where plain: clear()  // Enter, keypad Enter, Esc
        case 9 where plain: characters = nil
        case 127 where plainOrShift: backspace()
        case 0x61...0x7A where key.modifiers == 4: handleControl(UInt8(key.code) & 0x1F)
        // Printable: not a control code, or the private-use range the
        // protocol numbers its functional keys in.
        case 0x20... where plainOrShift && key.code != 127 && !(0xE000...0xF8FF).contains(key.code): type()
        default: edit()
        }
    }
}
