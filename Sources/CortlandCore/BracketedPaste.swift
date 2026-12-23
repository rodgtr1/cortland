import Foundation

/// Follows DECSET/DECRST 2004 (bracketed paste) in a session's output, a chunk
/// at a time. cortlandd draws a session's screen only once something reads it,
/// from a replay buffer the sequence may have left, so it can't ask that
/// screen. The same rules as Cortland for Linux (`BracketedPasteTracker`).
public struct BracketedPasteTracker: Sendable {
    private enum Position { case text, escape, bracket, modes }

    public private(set) var enabled = false
    private var position = Position.text
    /// The mode list read so far, after `ESC[?`.
    private var modes: [UInt8] = []

    public init() {}

    public mutating func feed(_ chunk: Data) {
        for byte in chunk {
            if byte == 0x1B {
                position = .escape
                continue
            }
            switch position {
            case .text:
                break
            case .escape:
                position = byte == UInt8(ascii: "[") ? .bracket : .text
            case .bracket:
                position = byte == UInt8(ascii: "?") ? .modes : .text
                modes.removeAll(keepingCapacity: true)
            case .modes:
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: ";"):
                    modes.append(byte)
                    // A mode list is short, so anything longer isn't one.
                    if modes.count > 64 { position = .text }
                case UInt8(ascii: "h"), UInt8(ascii: "l"):
                    if modes.split(separator: UInt8(ascii: ";")).contains(where: { $0.elementsEqual("2004".utf8) }) {
                        enabled = byte == UInt8(ascii: "h")
                    }
                    position = .text
                default:
                    position = .text
                }
            }
        }
    }
}

public enum TerminalPaste {
    /// `text` as a terminal paste: when `bracketed`, wrapped in `ESC[200~` and
    /// `ESC[201~`, without any ESC of its own, which could end the paste early.
    /// Codex takes fast unbracketed keystrokes for a paste it can't see the end
    /// of, and turns the Enter after them into a newline instead of sending.
    public static func encode(_ text: String, bracketed: Bool) -> Data {
        guard bracketed, !text.isEmpty else { return Data(text.utf8) }
        return Data("\u{1B}[200~".utf8) + text.utf8.filter { $0 != 0x1B } + Data("\u{1B}[201~".utf8)
    }
}
