import SwiftTerm

/// Finds rows of the live normal screen and its scrollback, wherever the view is
/// scrolled. SwiftTerm keeps `yBase` (the live screen's top row), the number of
/// lines, and `linesTop` (how many old lines a full scrollback has dropped)
/// internal. `getScrollInvariantLine` counts dropped lines too and is nil outside
/// what's left, which is enough to work all three out.
///
/// Rows here are `Buffer.yDisp`'s: 0 is the oldest line still there.
struct ScrollbackRows {
    /// SwiftTerm's `linesTop`, as of the last `update`.
    private(set) var dropped = 0

    /// Call after each line the terminal scrolls. Cheap while `dropped` is right
    /// or one short, which it is unless the scrollback was cleared or replaced.
    mutating func update(from terminal: Terminal) {
        if isOldest(dropped, in: terminal) { return }
        dropped += 1
        if isOldest(dropped, in: terminal) { return }
        dropped = 0
        while terminal.getScrollInvariantLine(row: dropped) == nil { dropped += 1 }
    }

    private func isOldest(_ row: Int, in terminal: Terminal) -> Bool {
        terminal.getScrollInvariantLine(row: row) != nil
            && (row == 0 || terminal.getScrollInvariantLine(row: row - 1) == nil)
    }

    func line(_ row: Int, in terminal: Terminal) -> BufferLine? {
        row < 0 ? nil : terminal.getScrollInvariantLine(row: dropped + row)
    }

    func isScrolledUp(_ terminal: Terminal) -> Bool {
        line(terminal.buffer.yDisp + terminal.rows, in: terminal) != nil
    }

    /// The live screen's top row. The last line there is, less a screen.
    func liveTop(of terminal: Terminal) -> Int {
        let shown = terminal.buffer.yDisp
        guard isScrolledUp(terminal) else { return shown }
        func exists(_ below: Int) -> Bool { line(shown + terminal.rows - 1 + below, in: terminal) != nil }
        var low = 1, high = 2
        while exists(high) { (low, high) = (high, high * 2) }
        while high - low > 1 {
            let middle = (low + high) / 2
            if exists(middle) { low = middle } else { high = middle }
        }
        return shown + low
    }
}
