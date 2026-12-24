import XCTest
@testable import Cortland

/// The Linux app's `layoutRemovesAndCollapses` and `layoutRejectsBadTrees`,
/// and what the Mac adds to them.
final class PaneLayoutTests: XCTestCase {
    private func split(_ direction: PaneLayout.Direction, _ children: [PaneLayout], _ sizes: [Double]) -> PaneLayout {
        .split(direction, children: children, sizes: sizes)
    }

    private func decode(_ json: String) throws -> PaneLayout {
        try JSONDecoder().decode(PaneLayout.self, from: Data(json.utf8))
    }

    func testPruneRemovesAndCollapses() {
        let tree = split(.row, [.pane("a"), split(.column, [.pane("b"), .pane("c")], [0.25, 0.75])], [0.7, 0.3])
        XCTAssertEqual(tree.paneIDs, ["a", "b", "c"])
        XCTAssertEqual(tree.pruned(to: ["a", "b", "c", "x"]), tree)
        XCTAssertEqual(tree.pruned(to: ["a", "c"]), split(.row, [.pane("a"), .pane("c")], [0.7, 0.3]))
        XCTAssertEqual(tree.pruned(to: ["b", "c"]), split(.column, [.pane("b"), .pane("c")], [0.25, 0.75]))
        XCTAssertEqual(tree.pruned(to: ["c"]), .pane("c"))
        XCTAssertNil(tree.pruned(to: []))
    }

    func testPruneScalesSiblingsUp() {
        let tree = split(.row, [.pane("a"), .pane("b"), .pane("c")], [0.5, 0.375, 0.125])
        XCTAssertEqual(tree.pruned(to: ["b", "c"]), split(.row, [.pane("b"), .pane("c")], [0.75, 0.25]))
        let empty = split(.row, [.pane("a"), .pane("b"), .pane("c")], [1, 0, 0])
        XCTAssertEqual(empty.pruned(to: ["b", "c"]), split(.row, [.pane("b"), .pane("c")], [0.5, 0.5]))
    }

    func testValid() {
        let pair: [PaneLayout] = [.pane("a"), .pane("b")]
        XCTAssertTrue(PaneLayout.pane("a").isValid)
        XCTAssertTrue(split(.column, pair, [0.5, 0.5]).isValid)
        XCTAssertFalse(PaneLayout.pane("").isValid)
        XCTAssertFalse(split(.row, [], []).isValid)
        XCTAssertFalse(split(.row, [.pane("a")], [1]).isValid)
        XCTAssertFalse(split(.row, [.pane("a"), .pane("")], [0.5, 0.5]).isValid)
        XCTAssertFalse(split(.row, [.pane("a"), split(.column, pair, [0.5, 0.5])], [0.5, 0.5]).isValid, "an id twice")
        func row(_ count: Int) -> PaneLayout {
            split(.row, (0..<count).map { .pane("p\($0)") }, PaneLayout.evenSizes(count))
        }
        XCTAssertTrue(row(Limits.maxPanesPerTab).isValid)
        XCTAssertFalse(row(Limits.maxPanesPerTab + 1).isValid)
    }

    func testNormalizedSizes() {
        XCTAssertEqual(PaneLayout.normalized([1, 3], count: 2), [0.25, 0.75])
        XCTAssertEqual(PaneLayout.normalized([-1, 2, 2], count: 3), [0, 0.5, 0.5])
        for bad in [[], [1], [1, 1, 1], [0, 0], [-1, -2], [.nan, 1], [1, .infinity], [-.infinity, 1],
                    [.greatestFiniteMagnitude, .greatestFiniteMagnitude]] as [[Double]] {
            XCTAssertEqual(PaneLayout.normalized(bad, count: 2), [0.5, 0.5], "\(bad)")
        }
    }

    func testRounded() {
        let tree = split(.row, [.pane("a"), split(.column, [.pane("b"), .pane("c")], [1.0 / 3, 2.0 / 3])], [0.70004, 0.29996])
        XCTAssertEqual(tree.rounded,
                       split(.row, [.pane("a"), split(.column, [.pane("b"), .pane("c")], [0.3333, 0.6667])], [0.7, 0.3]))
    }

    func testDecodesTheLinuxShape() throws {
        XCTAssertEqual(try decode(#"{"pane":"a"}"#), .pane("a"))
        XCTAssertEqual(try decode(#"{"split":"column","children":[{"pane":"a"},{"pane":"b"}],"sizes":[0.25,0.75]}"#),
                       split(.column, [.pane("a"), .pane("b")], [0.25, 0.75]))
        XCTAssertEqual(try decode(#"{"split":"row","children":[{"pane":"a"},{"pane":"b"}]}"#),
                       split(.row, [.pane("a"), .pane("b")], [0.5, 0.5]))
    }
}
