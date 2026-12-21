import CortlandDaemonProtocol
import Foundation

// Proposed plans (docs/queue.md in the Linux repository, "Proposed plans";
// src/queue.cpp there): a plan an agent proposes (queue_propose) instead of
// adding, kept apart from the items (nothing runs from it) until the person
// previews it in the panel and clicks Add, which adds it as queue_add would
// with their choices. One per proposing pane: a newer one from the same pane
// replaces it.

public struct QueueProposal: Equatable, Sendable {
    public var id = ""  // "p7k2m"
    /// The proposing pane; empty from no pane.
    public var pane = ""
    /// Proposed from a sandboxed pane (its lead: rule holds at Add). Never set
    /// on the Mac (no sandbox yet), kept so the file reads the same.
    public var restricted = false
    /// The plan, verbatim (one item, or stack: true).
    public var text = ""
    public var created = ""

    public init(id: String = "", pane: String = "", restricted: Bool = false, text: String = "", created: String = "") {
        self.id = id
        self.pane = pane
        self.restricted = restricted
        self.text = text
        self.created = created
    }
}

/// "How hands-off": one choice in the preview that sets several fields.
public struct QueueHandsOff: Equatable, Sendable {
    public var key: String
    public var label: String
    public var detail: String
    public var review: QueueReviewMode
    public var afterMode: QueueAfterMode
    public var ready: Bool
}

extension Queue {
    public static func newProposalId(taken: (String) -> Bool,
                                     random: (Int) -> Int = { Int.random(in: 0..<$0) }) -> String {
        newId(prefix: "p", taken: taken, random: random)
    }

    public static func isProposalId(_ s: String) -> Bool { s.range(of: "^p[a-z2-9]{4}$", options: .regularExpression) != nil }

    /// <queue>/proposals/<id>.json: outside the folder's *.md, so the watcher
    /// and loadItems never take one for an item.
    public static func proposalPath(_ dir: String, _ id: String) -> String {
        (dir as NSString).appendingPathComponent("proposals/\(id).json")
    }

    public static func saveProposal(_ dir: String, _ p: QueueProposal) -> Result<Void, QueueError> {
        guard isProposalId(p.id) else { return .failure(QueueError("'\(p.id)' isn't a proposal id")) }
        let path = proposalPath(dir, p.id)
        let folder = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        } catch {
            return .failure(QueueError("Couldn't make \(folder)"))
        }
        var o: [String: JSONValue] = ["id": .string(p.id), "text": .string(p.text), "created": .string(p.created)]
        if !p.pane.isEmpty { o["pane"] = .string(p.pane) }
        if p.restricted { o["restricted"] = .bool(true) }
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? e.encode(JSONValue.object(o)) else { return .failure(QueueError("Couldn't write \(path)")) }
        return save(path, String(decoding: data, as: UTF8.self) + "\n")
    }

    public static func loadProposal(_ dir: String, _ id: String) -> Result<QueueProposal, QueueError> {
        guard isProposalId(id), let data = FileManager.default.contents(atPath: proposalPath(dir, id)) else {
            return .failure(QueueError("No proposed plan \(id) (added, discarded or replaced already?)"))
        }
        let o = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue ?? [:]
        let p = QueueProposal(id: id, pane: o["pane"]?.stringValue ?? "", restricted: o["restricted"]?.boolValue ?? false,
                              text: o["text"]?.stringValue ?? "", created: o["created"]?.stringValue ?? "")
        if p.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(QueueError("Proposed plan \(id) can't be read"))
        }
        return .success(p)
    }

    /// Every proposal that reads, oldest first.
    public static func loadProposals(_ dir: String) -> [QueueProposal] {
        let folder = (dir as NSString).appendingPathComponent("proposals")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        var out: [QueueProposal] = []
        for name in names where name.hasSuffix(".json") && !name.hasPrefix(".") {
            if case .success(let p) = loadProposal(dir, String(name.dropLast(5))) { out.append(p) }
        }
        return out.sorted { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }
    }

    @discardableResult
    public static func removeProposal(_ dir: String, _ id: String) -> Bool {
        guard isProposalId(id) else { return false }
        return (try? FileManager.default.removeItem(atPath: proposalPath(dir, id))) != nil
    }

    /// What the panel previews: the plan parsed as queue add would (nothing
    /// is created), {id, pane, created, title, stack (bool), intro, phases:
    /// [{index, title, label ("1 · title"), body, done_when, after_mode,
    /// paths?, timeout?, budget_usd?, after? (the first phase), suggested:
    /// {worker?, review_by?, review?, sandbox?}}]}. What a phase suggests for
    /// the person's fields is only that: applied at Add only if the person
    /// keeps it. Fails as queue add would on a plan that doesn't parse.
    public static func proposalPreview(_ p: QueueProposal) -> Result<[String: JSONValue], QueueError> {
        var items: [QueueItem] = []
        var title = ""
        var intro = ""
        let stack = isStackPlan(p.text)
        if stack {
            switch parseStackPlan(p.text, taken: { _ in false }) {
            case .failure(let e): return .failure(e)
            case .success(let plan):
                items = plan.items
                title = plan.stack.title
                intro = plan.stack.body
            }
        } else {
            var it = QueueItem()
            if p.text.hasPrefix("---") {
                switch parseItem(p.text, id: "") {
                case .failure(let e): return .failure(e)
                case .success(let parsed): it = parsed
                }
            } else {
                it.body = p.text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
            }
            if it.title.isEmpty { it.title = titleFromSpec(it.body) }
            if it.doneWhen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { it.doneWhen = "verify" }
            title = it.title
            items = [it]
        }
        if title.isEmpty, let first = items.first { title = first.title }
        var phases: [JSONValue] = []
        for (i, it) in items.enumerated() {
            var suggested: [String: JSONValue] = [:]
            let worker = it.worker.trimmingCharacters(in: .whitespacesAndNewlines)
            let reviewBy = it.reviewBy.trimmingCharacters(in: .whitespacesAndNewlines)
            if !worker.isEmpty { suggested["worker"] = .string(worker) }
            if !reviewBy.isEmpty { suggested["review_by"] = .string(reviewBy) }
            if let mode = QueueReviewMode(name: it.review) { suggested["review"] = .string(mode.rawValue) }
            if !it.sandbox { suggested["sandbox"] = .bool(false) }
            var o: [String: JSONValue] = [
                "index": .number(Double(i)), "title": .string(it.title),
                "label": .string(stack ? "\(i + 1) · \(it.title)" : it.title),
                "body": .string(it.body), "done_when": .string(it.doneWhen),
                "after_mode": .string(it.afterMode.rawValue), "suggested": .object(suggested),
            ]
            if !it.paths.isEmpty { o["paths"] = .array(it.paths.map { .string($0) }) }
            if !it.timeout.isEmpty { o["timeout"] = .string(it.timeout) }
            if !it.budgetUsd.isEmpty { o["budget_usd"] = .string(it.budgetUsd) }
            if i == 0 && !it.after.isEmpty { o["after"] = .array(it.after.map { .string($0) }) }
            phases.append(.object(o))
        }
        var out: [String: JSONValue] = ["id": .string(p.id), "title": .string(title), "stack": .bool(stack),
                                        "phases": .array(phases), "created": .string(p.created)]
        if !intro.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out["intro"] = .string(intro) }
        if !p.pane.isEmpty { out["pane"] = .string(p.pane) }
        return .success(out)
    }

    public static func handsOffModes() -> [QueueHandsOff] {
        [
            QueueHandsOff(key: "check", label: "Check each step",
                          detail: "The agent reviewer suggests; you accept each phase before the next starts.",
                          review: .suggest, afterMode: .accept, ready: false),
            QueueHandsOff(key: "signoff", label: "Agent signs off, you review at the end",
                          detail: "The agent reviewer accepts each phase; you review the whole stack when it's ready.",
                          review: .accept, afterMode: .accept, ready: false),
            QueueHandsOff(key: "overnight", label: "Overnight",
                          detail: "Every phase is marked ready, each starts once the one before passes its checks, and the "
                              + "agent reviewer accepts. Start the runner and come back to the stack.",
                          review: .accept, afterMode: .checks, ready: true),
        ]
    }

    public static func handsOffMode(_ key: String) -> QueueHandsOff? {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return handsOffModes().first { $0.key == k }
    }

    public static func handsOffJSON() -> [JSONValue] {
        handsOffModes().map { m in
            .object(["key": .string(m.key), "label": .string(m.label), "detail": .string(m.detail),
                     "review": .string(m.review.rawValue), "after_mode": .string(m.afterMode.rawValue),
                     "ready": .bool(m.ready)])
        }
    }

    /// The preselected mode: signoff when [queue] review is accept, else check.
    public static func defaultHandsOff(_ configuredReview: String) -> String {
        QueueReviewMode(name: configuredReview) == .accept ? "signoff" : "check"
    }

    /// The worker and reviewer commands the preview's pickers offer: Claude's
    /// models, Codex and Neon via agy, those whose CLI is installed (all with
    /// `installed` nil).
    public static func agentChoices(installed: ((String) -> Bool)? = nil) -> [String] {
        let all: [(String, String)] = [
            ("claude", "claude --model opus"),
            ("claude", "claude --model sonnet"),
            ("codex", "codex"),
            ("agy", "agy --model gemini-4-neon-medium -i"),
        ]
        return all.filter { installed?($0.0) ?? true }.map(\.1)
    }

    /// "Plan work with an agent": the first prompt of the agent it opens.
    public static func planBrief() -> String {
        "Plan work for this repository's Cortland queue, using the cortland-queue skill. I opened you from the queue "
            + "panel's \"Plan work with an agent\". Start by asking me, in a line, what I'd like done. Then read the code "
            + "and propose a plan with cortland-ctl queue propose (not queue add), so I can preview it in the queue panel."
    }

    /// The planning agent's argv.
    public static func planAgentArgv(_ worker: String) -> [String] { agentArgv(worker, brief: planBrief()) }

    /// An agent you work with, from the queue: [queue] worker's command
    /// (claude when unset) with the brief as its first prompt.
    public static func agentArgv(_ worker: String, brief: String) -> [String] {
        var argv = splitCommand(worker.trimmingCharacters(in: .whitespacesAndNewlines))
        if argv.isEmpty { argv = ["claude"] }
        argv.append(brief)
        return argv
    }
}
