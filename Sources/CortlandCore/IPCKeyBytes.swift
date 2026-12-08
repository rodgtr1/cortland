import Foundation

/// Maps a `pane_send_key` key name (case-insensitive) to the raw bytes written
/// to the PTY, matching `docs/protocol.md` section 3.17.
public enum IPCKeyBytes {
    public static func bytes(for key: String, applicationCursorMode: Bool = false) -> Data? {
        switch key.lowercased() {
        case "enter", "return":
            return Data("\r".utf8)
        case "tab":
            return Data("\t".utf8)
        case "escape", "esc":
            return Data("\u{1B}".utf8)
        case "backspace":
            return Data([0x7F])
        case "ctrl-c", "control-c":
            return Data([0x03])
        case "ctrl-d", "control-d":
            return Data([0x04])
        case "up":
            return Data((applicationCursorMode ? "\u{1B}OA" : "\u{1B}[A").utf8)
        case "down":
            return Data((applicationCursorMode ? "\u{1B}OB" : "\u{1B}[B").utf8)
        case "right":
            return Data((applicationCursorMode ? "\u{1B}OC" : "\u{1B}[C").utf8)
        case "left":
            return Data((applicationCursorMode ? "\u{1B}OD" : "\u{1B}[D").utf8)
        default:
            return nil
        }
    }
}
