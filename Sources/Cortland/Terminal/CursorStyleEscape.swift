import SwiftTerm

extension CursorConfig {
    /// The cursor `[cursor]` asks for. An unknown shape is a block.
    var style: CursorStyle {
        switch shape {
        case "ibeam": return blink ? .blinkBar : .steadyBar
        case "underline": return blink ? .blinkUnderline : .steadyUnderline
        default: return blink ? .blinkBlock : .steadyBlock
        }
    }
}

/// Follows a program's cursor style sequences (DECSCUSR) through its output:
///
///     ESC [ Ps SP q        Ps 1 to 6 names a style; 0 or none resets it
///
/// SwiftTerm makes a blinking block of both 0 and 1 and doesn't report which
/// it saw, so the reset has to be found in the bytes.
nonisolated struct CursorStyleScanner {
    private enum State {
        case ground, escape
        case parameters(first: Int, inFirst: Bool)
        case space(first: Int)
    }

    /// Kept between calls, as a read can end inside a sequence.
    private var state = State.ground

    /// The program chose a style and hasn't reset it.
    private(set) var programChoseStyle = false

    /// Reads up to the end of the next reset and returns the index after it,
    /// or reads everything and returns nil.
    mutating func endOfNextReset(in bytes: ArraySlice<UInt8>) -> Int? {
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if case .ground = state {
                guard let escape = bytes[index...].firstIndex(of: 0x1B) else { return nil }
                state = .escape
                index = escape + 1
                continue
            }
            let byte = bytes[index]
            index += 1
            switch byte {
            case 0x1B:
                state = .escape
                continue
            case 0x1A:
                state = .ground
                continue
            case 0..<0x20, 0x7F:
                // Carried out or ignored without ending the sequence. SwiftTerm
                // does that with CAN (0x18) too, and this must agree with it.
                continue
            default:
                break
            }
            switch state {
            case .escape where byte == UInt8(ascii: "["):
                state = .parameters(first: 0, inFirst: true)
            case .parameters(let first, let inFirst):
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"):
                    // Capped: only 0 to 6 mean anything.
                    if inFirst {
                        state = .parameters(first: min(100, first * 10 + Int(byte - UInt8(ascii: "0"))), inFirst: true)
                    }
                case UInt8(ascii: ";"), UInt8(ascii: ":"):
                    state = .parameters(first: first, inFirst: false)
                case UInt8(ascii: " "):
                    state = .space(first: first)
                default:
                    state = .ground
                }
            case .space(let style):
                state = .ground
                guard byte == UInt8(ascii: "q") else { break }
                if style == 0 {
                    programChoseStyle = false
                    return index
                }
                if style <= 6 { programChoseStyle = true }
            default:
                state = .ground
            }
        }
        return nil
    }
}
