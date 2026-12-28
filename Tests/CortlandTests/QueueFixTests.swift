import CortlandCore
import CortlandDaemonProtocol
import XCTest

/// Fix items (mac-parity.md section 7, phase 5), ported from the Linux app's
/// tests/queue_tests.cpp: where a fix goes when added and when marked ready,
/// fixes of fixes, the open fix that holds a PR back, and the comparison with
/// what's known before a fix is added (queuefollowup).
final class QueueFixTests: XCTestCase {
    private func make(_ id: String, _ state: QueueState, after: [String] = [], branch: String = "") -> QueueItem {
        var it = QueueItem(id: id)
        it.title = id
        it.state = state
        it.after = after
        it.branch = branch
        return it
    }

    private func get(_ items: [QueueItem], _ id: String) -> QueueItem { items.first { $0.id == id } ?? QueueItem() }

    private func index(_ items: [QueueItem], _ id: String) -> Int { items.firstIndex { $0.id == id }! }

    // MARK: - Adding a fix

    func testAFixJoinsTheEndOfItsOwnersStack() {
        var st: QueueStack? = QueueStack(id: "s9qd2")
        st!.items = ["qaaaa", "qbbbb", "qcccc"]
        var owner = make("qaaaa", .done)
        owner.title = "Phase 1"
        owner.stack = "s9qd2"
        var fix = QueueItem(id: "qffff")
        fix.state = .ready
        Queue.addFix(&owner, &fix, stack: &st)
        XCTAssertEqual(fix.fixOf, "qaaaa")
        XCTAssertEqual(fix.state, .draft)
        XCTAssertEqual(fix.stack, "s9qd2")
        XCTAssertEqual(fix.after, ["qcccc"], "the newest branch, not under phase 2")
        XCTAssertEqual(fix.title, "Fix: Phase 1")
        XCTAssertEqual(st!.items, ["qaaaa", "qbbbb", "qcccc", "qffff"])
        XCTAssertEqual(owner.fixes, ["qffff"])
        // A second fix goes after the first.
        var fix2 = QueueItem(id: "qgggg")
        fix2.title = "Own title"
        Queue.addFix(&owner, &fix2, stack: &st)
        XCTAssertEqual(fix2.after, ["qffff"])
        XCTAssertEqual(fix2.title, "Own title")
        XCTAssertEqual(owner.fixes, ["qffff", "qgggg"])
        // Both written to the owner's file.
        guard case .success(let back) = Queue.parseItem(Queue.renderItem(owner), id: owner.id),
              case .success(let fixBack) = Queue.parseItem(Queue.renderItem(fix), id: fix.id) else { return XCTFail() }
        XCTAssertEqual(back.fixes, ["qffff", "qgggg"])
        XCTAssertEqual(fixBack.fixOf, "qaaaa")
    }

    func testALooseOwnersFixGoesAfterIt() {
        var owner = make("qaaaa", .review)
        var fix = QueueItem(id: "qffff")
        var none: QueueStack?
        Queue.addFix(&owner, &fix, stack: &none)
        XCTAssertEqual(fix.stack, "")
        XCTAssertEqual(fix.after, ["qaaaa"])
        XCTAssertEqual(fix.fixOf, "qaaaa")
        XCTAssertEqual(owner.fixes, ["qffff"])
    }

    // MARK: - Marking a fix ready moves it up

    /// Phases 1 to 4 chained, in stack s9qd2.
    private func chain(_ s: [QueueState], _ st: inout QueueStack) -> [QueueItem] {
        st = QueueStack(id: "s9qd2")
        st.items = ["q1aaa", "q2aaa", "q3aaa", "q4aaa"]
        return (0..<4).map { i in
            var it = make(st.items[i], s[i])
            it.stack = st.id
            if i > 0 { it.after = [st.items[i - 1]] }
            return it
        }
    }

    /// A ready fix of `owner`, added with addFix (at the end).
    private func fixFor(_ items: inout [QueueItem], _ st: inout QueueStack, _ owner: String, _ id: String) {
        var fix = QueueItem(id: id)
        var s: QueueStack? = st
        let i = index(items, owner)
        var o = items[i]
        Queue.addFix(&o, &fix, stack: &s, items: items)
        items[i] = o
        st = s!
        fix.state = .ready
        items.append(fix)
    }

    func testPlaceFixMovesItInFrontOfTheFirstItemNotStarted() {
        do {  // Nothing after phase 1 started: in front of phase 2.
            var st = QueueStack()
            var items = chain([.review, .ready, .draft, .draft], &st)
            fixFor(&items, &st, "q1aaa", "qfixa")
            let p = Queue.placeFix(&st, items: &items, fixId: "qfixa")
            XCTAssertEqual(p.before, "q2aaa")
            XCTAssertEqual(st.items, ["q1aaa", "qfixa", "q2aaa", "q3aaa", "q4aaa"])
            XCTAssertEqual(get(items, "qfixa").after, ["q1aaa"])
            XCTAssertEqual(get(items, "q2aaa").after, ["qfixa"])
            XCTAssertEqual(get(items, "q3aaa").after, ["q2aaa"])
            XCTAssertTrue(p.changed.contains("qfixa") && p.changed.contains("q2aaa"))
            // Again: it's there already.
            XCTAssertEqual(Queue.placeFix(&st, items: &items, fixId: "qfixa").before, "")
        }
        do {  // Phase 3 found it, 1 to 3 started or done: in front of phase 4, on phase 3's work.
            var st = QueueStack()
            var items = chain([.done, .done, .running, .ready], &st)
            fixFor(&items, &st, "q1aaa", "qfixa")
            XCTAssertEqual(Queue.placeFix(&st, items: &items, fixId: "qfixa").before, "q4aaa")
            XCTAssertEqual(st.items, ["q1aaa", "q2aaa", "q3aaa", "qfixa", "q4aaa"])
            XCTAssertEqual(get(items, "qfixa").after, ["q3aaa"])
            XCTAssertEqual(get(items, "q4aaa").after, ["qfixa"])
        }
        do {  // Everything started: it stays at the end.
            var st = QueueStack()
            var items = chain([.done, .done, .review, .running], &st)
            fixFor(&items, &st, "q2aaa", "qfixa")
            XCTAssertEqual(Queue.placeFix(&st, items: &items, fixId: "qfixa").before, "")
            XCTAssertEqual(st.items.last, "qfixa")
            XCTAssertEqual(get(items, "qfixa").after, ["q4aaa"])
        }
        do {  // A second fix for phase 1 goes after the first one in line, and a
              // draft fix ahead of it at the end lets go of it.
            var st = QueueStack()
            var items = chain([.done, .ready, .draft, .draft], &st)
            fixFor(&items, &st, "q1aaa", "qfixa")
            _ = Queue.placeFix(&st, items: &items, fixId: "qfixa")
            fixFor(&items, &st, "q3aaa", "qdraf")  // stays a draft, at the end
            items[items.count - 1].state = .draft
            fixFor(&items, &st, "q1aaa", "qfixb")  // after the draft fix
            XCTAssertEqual(get(items, "qfixb").after, ["qdraf"])
            XCTAssertEqual(Queue.placeFix(&st, items: &items, fixId: "qfixb").before, "q2aaa")
            XCTAssertEqual(st.items, ["q1aaa", "qfixa", "qfixb", "q2aaa", "q3aaa", "q4aaa", "qdraf"])
            XCTAssertEqual(get(items, "qfixb").after, ["qfixa"])
            XCTAssertEqual(get(items, "q2aaa").after, ["qfixb"])
            XCTAssertEqual(get(items, "qdraf").after, ["q4aaa"])
        }
        do {  // A dropped fix still named by phase 2: the new fix runs after phase
              // 1, not after the dropped one, and phase 2 lets go of it.
            var st = QueueStack()
            var items = chain([.done, .ready, .draft, .draft], &st)
            fixFor(&items, &st, "q1aaa", "qold1")
            _ = Queue.placeFix(&st, items: &items, fixId: "qold1")
            items[index(items, "qold1")].state = .dropped
            XCTAssertEqual(get(items, "q2aaa").after, ["qold1"])
            fixFor(&items, &st, "q1aaa", "qnew1")
            XCTAssertEqual(Queue.placeFix(&st, items: &items, fixId: "qnew1").before, "q2aaa")
            XCTAssertEqual(get(items, "qnew1").after, ["q1aaa"])
            XCTAssertEqual(get(items, "q2aaa").after, ["qnew1"])
        }
        do {  // Finished items left out of the list: the fix still runs after phase 1.
            var st = QueueStack()
            var items = chain([.done, .ready, .draft, .draft], &st)
            fixFor(&items, &st, "q1aaa", "qfixa")
            items.removeAll { $0.id == "q1aaa" }
            XCTAssertEqual(Queue.placeFix(&st, items: &items, fixId: "qfixa").before, "q2aaa")
            XCTAssertEqual(get(items, "qfixa").after, ["q1aaa"])
        }
        do {  // An item outside the stack that waits on the fix keeps waiting on
              // it; one outside the stack the target waits on stays too.
            var st = QueueStack()
            var items = chain([.done, .ready, .draft, .draft], &st)
            items[index(items, "q2aaa")].after.append("qoutx")
            fixFor(&items, &st, "q1aaa", "qfixa")
            items.append(make("qextx", .ready, after: ["qfixa"]))
            items.append(make("qoutx", .done))
            _ = Queue.placeFix(&st, items: &items, fixId: "qfixa")
            XCTAssertEqual(get(items, "qextx").after, ["qfixa"])
            XCTAssertEqual(get(items, "q2aaa").after, ["qfixa", "qoutx"])
            XCTAssertEqual(get(items, "qfixa").after, ["q1aaa"])
        }
    }

    // MARK: - A new fix builds on the latest accepted fix

    /// qwkdj (on qyrtt) had an accepted fix, qag8e, and its second fix, q7qpy,
    /// must start from qag8e's branch, not qwkdj's.
    private func mandolin(_ stack: String) -> [QueueItem] {
        var items = [make("qyrtt", .done, branch: "queue/qyrtt"), make("qwkdj", .done, after: ["qyrtt"], branch: "queue/qwkdj")]
        for i in items.indices { items[i].stack = stack }
        return items
    }

    private func baseOf(_ it: QueueItem, _ items: [QueueItem]) -> String {
        let b = Queue.decideBase(it, lookup: { id in items.first { $0.id == id } }, isMerged: { _ in false }, defaultBranch: "main")
        return b.kind == .dependency ? b.branch : b.waitReason
    }

    @discardableResult
    private func fixIn(_ items: inout [QueueItem], _ st: inout QueueStack?, _ owner: String, _ id: String,
                       _ state: QueueState) -> QueueItem {
        var fix = QueueItem(id: id)
        let i = index(items, owner)
        var o = items[i]
        Queue.addFix(&o, &fix, stack: &st, items: items)
        items[i] = o
        fix.state = state
        fix.created = String(format: "2026-12-16T10:%02d:00Z", items.count)
        if state == .done { fix.branch = "queue/" + id }
        items.append(fix)
        return fix
    }

    func testASecondFixStartsFromTheAcceptedOneInAStack() {
        var st: QueueStack? = QueueStack(id: "s9qd2")
        st!.items = ["qyrtt", "qwkdj"]
        var items = mandolin("s9qd2")
        XCTAssertEqual(fixIn(&items, &st, "qwkdj", "qag8e", .done).after, ["qwkdj"])
        fixIn(&items, &st, "qwkdj", "qdrop", .dropped)
        let second = fixIn(&items, &st, "qwkdj", "q7qpy", .ready)
        XCTAssertEqual(second.after, ["qag8e"], "past the dropped one")
        XCTAssertEqual(Queue.placeFix(&st!, items: &items, fixId: "q7qpy").before, "")
        XCTAssertEqual(get(items, "q7qpy").after, ["qag8e"])
        XCTAssertEqual(baseOf(get(items, "q7qpy"), items), "queue/qag8e")

        // One already in the queue, after the phase: put right when marked ready.
        items[index(items, "q7qpy")].after = ["qwkdj", "qoutx"]
        let p = Queue.placeFix(&st!, items: &items, fixId: "q7qpy")
        XCTAssertEqual(p.before, "")
        XCTAssertEqual(p.changed, ["q7qpy"])
        XCTAssertEqual(get(items, "q7qpy").after, ["qag8e", "qoutx"])
    }

    func testPlaceFixNeverGoesAheadOfASettledFix() {
        for settled in [QueueState.done, .running, .review] {
            var st: QueueStack? = QueueStack(id: "s9qd2")
            st!.items = ["qyrtt", "qwkdj", "qphs3", "qag8e"]
            var items = mandolin("s9qd2")
            items.append(make("qphs3", .ready, after: ["qwkdj"]))
            items.append(make("qag8e", settled, after: ["qwkdj"], branch: "queue/qag8e"))
            items[index(items, "qphs3")].stack = "s9qd2"
            items[index(items, "qag8e")].stack = "s9qd2"
            items[index(items, "qag8e")].fixOf = "qwkdj"
            fixIn(&items, &st, "qwkdj", "q7qpy", .ready)
            XCTAssertEqual(Queue.placeFix(&st!, items: &items, fixId: "q7qpy").before, "", "\(settled)")
            XCTAssertEqual(st!.items, ["qyrtt", "qwkdj", "qphs3", "qag8e", "q7qpy"])
            XCTAssertEqual(baseOf(get(items, "q7qpy"), items), "queue/qag8e")
            XCTAssertEqual(get(items, "qphs3").after, ["qwkdj"])

            // With a phase after that fix, it goes between the two.
            st!.items.insert("qphs4", at: 4)
            items.append(make("qphs4", .draft, after: ["qag8e"]))
            items[index(items, "qphs4")].stack = "s9qd2"
            items[index(items, "q7qpy")].after = ["qphs4"]
            XCTAssertEqual(Queue.placeFix(&st!, items: &items, fixId: "q7qpy").before, "qphs4")
            XCTAssertEqual(get(items, "q7qpy").after, ["qag8e"])
            XCTAssertEqual(get(items, "qphs4").after, ["q7qpy"])
        }
    }

    func testASecondFixStartsFromTheAcceptedOneLooseAndFixesNest() {
        var none: QueueStack?
        var items = mandolin("")
        XCTAssertEqual(fixIn(&items, &none, "qwkdj", "qag8e", .done).after, ["qwkdj"])
        fixIn(&items, &none, "qwkdj", "qdrop", .dropped)
        let second = fixIn(&items, &none, "qwkdj", "q7qpy", .ready)
        XCTAssertEqual(second.after, ["qag8e"])
        XCTAssertEqual(second.fixOf, "qwkdj")
        XCTAssertEqual(baseOf(second, items), "queue/qag8e")
        // Both accepted: the card publishes the branch that has both.
        items[index(items, "q7qpy")].state = .done
        items[index(items, "q7qpy")].branch = "queue/q7qpy"
        XCTAssertEqual(Queue.looseReady(get(items, "qwkdj"), items: items, defaultBranch: "main").branch, "queue/q7qpy")
        // A fix of the first fix builds on the second too, and one of another
        // loose item has nothing to do with them.
        XCTAssertEqual(fixIn(&items, &none, "qag8e", "qnest", .draft).after, ["q7qpy"])
        XCTAssertEqual(fixIn(&items, &none, "qyrtt", "qothr", .draft).after, ["qyrtt"])
        // A fix of the nested fix (three deep) builds on it, and the chain is
        // qwkdj's: unitIdOf and looseRootOf follow fix_of all the way back.
        XCTAssertEqual(fixIn(&items, &none, "qnest", "qdeep", .draft).after, ["qnest"])
        XCTAssertEqual(Queue.unitIdOf(get(items, "qdeep"), items), "qwkdj")
        XCTAssertEqual(Queue.looseRootOf(get(items, "qdeep"), items), "qwkdj")
        XCTAssertEqual(Queue.looseFixes(get(items, "qwkdj"), items).map(\.id), ["qag8e", "q7qpy", "qnest", "qdeep"])
        // Under a dropped fix: no part of the chain.
        items[index(items, "qnest")].state = .dropped
        XCTAssertEqual(Queue.looseFixes(get(items, "qwkdj"), items).map(\.id), ["qag8e", "q7qpy"])
        XCTAssertEqual(Queue.looseRootOf(get(items, "qdeep"), items), "")
    }

    func testChainLooseFix() {
        var none: QueueStack?
        var items = mandolin("")
        fixIn(&items, &none, "qwkdj", "qaaaa", .draft)
        XCTAssertEqual(fixIn(&items, &none, "qwkdj", "qbbbb", .ready).after, ["qaaaa"])
        func chained(_ id: String) -> Bool {
            var x = get(items, id)
            let changed = Queue.chainLooseFix(&x, items: items)
            items[index(items, id)] = x
            return changed
        }
        // Marked ready first, it doesn't wait on the draft.
        XCTAssertTrue(chained("qbbbb"))
        XCTAssertEqual(get(items, "qbbbb").after, ["qwkdj"])
        XCTAssertFalse(chained("qbbbb"))
        // The draft then goes after it; nothing waits in a circle.
        items[index(items, "qaaaa")].state = .ready
        XCTAssertTrue(chained("qaaaa"))
        XCTAssertEqual(get(items, "qaaaa").after, ["qbbbb"])
        XCTAssertFalse(chained("qbbbb"))
        XCTAssertEqual(get(items, "qbbbb").after, ["qwkdj"])
        // The one it waits on dropped: skipped. Another item it's after stays.
        items[index(items, "qbbbb")].state = .dropped
        items[index(items, "qaaaa")].after.append("qoutx")
        XCTAssertTrue(chained("qaaaa"))
        XCTAssertEqual(get(items, "qaaaa").after, ["qwkdj", "qoutx"])
        // Not for one in a stack, or no fix at all.
        XCTAssertFalse(chained("qwkdj"))
    }

    // MARK: - Any open fix holds the stack's PR

    func testAnOpenFixADraftIncludedHoldsTheStack() {
        var st = QueueStack(id: "s9qd2")
        st.items = ["q1aaa", "q2aaa"]
        var items = [make("q1aaa", .done, branch: "queue/q1aaa"), make("q2aaa", .done, after: ["q1aaa"], branch: "queue/q2aaa")]
        for i in items.indices {
            items[i].stack = st.id
            items[i].acceptedCommit = String(repeating: i == 0 ? "a" : "b", count: 40)
        }
        items[0].title = "Phase 1: Parser"
        items[0].base = "develop"
        // Every phase accepted, no fix: ready.
        var rd = Queue.stackReady(st, items: items, defaultBranch: "main")
        XCTAssertTrue(rd.ready)
        XCTAssertFalse(rd.held)
        XCTAssertEqual(rd.branch, "queue/q2aaa")
        XCTAssertEqual(rd.commit, String(repeating: "b", count: 40))
        XCTAssertEqual(rd.base, "develop")

        // A draft fix of phase 1, from its review: held, and it says why.
        var s: QueueStack? = st
        var fix = QueueItem(id: "qfixa")
        var o = items[0]
        Queue.addFix(&o, &fix, stack: &s, items: items)
        items[0] = o
        items[1].followups = ["qfixa"]
        items.append(fix)
        st = s!
        rd = Queue.stackReady(st, items: items, defaultBranch: "main")
        XCTAssertFalse(rd.ready)
        XCTAssertTrue(rd.held)
        XCTAssertEqual(rd.phases, ["q1aaa", "q2aaa"])
        XCTAssertEqual(rd.fixes, ["qfixa"])
        XCTAssertEqual(rd.openFixes, ["qfixa"])
        XCTAssertEqual(rd.pendingDrafts, ["qfixa"])
        XCTAssertEqual(rd.branch, "queue/q2aaa", "what it has so far, to show")
        let json = Queue.stackReadyJSON(rd, items: items)
        XCTAssertEqual(json["held"], .bool(true))
        XCTAssertEqual(json["open_fixes"], .number(1))
        XCTAssertEqual(json["phases"]?.arrayValue?.first?.objectValue?["label"], .string("1 · Parser"))
        let f0 = json["fixes"]?.arrayValue?.first?.objectValue ?? [:]
        XCTAssertEqual(f0["pending"], .bool(true))
        XCTAssertEqual(f0["from_review"], .bool(true))
        XCTAssertEqual(f0["open"], .bool(true))
        XCTAssertEqual(f0["reason"]?.stringValue, "A draft fix of q1aaa (Phase 1: Parser) from its review, not marked ready: "
            + "Mark ready to run it, or drop it. Until then nothing is published.")

        // Ready or running holds it as much; accepted, the stack is ready on the fix's branch.
        for state in [QueueState.ready, .running, .review, .blocked] {
            items[index(items, "qfixa")].state = state
            let r = Queue.stackReady(st, items: items, defaultBranch: "main")
            XCTAssertTrue(r.held && !r.ready && r.pendingDrafts.isEmpty, "\(state)")
        }
        items[index(items, "qfixa")].state = .done
        items[index(items, "qfixa")].branch = "queue/qfixa"
        rd = Queue.stackReady(st, items: items, defaultBranch: "main")
        XCTAssertTrue(rd.ready)
        XCTAssertEqual(rd.branch, "queue/qfixa")
        XCTAssertEqual(rd.commitOf, "qfixa")
        // Dropped: it holds nothing.
        items[index(items, "qfixa")].state = .dropped
        rd = Queue.stackReady(st, items: items, defaultBranch: "main")
        XCTAssertTrue(rd.ready)
        XCTAssertEqual(rd.fixes, [])
        XCTAssertEqual(rd.branch, "queue/q2aaa")
        // A phase not accepted yet: neither held nor ready.
        items[index(items, "q2aaa")].state = .review
        rd = Queue.stackReady(st, items: items, defaultBranch: "main")
        XCTAssertFalse(rd.ready || rd.held)
    }

    func testAnOpenFixAtAnyDepthHoldsALooseItem() {
        var none: QueueStack?
        var items = [make("qroot", .done, branch: "queue/qroot")]
        XCTAssertTrue(Queue.looseReady(items[0], items: items, defaultBranch: "main").ready)
        fixIn(&items, &none, "qroot", "qfix1", .done)
        fixIn(&items, &none, "qfix1", "qfix2", .draft)  // a fix of the fix
        var rd = Queue.looseReady(get(items, "qroot"), items: items, defaultBranch: "main")
        XCTAssertTrue(rd.held)
        XCTAssertEqual(rd.openFixes, ["qfix2"])
        XCTAssertEqual(rd.pendingDrafts, ["qfix2"])
        XCTAssertEqual(rd.branch, "queue/qfix1")
        // Not a card of its own for a fix.
        XCTAssertFalse(Queue.looseReady(get(items, "qfix1"), items: items, defaultBranch: "main").ready)
        items[index(items, "qfix2")].state = .done
        items[index(items, "qfix2")].branch = "queue/qfix2"
        rd = Queue.looseReady(get(items, "qroot"), items: items, defaultBranch: "main")
        XCTAssertTrue(rd.ready)
        XCTAssertEqual(rd.branch, "queue/qfix2")
    }

    func testTitlesAndPrNumbers() {
        XCTAssertEqual(Queue.withoutFix("Fix: fix:Parser").title, "Parser")
        XCTAssertEqual(Queue.withoutFix("Fix: Fix: Parser").prefixes, 2)
        XCTAssertEqual(Queue.fixSummary("<!-- a\nnote -->\n\n## What's wrong\n\n- **Fix:** the `title` wraps onto the dots. Then more."),
                       "the title wraps onto the dots")
        XCTAssertEqual(Queue.fixSummary("What to build: e.g. a b. More text here. And more."), "e.g. a b. More text here")
        // Hard wrapped: joined, up to the paragraph's (or the list item's) end.
        XCTAssertEqual(Queue.fixSummary("The card keeps its old\nsize when the window\nnarrows. Then more."),
                       "The card keeps its old size when the window narrows")
        XCTAssertEqual(Queue.fixSummary("- One thing\n  that wraps\n- Another\n"), "One thing that wraps")
        XCTAssertEqual(Queue.fixSummary("What to build: A thing\nFiles it may touch: src\n"), "A thing")
        XCTAssertEqual(Queue.fixSummary("```\ncode\n```\n# Only a heading\n"), "")
        let cut = Queue.fixSummary(String(repeating: "word ", count: 60))
        XCTAssertTrue(cut.count <= 101 && cut.hasSuffix("word\u{2026}"), cut)
        // queue_list gives it for a fix, so its row can say what it fixes.
        var fix = QueueItem(id: "qfix1")
        fix.fixOf = "qroot"
        fix.title = "Fix: Phase 4: the same for Codex and agy"
        fix.body = "When agy outside holds one conversation open, Session Recall still offers to resume another. More."
        XCTAssertEqual(Queue.toJSON(fix)["fix_summary"]?.stringValue,
                       "When agy outside holds one conversation open, Session Recall still offers to resume another")
        XCTAssertNil(Queue.toJSON(QueueItem(id: "qroot"))["fix_summary"])
        XCTAssertEqual(Queue.withoutPhase("Phase 2: runner and CLI"), "runner and CLI")
        XCTAssertEqual(Queue.withoutPhase("Step 3 \u{2013} docs"), "docs")
        XCTAssertEqual(Queue.withoutPhase("Phase 2:"), "Phase 2:")
        XCTAssertEqual(Queue.prNumber("https://github.com/o/r/pull/12"), 12)
        XCTAssertEqual(Queue.prNumber("https://github.com/o/r/pull/12/"), 12)
        XCTAssertEqual(Queue.prNumber("https://github.com/o/r/issues/12"), 0)
    }

    // MARK: - Before a fix item is added

    private enum Fixture {
        static func item(_ id: String, _ state: QueueState, _ title: String, _ spec: String, fixOf: String = "",
                         stack: String = "") -> QueueItem {
            var it = QueueItem(id: id)
            it.state = state
            it.title = title
            it.body = spec + "\n"
            it.fixOf = fixOf
            it.stack = stack
            return it
        }

        // #71, accepted and merged.
        static let qzhv8 =
            "Two daemon_tests fail now and then, on main at 2da73c5 too (seen while doing qf8xv). (1) agentMailQuestionToTheLead, "
            + "tests/daemon_tests.cpp near line 11431: in the 'ignored' case QVERIFY(m.r.needsYou(id)) runs as soon as the item file has "
            + "unsent set, before the window has received the needs event. (2) splitPinnedToTheQueueRepositoryRunsNoPlantedHook, near line "
            + "13622: the split's cwd is sometimes the test's own folder, not the new worktree."
        // #75, accepted and merged.
        static let q5wjn =
            "On current main, investigate DaemonTests::headlessChecksSurviveTakeover failing rig.waitState(\"fixing\", 2) immediately "
            + "after the restarted third run. Inspect tests/daemon_tests.cpp and HeadlessChecksRig synchronization."
        // A fix of q6psn, itself a fix of phase 3.
        static let qr5m5 =
            "Flaky: DaemonTests::restoreSessionClaimedSkipsDuplicatesAndNoticeCounts (tests/daemon_tests.cpp, near line 1957), "
            + "reconcileOrphanSessions({sid1}) counts 0 sessions where 1 is expected. Likely fix: after the DaemonPty block, wait until both "
            + "sessions are listed as detached, as tabLayoutsStoredListedAndPruned now does (detachedSessionCount)."
        // What was found again on the stack.
        static let again71 =
            "Test race in DaemonTests::agentMailQuestionToTheLead (tests/daemon_tests.cpp:11431): it waits for the item's file to say "
            + "unsent=question, then checks QVERIFY(m.r.needsYou(id)) at once. Fix: wait for it (QTRY_VERIFY_WITH_TIMEOUT)."
        static let again71Cwd =
            "A pane just started reports cortlandd's own folder as its cwd. Where: DaemonSession::currentCwd() "
            + "(tools/daemon/daemonserver.cpp) believes /proc/<pid>/cwd (ptyutil::workingDirectoryForPgrp, src/ptyprocess.cpp). It makes "
            + "daemon tests agyWorktreeSplitOutsideTheQueueTrustsNothing and splitPinnedToTheQueueRepositoryRunsNoPlantedHook fail."
        static let again75 =
            "Flaky: DaemonTests::headlessChecksSurviveTakeover (tests/daemon_tests.cpp:16273 and the waitState(\"fixing\", 2) after the "
            + "takeover). Failed 12 of 35 runs alone. Not diagnosed."
        // One test qr5m5 has, and one nobody had.
        static let partly =
            "Two flaky tests: DaemonTests::restoreSessionClaimedSkipsDuplicatesAndNoticeCounts and "
            + "DaemonTests::statusSurvivesWindowDetachAndReattach fail under load."
        static let rest =
            "DaemonTests::statusSurvivesWindowDetachAndReattach fails with 'Another window is already attached'. Leave "
            + "restoreSessionClaimedSkipsDuplicatesAndNoticeCounts to the item that has it."
    }

    func testFollowUpTestsAndSources() {
        XCTAssertEqual(Queue.testsIn(Fixture.qzhv8), ["agentMailQuestionToTheLead", "splitPinnedToTheQueueRepositoryRunsNoPlantedHook"])
        XCTAssertEqual(Queue.testsIn(Fixture.q5wjn), ["DaemonTests::headlessChecksSurviveTakeover"])
        XCTAssertEqual(Queue.testsIn(Fixture.qr5m5), ["DaemonTests::restoreSessionClaimedSkipsDuplicatesAndNoticeCounts"])
        XCTAssertEqual(Queue.testsIn(Fixture.again71Cwd),
                       ["agyWorktreeSplitOutsideTheQueueTrustsNothing", "splitPinnedToTheQueueRepositoryRunsNoPlantedHook"])
        XCTAssertEqual(Queue.testsIn("test_sorts_by_date fails in tests/test_search.py::test_sorts_by_date."), ["test_sorts_by_date"])
        XCTAssertEqual(Queue.testsIn("The parser drops the last line. Fix readLastLine() in src/parser.cpp."), [])
        XCTAssertEqual(Queue.sourcesIn(Fixture.again71Cwd), ["tools/daemon/daemonserver.cpp", "src/ptyprocess.cpp"])
        XCTAssertEqual(Queue.sourcesIn("See https://x.example/a/b.cpp, /etc/a/b.conf, ../up/x.cpp and tests/daemon_tests.cpp"), [])
        XCTAssertTrue(Queue.sameTest("DaemonTests::parses", "parses"))
        XCTAssertFalse(Queue.sameTest("DaemonTests::parses", "QueueTests::parses"))
        // A draft's own note names other items' tests: not what it's for.
        XCTAssertEqual(Queue.testsIn("Broken.\n\n## Checked before it was added\n\n- Compared with qr5m5: the same test, ATests::x\n"), [])
        // `tests` is kept in the file, and wins over the spec.
        var it = make("qaaaa", .draft)
        it.body = Fixture.rest
        it.tests = ["DaemonTests::statusSurvivesWindowDetachAndReattach"]
        guard case .success(let back) = Queue.parseItem(Queue.renderItem(it), id: "qaaaa") else { return XCTFail() }
        XCTAssertEqual(Queue.testsOf(back), it.tests)
    }

    private func ids(_ c: QueueFollowUpCheck) -> [String] {
        (c.json["related"]?.arrayValue ?? []).map {
            ($0.objectValue?["id"]?.stringValue ?? "") + ":" + ($0.objectValue?["where"]?.stringValue ?? "")
        }
    }

    func testFollowUpIsHeldWithWhereItIs() {
        let three = "Fix: Phase 3: Recheck dependencies and serialize conflicting operations"
        let items = [Fixture.item("qewnq", .done, "Phase 3", "Recheck.", stack: "sdbqm"),
                     Fixture.item("q6psn", .done, "Fix: Phase 3", "tabLayoutsStoredListedAndPruned is a flaky test.",
                                  fixOf: "qewnq", stack: "sdbqm"),
                     Fixture.item("qr5m5", .draft, "Fix: Fix: Phase 3", Fixture.qr5m5, fixOf: "q6psn", stack: "sdbqm"),
                     Fixture.item("qzhv8", .done, "Fix: mail", Fixture.qzhv8, fixOf: "q7eek"),
                     Fixture.item("q5wjn", .done, "Takeover", Fixture.q5wjn)]
        var f = QueueFollowUpFacts()
        f.target = "origin/main"
        f.targetCommit = String(repeating: "a", count: 40)
        f.fixedIn = ["qzhv8": .target, "q5wjn": .target, "q6psn": .branch, "qewnq": .branch]
        func find(_ spec: String, _ tests: [String] = []) -> QueueFollowUp {
            var u = QueueFollowUp()
            u.fixOf = "qewnq"
            u.spec = spec
            u.tests = tests
            return u
        }

        // #71 and #75 again: fixed upstream, not on the stack. Not "fixed".
        for (spec, id) in [(Fixture.again71, "qzhv8"), (Fixture.again71Cwd, "qzhv8"), (Fixture.again75, "q5wjn")] {
            let c = Queue.checkFollowUp(find(spec), items: items, facts: f)
            XCTAssertTrue(c.held)
            XCTAssertEqual(ids(c), [id + ":target"])
            XCTAssertTrue(c.message.contains("on origin/main, but not on this branch") && c.message.contains("needs origin/main brought in"),
                          c.message)
        }
        // On the stack already: run it again, not "fixed upstream".
        var c = Queue.checkFollowUp(find("DaemonTests::tabLayoutsStoredListedAndPruned is flaky."), items: items, facts: f)
        XCTAssertEqual(ids(c), ["q6psn:branch"])
        XCTAssertTrue(c.message.contains("if it still fails, that fix didn't hold"))

        // Partly known: which part is said, and the rest alone goes in, the
        // other test left to the nested fix that has it.
        c = Queue.checkFollowUp(find(Fixture.partly), items: items, facts: f)
        XCTAssertTrue(c.held)
        XCTAssertEqual(ids(c), ["qr5m5:queued"])
        XCTAssertEqual(c.json["new_tests"], .array([.string("DaemonTests::statusSurvivesWindowDetachAndReattach")]))
        XCTAssertTrue(c.message.contains("--test DaemonTests::statusSurvivesWindowDetachAndReattach"), c.message)
        c = Queue.checkFollowUp(find(Fixture.rest, ["DaemonTests::statusSurvivesWindowDetachAndReattach"]), items: items, facts: f)
        XCTAssertTrue(!c.held && c.message.isEmpty, c.message)
        XCTAssertTrue(c.note.contains("qr5m5 has restoreSessionClaimed"), c.note)

        // One phase, one inherited title, two problems: both fine.
        let more = items + [Fixture.item("qy457", .ready, three, "DaemonTests::queueStartsInOrder fails: the second starts first.",
                                         fixOf: "qewnq", stack: "sdbqm")]
        c = Queue.checkFollowUp(find("DaemonTests::queueStopsTheWorker fails: its pane stays."), items: more, facts: f)
        XCTAssertTrue(!c.held && c.json.isEmpty && c.note.isEmpty, c.message)
        // The same test name in another suite is another test.
        XCTAssertFalse(Queue.checkFollowUp(find("QueueTests::queueStartsInOrder fails."), items: more, facts: f).held)
    }

    func testFollowUpReasonsAreKept() {
        var first = Fixture.item("qr5m5", .draft, "Fix", Fixture.qr5m5, fixOf: "q6psn")
        let late = Fixture.item("qlate", .draft, "Fix", Fixture.qr5m5, fixOf: "q9k28")
        let gone = Fixture.item("qgone", .dropped, "Fix", Fixture.qr5m5)
        var f = QueueFollowUpFacts()
        f.target = "main"
        f.targetCommit = String(repeating: "b", count: 40)
        var u = QueueFollowUp()
        u.fixOf = "qewnq"
        u.spec = Fixture.qr5m5
        XCTAssertTrue(Queue.checkFollowUp(u, items: [first], facts: f).held)
        u.uncertain = "It fails the same way as qr5m5's, but on an idle machine; no time to trace it."
        var c = Queue.checkFollowUp(u, items: [first], facts: f)
        XCTAssertFalse(c.held)
        XCTAssertTrue(c.note.contains("Unconfirmed") && c.note.contains("no time to trace it") && c.note.contains("bbbbbbbbb"), c.note)
        XCTAssertTrue(c.note.hasPrefix("## Checked before it was added\n\n- "), c.note)
        // One added since it looked: the reason says nothing of it.
        c = Queue.checkFollowUp(u, items: [first, late], facts: f)
        XCTAssertTrue(c.held)
        XCTAssertTrue(c.message.contains("doesn't say about qlate"), c.message)
        u.uncertain = ""
        u.distinct = "Not qr5m5: the count is too high, not too low."
        c = Queue.checkFollowUp(u, items: [first], facts: f)
        XCTAssertFalse(c.held)
        XCTAssertTrue(c.note.contains("Not a duplicate, says who found it: Not qr5m5"), c.note)
        // Dropped ones are said too; its own item, and a fix's started owner, aren't.
        u.distinct = ""
        XCTAssertEqual(Queue.checkFollowUp(u, items: [gone], facts: f).json["related"]?.arrayValue?.first?.objectValue?["where"],
                       .string("dropped"))
        u.fromItem = "qr5m5"
        XCTAssertFalse(Queue.checkFollowUp(u, items: [first], facts: f).held)
        u.fromItem = ""
        u.fixOf = "qr5m5"
        XCTAssertTrue(Queue.checkFollowUp(u, items: [first], facts: f).held, "not started: adding another is still a duplicate")
        first.state = .review
        XCTAssertFalse(Queue.checkFollowUp(u, items: [first], facts: f).held)

        // No test: the same text, or the same code as an open item.
        u.fixOf = "qewnq"
        u.spec = "looseTitle overlaps looseStatus when the waiting text is long."
        let same = Fixture.item("qsame", .ready, "Fix", "looseTitle   overlaps looseStatus when\nthe waiting text is long.")
        let near = Fixture.item("qnear", .ready, "Fix", "Clamp looseTitle and looseStatus in src/QueueView.qml.")
        let one = Fixture.item("qonex", .ready, "Fix", "looseTitle has the wrong color.")
        XCTAssertEqual(Queue.checkFollowUp(u, items: [same, near, one], facts: f).json["related"]?.arrayValue?.count, 2)

        // Commits upstream hold it too; what wasn't checked is said, and holds nothing.
        c = Queue.checkFollowUp(u, items: [], facts: f)
        XCTAssertTrue(!c.held && c.note.isEmpty)
        f.unchecked = ["what origin's main has gained"]
        c = Queue.checkFollowUp(u, items: [], facts: f)
        XCTAssertTrue(!c.held && c.note.contains("Not checked: what origin's main has gained"))
        f.commits = [QueueUpstreamCommit(commit: String(repeating: "c", count: 40), subject: "Clamp the title", files: ["src/QueueView.qml"])]
        c = Queue.checkFollowUp(u, items: [], facts: f)
        XCTAssertTrue(c.held && c.message.contains(
            "ccccccccc \u{201C}Clamp the title\u{201D}, on main and not on this branch, changes src/QueueView.qml"), c.message)
    }
}
