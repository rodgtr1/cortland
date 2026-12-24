import Foundation

/// How a tab's panes are split, as a tree the session file keeps. The JSON is
/// the Linux app's (its src/panelayout.h):
///
///     {"pane": "<pane id>"}
///     {"split": "row" | "column", "children": [node, ...], "sizes": [0.5, 0.5]}
///
/// `sizes` are shares of the split that add up to 1.
nonisolated indirect enum PaneLayout: Equatable, Sendable {
    enum Direction: String, Codable, Sendable {
        case row     // side by side
        case column  // stacked
    }

    case pane(String)
    case split(Direction, children: [PaneLayout], sizes: [Double])

    /// The pane ids, in reading order.
    var paneIDs: [String] {
        switch self {
        case .pane(let id): return [id]
        case .split(_, let children, _): return children.flatMap(\.paneIDs)
        }
    }

    var isValid: Bool {
        let ids = paneIDs
        return hasValidNodes && ids.count <= Limits.maxPanesPerTab && Set(ids).count == ids.count
    }

    private var hasValidNodes: Bool {
        switch self {
        case .pane(let id): return !id.isEmpty
        case .split(_, let children, _): return children.count >= 2 && children.allSatisfy(\.hasValidNodes)
        }
    }

    /// Only the panes in `ids`. The others go as if closed: their siblings'
    /// sizes scale up, and a split left with one child becomes that child.
    /// Nil when none are left.
    func pruned(to ids: Set<String>) -> PaneLayout? {
        switch self {
        case .pane(let id):
            return ids.contains(id) ? self : nil
        case .split(let direction, let children, let sizes):
            let shares = Self.normalized(sizes, count: children.count)
            let kept = zip(children, shares).compactMap { child, share in
                child.pruned(to: ids).map { (child: $0, share: share) }
            }
            if kept.count < 2 { return kept.first?.child }
            return .split(direction, children: kept.map(\.child),
                          sizes: Self.normalized(kept.map(\.share), count: kept.count))
        }
    }

    /// Sizes to 4 decimals, so a layout's rounding to whole points doesn't
    /// read as a change.
    var rounded: PaneLayout {
        guard case .split(let direction, let children, let sizes) = self else { return self }
        return .split(direction, children: children.map(\.rounded),
                      sizes: sizes.map { ($0 * 10_000).rounded() / 10_000 })
    }

    static func evenSizes(_ count: Int) -> [Double] {
        Array(repeating: 1 / Double(count), count: count)
    }

    /// `sizes` as shares adding up to 1, negatives as 0. Even when there
    /// aren't `count` of them, one isn't finite, or they add up to nothing.
    static func normalized(_ sizes: [Double], count: Int) -> [Double] {
        let clamped = sizes.map { max(0, $0) }
        let total = clamped.reduce(0, +)
        guard sizes.count == count, sizes.allSatisfy(\.isFinite), total > 0, total.isFinite else {
            return evenSizes(count)
        }
        return clamped.map { $0 / total }
    }
}

nonisolated extension PaneLayout: Codable {
    private enum CodingKeys: String, CodingKey {
        case pane, split, children, sizes
    }

    init(from decoder: Decoder) throws {
        let node = try decoder.container(keyedBy: CodingKeys.self)
        if node.contains(.pane) {
            self = .pane(try node.decode(String.self, forKey: .pane))
            return
        }
        let children = try node.decode([PaneLayout].self, forKey: .children)
        let sizes = try node.decodeIfPresent([Double].self, forKey: .sizes) ?? []
        self = .split(try node.decode(Direction.self, forKey: .split), children: children,
                      sizes: Self.normalized(sizes, count: children.count))
    }

    func encode(to encoder: Encoder) throws {
        var node = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pane(let id):
            try node.encode(id, forKey: .pane)
        case .split(let direction, let children, let sizes):
            try node.encode(direction, forKey: .split)
            try node.encode(children, forKey: .children)
            try node.encode(sizes, forKey: .sizes)
        }
    }
}
