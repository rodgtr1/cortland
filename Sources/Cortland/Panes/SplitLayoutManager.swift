import Cocoa

enum SplitLayoutManager {
    static func distributeEvenly(in splitView: NSSplitView) {
        let count = splitView.arrangedSubviews.count
        guard count > 1 else { return }

        for index in 0..<count {
            splitView.setHoldingPriority(.defaultLow, forSubviewAt: index)
        }

        splitView.layoutSubtreeIfNeeded()

        let totalSize = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
        let sizePerPane = totalSize / CGFloat(count)

        for index in 0..<(count - 1) {
            splitView.setPosition(sizePerPane * CGFloat(index + 1), ofDividerAt: index)
        }

        splitView.layoutSubtreeIfNeeded()
    }

    /// Sizes the children of `splitView` to `shares` of it, none under
    /// `minimum` points (or an even share, when they can't all have that).
    static func distribute(_ shares: [Double], in splitView: NSSplitView, minimum: CGFloat) {
        let count = splitView.arrangedSubviews.count
        guard count > 1, shares.count == count else { return }

        for index in 0..<count {
            splitView.setHoldingPriority(.defaultLow, forSubviewAt: index)
        }

        splitView.layoutSubtreeIfNeeded()

        let totalSize = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
        let lengths = lengths(shares, total: totalSize - splitView.dividerThickness * CGFloat(count - 1), minimum: minimum)
        var positions: [CGFloat] = []
        var end: CGFloat = 0
        for length in lengths.dropLast() {
            end += length
            positions.append(end)
            end += splitView.dividerThickness
        }
        // A divider can't pass its neighbor, so make room from the far end
        // first, then place each one.
        for index in positions.indices.reversed() {
            splitView.setPosition(positions[index], ofDividerAt: index)
        }
        for index in positions.indices {
            splitView.setPosition(positions[index], ofDividerAt: index)
        }

        splitView.layoutSubtreeIfNeeded()
    }

    /// `total` divided by `shares`, which add up to 1. What a child under
    /// `minimum` lacks comes from the others, in proportion.
    static func lengths(_ shares: [Double], total: CGFloat, minimum: CGFloat) -> [CGFloat] {
        let minimum = min(minimum, total / CGFloat(shares.count))
        var small: Set<Int> = []
        while true {
            let rest = shares.indices.filter { !small.contains($0) }
            let restShares = rest.reduce(0) { $0 + shares[$1] }
            let restTotal = total - minimum * CGFloat(small.count)
            func length(_ index: Int) -> CGFloat { restTotal * CGFloat(shares[index] / restShares) }
            let under = rest.filter { restShares <= 0 || length($0) < minimum }
            if under.isEmpty { return shares.indices.map { small.contains($0) ? minimum : length($0) } }
            small.formUnion(under)
        }
    }

    static func setEvenSplit(in splitView: NSSplitView) {
        splitView.layoutSubtreeIfNeeded()
        let totalSize = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
        splitView.setPosition(totalSize / 2.0, ofDividerAt: 0)
        splitView.layoutSubtreeIfNeeded()
    }
}
