import CortlandDaemonProtocol
import Foundation

// Drag to change the queue's order (moveUnit in src/QueueView.qml in the Linux
// repository): a unit of the panel's view, a stack or a loose item, among its kind.
extension QueuePanel {
    public static func stackKey(_ id: String) -> String { "s:" + id }
    public static func looseKey(_ id: String) -> String { "q:" + id }

    private static func key(_ unit: Object) -> String {
        unit["stack"]?.stringValue.map(stackKey) ?? looseKey(unit["item"]?.stringValue ?? "")
    }

    /// The ids of every item in `view`'s units, once the unit `moving` is before
    /// `before`, or after the last of its kind when that's empty. nil when it
    /// stays where it is among its kind, or `before` is of the other kind.
    public static func movedOrder(_ view: Object, moving: String, before: String) -> [String]? {
        let units = (view["units"]?.arrayValue ?? []).compactMap(\.objectValue)
        let kind = moving.prefix(2)
        func ofKind(_ list: [Object]) -> [String] { list.map(key).filter { $0.hasPrefix(kind) } }
        guard moving != before, let from = units.firstIndex(where: { key($0) == moving }) else { return nil }
        var list = units
        let unit = list.remove(at: from)
        let to: Int
        if before.isEmpty {
            to = (list.lastIndex { key($0).hasPrefix(kind) } ?? list.count - 1) + 1
        } else {
            guard before.hasPrefix(kind), let at = list.firstIndex(where: { key($0) == before }) else { return nil }
            to = at
        }
        list.insert(unit, at: to)
        guard ofKind(list) != ofKind(units) else { return nil }
        return list.flatMap { ($0["items"]?.arrayValue ?? []).compactMap(\.stringValue) }
    }

    /// queue_list's `items` with those named in the order of `ids`, each in a
    /// place one of them had; the others stay.
    public static func inOrder(_ items: [JSONValue], ids: [String]) -> [JSONValue] {
        func id(_ item: JSONValue) -> String { item.objectValue?["id"]?.stringValue ?? "" }
        let named = Dictionary(items.map { (id($0), $0) }, uniquingKeysWith: { a, _ in a })
        let here = ids.filter { named[$0] != nil }, moved = Set(here)
        var next = here.makeIterator()
        return items.map { moved.contains(id($0)) ? next.next().flatMap { named[$0] } ?? $0 : $0 }
    }
}
