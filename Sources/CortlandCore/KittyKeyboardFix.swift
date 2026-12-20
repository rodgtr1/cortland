import Foundation

/// Works around SwiftTerm 1.13's Kitty keyboard encoding bug on macOS:
/// `NSEvent.charactersIgnoringModifiers` still applies Shift, and SwiftTerm only
/// calls `.lowercased()` on it, which recovers letters (`A` -> `a`) but leaves
/// shifted punctuation (`?`, `!`, `:`, `"`, `<`, `>`) shifted. With
/// `.reportAlternates` on, SwiftTerm therefore emits
/// `CSI shifted:shifted:unshifted;mods u` (e.g. `CSI 63:63:47;2u` for `?`)
/// instead of `CSI unshifted:shifted;mods u` (`CSI 47:63;2u`). TUIs that read
/// the base-layout field then turn every shifted punctuation key into its
/// unshifted character (`?` -> `/`).
public enum KittyKeyboardFix {
    public static func normalizeShiftedPunctuation(_ data: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        guard data.starts(with: [0x1B, 0x5B]),
              data.last == UInt8(ascii: "u"),
              data.count >= 10 else {
            return data
        }

        let payload = String(decoding: data.dropFirst(2).dropLast(), as: UTF8.self)
        var fields = payload.split(separator: ";", omittingEmptySubsequences: false)
        guard fields.count >= 2 else { return data }

        let codes = fields[0].split(separator: ":", omittingEmptySubsequences: false)
        guard codes.count == 3,
              let keyCode = UInt32(codes[0]),
              let shiftedKey = UInt32(codes[1]),
              let baseLayoutKey = UInt32(codes[2]),
              keyCode == shiftedKey,
              baseLayoutKey != keyCode else {
            return data
        }

        let modParts = fields[1].split(separator: ":", omittingEmptySubsequences: false)
        guard let modFirst = modParts.first,
              let modValue = Int(modFirst),
              modValue >= 1,
              ((modValue - 1) & 1) != 0 else {
            return data
        }

        fields[0] = Substring("\(baseLayoutKey):\(shiftedKey)")
        let rewritten = "\u{1B}[" + fields.joined(separator: ";") + "u"
        return Array(rewritten.utf8)[...]
    }
}
