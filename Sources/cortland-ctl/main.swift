import Foundation
import CortlandDaemonProtocol
import CortlandIPCCore
import CortlandProof

@main
struct CortlandCtl {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard !args.isEmpty else {
            print(usage)
            exit(1)
        }
        // Before anything connects or reads stdin.
        if let command = helpAsked(args) {
            print(help(for: command))
            exit(0)
        }

        let client = CortlandIPCClient()

        // `events` is a long-lived JSONL stream, not a single request/response:
        // connect, then print each line as it arrives until the app hangs up.
        if args.first == "events" {
            var request: [String: Any] = ["action": "events"]
            var index = 1
            while index < args.count {
                switch args[index] {
                case "--follow":
                    break  // streaming is implicit; accepted for readability
                case "--pane":
                    index += 1
                    guard index < args.count else { fail("--pane requires a pane id") }
                    request["pane_id"] = args[index]
                case "--type":
                    index += 1
                    guard index < args.count else { fail("--type requires an event type") }
                    request["type"] = args[index]
                default:
                    fail("Unknown events option: \(args[index])")
                }
                index += 1
            }
            let stdout = FileHandle.standardOutput
            guard client.stream(request, onLine: { line in
                if let error = CortlandIPCClient.rejection(in: line) { fail(error) }
                stdout.write(line)
            }) else {
                fail("Cortland is not responding")
            }
            return
        }

        if args.first == "status" {
            runStatus(Array(args.dropFirst()), client: client)
        }

        // `wait event` consumes the event stream until the first match rather
        // than making a single request/response — handled on the streaming path.
        if args.prefix(2).elementsEqual(["wait", "event"]) {
            runWaitEvent(Array(args.dropFirst(2)), client: client)
            return
        }

        do {
            var request = try makeRequest(args)
            // Update onto its base without the commits `queue why` showed:
            // those it shows now, read first.
            if request["action"] as? String == "queue_update_base",
               request["expect_head"] == nil || request["expect_onto"] == nil {
                var show: [String: Any] = ["action": "queue_show", "id": request["id"] ?? "", "cwd": request["cwd"] ?? ""]
                if let repo = request["repo"] { show["repo"] = repo }
                guard let res = client.send(show) else { fail("Cortland is not responding") }
                guard res["ok"] as? Bool == true else { fail(res["error"] as? String ?? "Cortland rejected the request") }
                let id = request["id"] as? String ?? ""
                let e = ((res["result"] as? [String: Any])?["item"] as? [String: Any])?["checks_explain"] as? [String: Any] ?? [:]
                let u = e["update"] as? [String: Any] ?? [:]
                if u["offered"] as? Bool != true {
                    fail("No update is offered for \(id): \(e["headline"] as? String ?? "") (cortland-ctl queue why \(id))")
                }
                if u["enabled"] as? Bool != true { fail("\(id) can't be updated now: \(u["why_not"] as? String ?? "")") }
                if request["expect_head"] == nil { request["expect_head"] = u["expect_head"] ?? "" }
                if request["expect_onto"] == nil { request["expect_onto"] = u["expect_onto"] ?? "" }
            }
            // The server drops a parked wait_children when its client hangs up,
            // and a half-closed write side reads as a hang-up there.
            let waitsForChildren = request["action"] as? String == "wait_children"
            var answer = client.send(request, halfCloseWrite: !waitsForChildren)
            // A newer cortlandd taking over (cortlandd --takeover) ends the old
            // one's waits: ask the new one, once, as soon as it answers.
            if ["wait_children", "wait_output", "wait_agent_status"].contains(request["action"] as? String ?? ""),
               answer?["error"] as? String == "cortlandd upgrading" {
                let deadline = Date() + 5
                repeat {
                    usleep(100_000)
                    answer = client.send(request, halfCloseWrite: !waitsForChildren)
                } while answer == nil && Date() < deadline
            }
            guard let response = answer else {
                fail("Cortland is not responding")
            }
            guard response["ok"] as? Bool == true else {
                var error = response["error"] as? String ?? ""
                // An action this cortland-ctl knows and the running Cortland
                // doesn't: it's older (cortland-ctl was installed over it, still running).
                if error.hasPrefix("Unknown command: ") {
                    let running = (client.send(["action": "ping"])?["result"] as? [String: Any])?["build_id"] as? String ?? ""
                    if let stale = StaleServer.error(error, runningBuild: running, ownBuild: ownBuildID()) { error = stale }
                }
                fail(error.isEmpty ? "Cortland rejected the request" : error)
            }

            if args.first == "ping" {
                print("Cortland is running")
            } else if args.prefix(2).elementsEqual(["pane", "read"]),
                      let result = response["result"] as? [String: Any] {
                if let commands = result["commands"] {
                    // `pane read --json`: emit the structured command records.
                    printJSON(commands)
                } else if let text = result["text"] as? String {
                    print(text)
                    // Keep stdout the pane text; surface the delta-read cursor and
                    // any re-sync as stderr diagnostics a poller can capture apart.
                    if (result["truncated"] as? Bool) == true {
                        warn("truncated: cursor was stale or evicted; text is a full re-read")
                    }
                    if let cursor = result["cursor"] as? String {
                        warn("cursor: \(cursor)")
                    }
                }
            } else if shouldPrintJSON(args) {
                printJSON(response)
            } else if args.first == "run" || args.prefix(2).elementsEqual(["task", "spawn"]) {
                let pane = (response["result"] as? [String: Any])?["pane"] as? [String: Any] ?? [:]
                var out: [String: Any] = ["pane_id": pane["pane_id"] ?? "", "short_id": pane["short_id"] ?? ""]
                if args.first == "run" { out["state"] = "running" } else { out["worker"] = pane["worker"] ?? "" }
                if let name = pane["name"] { out["name"] = name }
                if pane["headless"] as? Bool == true { out["headless"] = true }
                printCompactJSON(out)
            } else if args.prefix(2).elementsEqual(["pane", "sandbox-info"]) {
                printJSON(response["result"] ?? [:])
            } else if args.first == "task", ["new", "status", "accept", "done"].contains(args.dropFirst().first ?? "") {
                printJSON(response["result"] ?? [:])
            } else if args.prefix(2).elementsEqual(["wait", "children"]) {
                let result = response["result"] as? [String: Any]
                printJSON(result?["events"] ?? [])
                if result?["matched"] as? Bool != true { exit(1) }
            } else if args.prefix(2).elementsEqual(["wait", "agent-status"])
                        || args.prefix(2).elementsEqual(["wait", "output"]) {
                let matched = (response["result"] as? [String: Any])?["matched"] as? Bool ?? false
                if !matched { exit(1) }
            } else if args.first == "agent-list" || args.first == "agent-summary" {
                printJSON((response["result"] as? [String: Any])?["agents"] ?? [])
            } else if args.prefix(2).elementsEqual(["approval", "list"]) {
                printJSON((response["result"] as? [String: Any])?["approvals"] ?? [])
            } else if args.prefix(2).elementsEqual(["worktree", "list"]) {
                printJSON((response["result"] as? [String: Any])?["worktrees"] ?? [])
            } else if args.first == "proof" {
                for line in proofLines(response["result"] as? [String: Any] ?? [:]) { print(line) }
                for line in proofWarnings(response["result"] as? [String: Any] ?? [:]) { warn(line) }
            } else if args.first == "ask" || args.first == "report" {
                sayClaims(request, response["result"] as? [String: Any])
                let reply = TaskMessageReply.lines(command: args[0], result: response["result"] as? [String: Any])
                if let out = reply.out { print(out) }
                if let err = reply.err { warn(err) }
            } else if args.first == "send" {
                if (response["result"] as? [String: Any])?["held"] as? Bool == true {
                    print("held: there's unsent typing in that pane; the message is delivered once it's sent or cleared")
                }
            } else if args.first == "verify" {
                let result = response["result"] as? [String: Any] ?? [:]
                printJSON(result)
                if (result["failed"] as? Int ?? 0) > 0 { exit(1) }
            } else if args.first == "queue" {
                let result = response["result"] as? [String: Any] ?? [:]
                switch args.dropFirst().first(where: { $0 != "--repo" }) ?? "" {
                case "list" where args.contains("--all"):
                    if args.contains("--json") {
                        printJSON(result)
                    } else {
                        let text = QueueNext.overviewText(jsonValues(result), nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                        FileHandle.standardOutput.write(Data(text.utf8))
                    }
                case "list": printJSON(result["items"] as? [Any] ?? [])
                case "show": printJSON(result["item"] ?? [:])
                case "new": print(result["file"] as? String ?? "")
                case "why":
                    let item = result["item"] as? [String: Any] ?? [:]
                    let explain = item["checks_explain"] as? [String: Any] ?? [:]
                    let id = item["id"] as? String ?? ""
                    if args.contains("--json") {
                        printJSON(explain)
                    } else if explain.isEmpty {
                        print("\(id) · Not checked yet")
                    } else if let data = try? JSONSerialization.data(withJSONObject: explain),
                              let e = try? JSONDecoder().decode([String: JSONValue].self, from: data) {
                        FileHandle.standardOutput.write(Data(QueueExplain.checksExplainText(id: id, e).utf8))
                    }
                case "update" where result["head_after"] != nil:
                    let id = result["id"] as? String ?? ""
                    print("\(id) updated onto \(String((result["base_commit"] as? String ?? "").prefix(12))): its branch is at "
                        + "\(String((result["head_after"] as? String ?? "").prefix(12))) (was "
                        + "\(String((result["head_before"] as? String ?? "").prefix(12)))); its checks run again (cortland-ctl queue why \(id)).")
                case "recheck":
                    let id = result["id"] as? String ?? ""
                    print("\(id)'s checks run again (cortland-ctl queue why \(id)).")
                case "integration":
                    let res = jsonValues(result)
                    var views: [[String: JSONValue]]
                    if let item = res["item"]?.objectValue {
                        views = item["integration"]?.objectValue.map { [$0] } ?? []
                    } else {
                        views = (res["integration"]?.arrayValue ?? []).compactMap(\.objectValue)
                    }
                    // Whether cortlandd has gh: without it, Open PR and Update PR can't run.
                    var st: [String: Any] = ["action": "queue_status", "cwd": request["cwd"] ?? ""]
                    if let repo = request["repo"] { st["repo"] = repo }
                    let status = client.send(st)
                    let gh = ((status?["result"] as? [String: Any])?["gh"] as? Bool) ?? true
                    if args.contains("--json") {
                        for i in views.indices { views[i]["next"] = .object(QueueNext.nextStep(views[i], gh: gh)) }
                        printJSONValue(.array(views.map { .object($0) }))
                    } else if views.isEmpty {
                        print("Nothing accepted to publish yet.")
                    } else {
                        let text = views.map { QueueNext.integrationText($0, gh: gh) }.joined(separator: "\n")
                        FileHandle.standardOutput.write(Data(text.utf8))
                    }
                case "overlap":
                    let res = jsonValues(result)
                    let items = res["item"].map { [$0] } ?? res["items"]?.arrayValue ?? []
                    var out: [JSONValue] = []
                    var text = ""
                    func s(_ o: [String: JSONValue], _ k: String) -> String { o[k]?.stringValue ?? "" }
                    for v in items {
                        guard let it = v.objectValue, var one = it["overlap"]?.objectValue, !one.isEmpty else { continue }
                        let o = one
                        one["id"] = it["id"] ?? .string("")
                        out.append(.object(one))
                        text += "\(s(it, "id")) (\(s(it, "title")), \(s(it, "state")))\n"
                        for w in o["with"]?.arrayValue ?? [] {
                            let w = w.objectValue ?? [:]
                            text += "  \(s(w, "text"))\n    \(s(w, "advice"))\n"
                        }
                        if o["summary"] != nil { text += "  \(s(o, "summary"))\n" }
                    }
                    if args.contains("--json") { printJSONValue(.array(out)) }
                    else if out.isEmpty { print("No other open item to compare with.") }
                    else { FileHandle.standardOutput.write(Data(text.utf8)) }
                case "audit":
                    let res = jsonValues(result)
                    if args.contains("--json") { printJSON(result) }
                    else { FileHandle.standardOutput.write(Data(QueueNext.auditText(res).utf8)) }
                    if res["all_clear"]?.boolValue != true { exit(1) }
                case "check-merge":
                    let unit = result["unit"] as? String ?? ""
                    if result["cancelled"] as? Bool == true {
                        print("\(unit)'s merge check was stopped; nothing it found is kept.")
                    } else if result["started"] as? Bool == true {
                        let onto = (result["candidate"] as? [String: Any])?["target_branch"] as? String ?? ""
                        print("\(unit)'s accepted work is being checked with \(onto) (cortland-ctl queue integration \(unit)).")
                    } else {
                        // Ended, or nothing to run: where it stands now, as the panel says it.
                        let loose = unit.hasPrefix("q")
                        var look: [String: Any] = ["action": loose ? "queue_show" : "queue_list", loose ? "id" : "stack": unit,
                                                   "cwd": request["cwd"] ?? "", "refresh": true]
                        if let repo = request["repo"] { look["repo"] = repo }
                        guard let now = client.send(look), now["ok"] as? Bool == true else {
                            fail("The check ended, but the queue couldn't be read again: cortland-ctl queue integration \(unit)")
                        }
                        let res = jsonValues(now["result"] as? [String: Any] ?? [:])
                        let view = loose ? res["item"]?.objectValue?["integration"]?.objectValue ?? [:]
                            : res["integration"]?.arrayValue?.first?.objectValue ?? [:]
                        FileHandle.standardOutput.write(Data(QueueNext.integrationText(view).utf8))
                        let merge = view["candidate"]?.objectValue ?? [:]
                        if args.contains("--wait") ? merge["ready"]?.boolValue != true : merge["state"]?.stringValue == "conflict" {
                            exit(1)
                        }
                    }
                default: printJSON(result)
                }
                for error in result["errors"] as? [String] ?? [] { warn(error) }
                if let note = result["note"] as? String { warn(note) }
                sayClaims(request, result)
            } else if args.prefix(2).elementsEqual(["worktree", "prune"]) {
                if let text = (response["result"] as? [String: Any])?["text"] as? String, !text.isEmpty {
                    print(text)
                }
            }
        } catch let error as CLIError {
            fail(error.message)
        } catch {
            fail(error.localizedDescription)
        }
    }

    /// Expands a leading ~ before the path reaches server-side validation,
    /// which only accepts absolute paths — a quoted `'~/proj'` would otherwise
    /// fail with a misleading error.
    private static func expandTilde(_ path: String) -> String {
        NSString(string: path).expandingTildeInPath
    }

    private static func makeRequest(_ args: [String]) throws -> [String: Any] {
        switch args[0] {
        case "ping":
            return ["action": "ping"]
        case "new-tab":
            let cwd = args.count > 1 ? expandTilde(args[1]) : FileManager.default.currentDirectoryPath
            return ["action": "new_tab", "cwd": cwd]
        case "open-diff":
            guard args.count == 2 else { throw CLIError("open-diff requires a file path") }
            return ["action": "show_diff", "path": expandTilde(args[1]), "old": "", "new": ""]
        case "agent-list": return ["action": "agent_list"]
        case "agent-summary":
            guard args.count <= 2 else { throw CLIError("agent-summary takes at most one pane") }
            var request: [String: Any] = ["action": "agent_summary"]
            if args.count == 2 { request["pane_id"] = args[1] }
            return request
        case "attention": return ["action": "focus_attention"]
        case "open-url":
            guard args.count == 2 else { throw CLIError("open-url requires a link") }
            return ["action": "open_url", "url": args[1]]
        case "agent-ready": return ["action": "agent_ready"]
        case "agent-busy": return ["action": "agent_busy"]
        case "agent-done": return ["action": "agent_done"]
        case "agent-idle": return ["action": "agent_idle"]
        case "pane":
            return try paneRequest(Array(args.dropFirst()))
        case "run":
            return try runRequest(Array(args.dropFirst()))
        case "task":
            return try taskRequest(Array(args.dropFirst()))
        case "proof":
            return try proofRequest(Array(args.dropFirst()))
        case "ask", "report":
            guard args.count >= 2 else { throw CLIError("\(args[0]) requires the text (or - to read it from stdin)") }
            var request: [String: Any] = ["action": "task_\(args[0])"], words = Array(args.dropFirst())
            if args[0] == "report" { takeClaims(&words, &request) }
            if words.isEmpty { throw CLIError("report requires the text, besides --claims") }
            request["text"] = try textArgument(words)
            return request
        case "send":
            guard args.count >= 3 else { throw CLIError("send requires a pane and a message") }
            return ["action": "pane_message", "pane_id": args[1], "text": args.dropFirst(2).joined(separator: " ")]
        case "wait":
            return try waitRequest(Array(args.dropFirst()))
        case "worktree":
            return try worktreeRequest(Array(args.dropFirst()))
        case "verify":
            return try verifyRequest(Array(args.dropFirst()))
        case "approval":
            return try approvalRequest(Array(args.dropFirst()))
        case "queue":
            return try queueRequest(Array(args.dropFirst()))
        default:
            throw CLIError("Unknown command: \(args[0])")
        }
    }

    /// `verify [--pane pane] [--full] [--wait]`: the pane this shell runs in,
    /// unless one is named. `--full`: every check, even where a queue item's
    /// change would run only its verify.toml `narrow` one.
    private static func verifyRequest(_ args: [String]) throws -> [String: Any] {
        var request: [String: Any] = ["action": "verify_run", "wait": false]
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--wait":
                request["wait"] = true
            case "--full":
                request["full"] = true
            case "--pane":
                index += 1
                guard index < args.count else { throw CLIError("--pane requires a pane") }
                request["pane_id"] = args[index]
            default:
                throw CLIError("verify supports only --pane <pane>, --full and --wait")
            }
            index += 1
        }
        if request["pane_id"] == nil, let paneID = ProcessInfo.processInfo.environment["CORTLAND_PANE_ID"] {
            request["pane_id"] = paneID
        }
        return request
    }

    /// `approval list [--pane <pane>]`
    /// `approval accept <id> [--remember file|folder|session]`
    /// `approval reject <id>`
    private static func approvalRequest(_ args: [String]) throws -> [String: Any] {
        guard let subcommand = args.first else {
            throw CLIError("approval requires a subcommand: list | accept <id> | reject <id>")
        }
        switch subcommand {
        case "list":
            var request: [String: Any] = ["action": "approval_list"]
            var index = 1
            while index < args.count {
                switch args[index] {
                case "--pane":
                    index += 1
                    guard index < args.count else { throw CLIError("--pane requires a pane") }
                    request["pane_id"] = args[index]
                default:
                    throw CLIError("Unknown approval list option: \(args[index])")
                }
                index += 1
            }
            return request
        case "accept":
            guard args.count >= 2, let id = Int(args[1]) else {
                throw CLIError("approval accept requires a numeric approval id")
            }
            var request: [String: Any] = ["action": "approval_resolve", "id": id, "accepted": true]
            var index = 2
            while index < args.count {
                switch args[index] {
                case "--remember":
                    index += 1
                    guard index < args.count else { throw CLIError("--remember requires none, file, folder, or session") }
                    request["remember"] = args[index]
                default:
                    throw CLIError("Unknown approval accept option: \(args[index])")
                }
                index += 1
            }
            return request
        case "reject":
            guard args.count == 2, let id = Int(args[1]) else {
                throw CLIError("approval reject requires a numeric approval id")
            }
            return ["action": "approval_resolve", "id": id, "accepted": false]
        default:
            throw CLIError("Unknown approval subcommand: \(subcommand)")
        }
    }

    private static func worktreeRequest(_ args: [String]) throws -> [String: Any] {
        guard let subcommand = args.first else {
            throw CLIError("worktree requires a subcommand: list | remove <branch> | prune")
        }
        switch subcommand {
        case "list":
            var request: [String: Any] = ["action": "worktree_list"]
            var index = 1
            while index < args.count {
                switch args[index] {
                case "--cwd":
                    index += 1
                    guard index < args.count else { throw CLIError("--cwd requires a directory") }
                    request["cwd"] = expandTilde(args[index])
                default:
                    throw CLIError("Unknown worktree list option: \(args[index])")
                }
                index += 1
            }
            return request
        case "remove":
            guard args.count >= 2 else { throw CLIError("worktree remove requires a branch name") }
            var request: [String: Any] = ["action": "worktree_remove", "worktree": args[1]]
            var index = 2
            while index < args.count {
                switch args[index] {
                case "--cwd":
                    index += 1
                    guard index < args.count else { throw CLIError("--cwd requires a directory") }
                    request["cwd"] = expandTilde(args[index])
                case "--force":
                    request["force"] = true
                default:
                    throw CLIError("Unknown worktree remove option: \(args[index])")
                }
                index += 1
            }
            return request
        case "prune":
            var request: [String: Any] = ["action": "worktree_prune"]
            var index = 1
            while index < args.count {
                switch args[index] {
                case "--cwd":
                    index += 1
                    guard index < args.count else { throw CLIError("--cwd requires a directory") }
                    request["cwd"] = expandTilde(args[index])
                default:
                    throw CLIError("Unknown worktree prune option: \(args[index])")
                }
                index += 1
            }
            return request
        default:
            throw CLIError("Unknown worktree subcommand: \(subcommand)")
        }
    }

    private static func paneRequest(_ args: [String]) throws -> [String: Any] {
        guard let subcommand = args.first else { throw CLIError("pane requires a subcommand") }
        switch subcommand {
        case "list":
            return ["action": "pane_list"]
        case "current":
            var request: [String: Any] = ["action": "pane_current"]
            if let paneID = ProcessInfo.processInfo.environment["CORTLAND_PANE_ID"] {
                request["pane_id"] = paneID
            }
            return request
        case "sandbox-info":
            guard args.count <= 2 else { throw CLIError("pane sandbox-info takes at most one pane") }
            var request: [String: Any] = ["action": "pane_sandbox_info"]
            if let paneID = args.count == 2 ? args[1] : ProcessInfo.processInfo.environment["CORTLAND_PANE_ID"] {
                request["pane_id"] = paneID
            }
            return request
        case "split":
            guard args.count >= 2 else { throw CLIError("pane split requires a pane ID") }
            var request: [String: Any] = [
                "action": "pane_split",
                "pane_id": args[1],
                "direction": "right",
                "focus": true,
            ]
            var index = 2
            while index < args.count {
                switch args[index] {
                case "--direction":
                    index += 1
                    guard index < args.count else { throw CLIError("--direction requires right or down") }
                    request["direction"] = args[index]
                case "--cwd":
                    index += 1
                    guard index < args.count else { throw CLIError("--cwd requires a directory") }
                    request["cwd"] = expandTilde(args[index])
                case "--worktree":
                    index += 1
                    guard index < args.count else { throw CLIError("--worktree requires a branch name") }
                    request["worktree"] = args[index]
                case "--no-focus":
                    request["focus"] = false
                case "--sandbox":
                    request["sandbox"] = true
                case "--no-network":
                    request["sandbox"] = true
                    request["sandbox_network"] = false
                case "--name":
                    index += 1
                    guard index < args.count else { throw CLIError("--name requires a name") }
                    request["name"] = args[index]
                case "--exec":
                    let command = Array(args.dropFirst(index + 1))
                    guard !command.isEmpty else { throw CLIError("--exec requires a command") }
                    request["command"] = command
                    index = args.count
                    continue
                default:
                    throw CLIError("Unknown pane split option: \(args[index])")
                }
                index += 1
            }
            return request
        case "rename":
            // No name clears it.
            guard args.count == 2 || args.count == 3 else { throw CLIError("pane rename requires a pane and, optionally, a name") }
            return ["action": "pane_rename", "pane_id": args[1], "name": args.count == 3 ? args[2] : ""]
        case "focus", "close":
            guard args.count == 2 else { throw CLIError("pane \(subcommand) requires a pane ID") }
            return ["action": "pane_\(subcommand)", "pane_id": args[1]]
        case "send-text":
            guard args.count >= 3 else { throw CLIError("pane send-text requires a pane ID and text") }
            return ["action": "pane_send_text", "pane_id": args[1], "text": args.dropFirst(2).joined(separator: " ")]
        case "send-key":
            guard args.count == 3 else { throw CLIError("pane send-key requires a pane ID and key") }
            return ["action": "pane_send_key", "pane_id": args[1], "key": args[2]]
        case "run":
            guard args.count >= 3 else { throw CLIError("pane run requires a pane ID and command text") }
            return ["action": "pane_run", "pane_id": args[1], "text": args.dropFirst(2).joined(separator: " ")]
        case "read":
            guard args.count >= 2 else { throw CLIError("pane read requires a pane ID") }
            var request: [String: Any] = ["action": "pane_read", "pane_id": args[1], "source": "visible"]
            var index = 2
            while index < args.count {
                switch args[index] {
                case "--source":
                    index += 1
                    guard index < args.count else { throw CLIError("--source requires visible or recent") }
                    request["source"] = args[index]
                case "--lines":
                    index += 1
                    guard index < args.count, let lines = Int(args[index]) else { throw CLIError("--lines requires an integer") }
                    request["lines"] = lines
                case "--since":
                    index += 1
                    guard index < args.count else { throw CLIError("--since requires a cursor") }
                    request["since"] = args[index]
                case "--json":
                    request["format"] = "json"
                default:
                    throw CLIError("Unknown pane read option: \(args[index])")
                }
                index += 1
            }
            return request
        default:
            throw CLIError("Unknown pane subcommand: \(subcommand)")
        }
    }

    /// `run [--name n] [--direction right|down] [--cwd dir] [--worktree b] [--focus] [--] command args...`:
    /// a worker beside the calling pane that reports back to it.
    private static func runRequest(_ args: [String]) throws -> [String: Any] {
        guard let paneID = ProcessInfo.processInfo.environment["CORTLAND_PANE_ID"] else {
            throw CLIError("run starts a worker beside the pane it's called from; run it inside a Cortland pane")
        }
        var request: [String: Any] = [
            "action": "pane_split", "pane_id": paneID, "direction": "right", "focus": false, "report": true,
        ]
        var index = 0
        while index < args.count {
            let option = args[index]
            if option == "--" {
                index += 1
                break
            }
            guard option.hasPrefix("--") else { break }
            if option == "--bg" { index += 1; continue }  // always in the background
            if option == "--focus" {
                request["focus"] = true
                index += 1
                continue
            }
            index += 1
            guard index < args.count else { throw CLIError("\(option) requires a value") }
            switch option {
            case "--name": request["name"] = args[index]
            case "--direction": request["direction"] = args[index]
            case "--cwd": request["cwd"] = expandTilde(args[index])
            case "--worktree": request["worktree"] = args[index]
            default: throw CLIError("Unknown run option: \(option)")
            }
            index += 1
        }
        let command = Array(args.dropFirst(index))
        guard !command.isEmpty else { throw CLIError("run requires a command, e.g. run --name tests -- swift test") }
        request["command"] = command
        return request
    }

    /// Message text from the arguments, or from stdin when it's a single "-"
    /// (for long or multi-line text that's awkward to quote).
    /// `proof`: the parts that can't be verified as sent (Proof.hints), said
    /// after "Proof saved.".
    nonisolated(unsafe) static var proofHints: [String] = []

    /// `proof`: what to do about a file the JSON came from (ProofFolder.leftoverNote).
    nonisolated(unsafe) static var proofLeftover: String?

    /// `proof`, its JSON on stdin: checked here, so a mistake is said before
    /// anything is sent.
    private static func proofRequest(_ args: [String]) throws -> [String: Any] {
        guard args.isEmpty || args == ["-"] else {
            throw CLIError("proof reads its JSON on stdin. " + ProofFolder.instruction)
        }
        if isatty(STDIN_FILENO) != 0 {
            throw CLIError("proof reads its JSON on stdin, e.g. echo '{\"summary\": \"…\", \"parts\": [ … ]}' | "
                           + "cortland-ctl proof (see cortland-ctl --help). " + ProofFolder.instruction)
        }
        let json = FileHandle.standardInput.readData(ofLength: 1024 * 1024)
        let p: Proof.Submission
        do {
            p = try Proof.parse(json)
        } catch {
            throw CLIError("proof: \(error)")
        }
        // What can't be verified as sent: said once it's saved (it's still sent).
        proofHints = Proof.hints(p)
        proofLeftover = ProofFolder.leftoverNote(input: STDIN_FILENO)
        var body = Proof.toJSON(p)
        body.removeValue(forKey: "atMs")
        guard let data = try? JSONEncoder().encode(JSONValue.object(body)),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            throw CLIError("proof: couldn't encode it")
        }
        // The JSON as it came, for the card's link to it: base64, as it may be UTF-16.
        return ["action": "task_proof", "proof": object, "sent": json.base64EncodedString()]
    }

    static func proofLines(_ result: [String: Any]) -> [String] {
        var out = [(result["task"] as? String).map { "Proof saved with task \($0)." } ?? "Proof saved."]
        let commands = result["commands"] as? Int ?? 0
        if commands > 0 {
            out.append(commands == 1 ? "Cortland is running its command; the output goes on the card."
                                     : "Cortland is running its \(commands) commands; the output goes on the card.")
        }
        let shots = result["screenshots"] as? Int ?? 0
        if shots > 0 {
            out.append(shots == 1 ? "Cortland is taking its screenshots; they go on the card."
                                  : "Cortland is taking the screenshots for its \(shots) parts; they go on the card.")
        }
        if !proofHints.isEmpty {
            out.append("Not verifiable as sent (shown on the card, but not counted as verified):")
            out += proofHints.map { "  - " + $0 }
        }
        if let proofLeftover { out.append(proofLeftover) }
        return out
    }

    static func proofWarnings(_ result: [String: Any]) -> [String] {
        var out: [String] = []
        if let why = result["screenshotsNote"] as? String, !why.isEmpty { out.append("No screenshots: \(why)") }
        let skipped = result["skipped"] as? Int ?? 0
        if skipped > 0 {
            out.append("\(skipped) command(s) over the limit of \(result["maxCommands"] as? Int ?? 0) won't run, "
                       + "and their parts count as unproven")
        }
        return out
    }

    /// `queue …` (docs/queue.md, "Which queue"): every request names the
    /// repository by this shell's directory, or by --repo <path> (anywhere
    /// after queue). Phase 1: add, new, list, show, ready, unready, drop,
    /// order; phase 2: start, stop, status, resume; phase 4: answer,
    /// escalate, draft, overrule, set-lead.
    static func queueRequest(_ input: [String]) throws -> [String: Any] {
        var args = input
        var request: [String: Any] = ["cwd": FileManager.default.currentDirectoryPath]
        if let at = args.firstIndex(of: "--repo") {
            guard at + 1 < args.count, !args[at + 1].isEmpty else { throw CLIError("--repo requires the repository's folder") }
            let raw = expandTilde(args[at + 1])
            let absolute = raw.hasPrefix("/") ? raw : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(raw)
            request["repo"] = cleanPath(absolute)
            args.removeSubrange(at...(at + 1))
        }
        let sub = args.first ?? ""
        func needId(_ what: String) throws {
            guard args.count >= 2, !args[1].hasPrefix("--") else { throw CLIError("queue \(sub) requires \(what)") }
            request["id"] = args[1]
        }
        switch sub {
        case "add":
            request["action"] = "queue_add"
            var words: [String] = []
            var after: [String] = []
            var index = 1
            while index < args.count {
                let a = args[index]
                func value() throws -> String {
                    index += 1
                    guard index < args.count else { throw CLIError("\(a) requires a value") }
                    return args[index]
                }
                func commaList(_ key: String) throws {
                    var list = request[key] as? [String] ?? []
                    list += try value().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    request[key] = list
                }
                switch a {
                case "--file":
                    let path = expandTilde(try value())
                    let data = path == "-" ? FileHandle.standardInput.readDataToEndOfFile() : FileManager.default.contents(atPath: path)
                    guard let data, let text = String(data: data, encoding: .utf8) else {
                        throw CLIError(path == "-" ? "Couldn't read stdin" : "Couldn't read \(path)")
                    }
                    request["text"] = text
                case "--title": request["title"] = try value()
                case "--after":
                    after += try value().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                case "--after-mode": request["after_mode"] = try value()
                case "--paths": try commaList("paths")
                case "--worker": request["worker"] = try value()
                case "--done-when": request["done_when"] = try value()
                case "--fix-of": request["fix_of"] = try value()
                case "--test": try commaList("tests")
                case "--distinct", "--uncertain": request[String(a.dropFirst(2))] = try value()
                case "--check": request["check"] = true
                case "--ready": request["ready"] = true
                default:
                    if a.hasPrefix("--") { throw CLIError("Unknown queue add option: \(a)") }
                    words.append(a)
                }
                index += 1
            }
            if !after.isEmpty { request["after"] = after }
            if !words.isEmpty {
                if request["text"] != nil { throw CLIError("queue add takes a spec or --file, not both") }
                request["text"] = try textArgument(words)
            }
            if request["text"] == nil { throw CLIError("queue add requires the spec (or - to read it from stdin), or --file") }
        case "propose":
            // A plan for the person to preview in the queue panel and add (docs/queue.md, "Proposed plans").
            request["action"] = "queue_propose"
            var words: [String] = []
            var index = 1
            while index < args.count {
                let a = args[index]
                if a == "--file" {
                    index += 1
                    guard index < args.count else { throw CLIError("--file requires a value") }
                    let path = expandTilde(args[index])
                    let data = path == "-" ? FileHandle.standardInput.readDataToEndOfFile() : FileManager.default.contents(atPath: path)
                    guard let data, let text = String(data: data, encoding: .utf8) else {
                        throw CLIError(path == "-" ? "Couldn't read stdin" : "Couldn't read \(path)")
                    }
                    request["text"] = text
                } else if a.hasPrefix("--") {
                    throw CLIError("Unknown queue propose option: \(a) (the plan's fields go in its front matter)")
                } else {
                    words.append(a)
                }
                index += 1
            }
            if !words.isEmpty {
                if request["text"] != nil { throw CLIError("queue propose takes a plan or --file, not both") }
                request["text"] = try textArgument(words)
            }
            if request["text"] == nil { throw CLIError("queue propose requires the plan: --file plan.md, or - to read it from stdin") }
        case "proposal":
            // Yours, as the panel's Add, Change and Discard.
            let verb = args.count > 1 ? args[1] : ""
            guard ["add", "change", "discard"].contains(verb) else {
                throw CLIError("queue proposal requires add, change or discard and the proposal id (p\u{2026})")
            }
            guard args.count >= 3, !args[2].hasPrefix("--") else {
                throw CLIError("queue proposal \(verb) requires the proposal id (p\u{2026})")
            }
            request["action"] = "queue_proposal_" + verb
            request["id"] = args[2]
            if verb == "discard" {
                if args.count > 3 { throw CLIError("queue proposal discard takes one id") }
            } else if verb == "change" {
                if args.count > 3 { request["text"] = try textArgument(Array(args[3...])) }
            } else {
                var index = 3
                while index < args.count {
                    let a = args[index]
                    func value() throws -> String {
                        index += 1
                        guard index < args.count else { throw CLIError("\(a) requires a value") }
                        return args[index]
                    }
                    switch a {
                    case "--mode": request["mode"] = try value()
                    case "--worker": request["worker"] = try value()
                    case "--review-by": request["review_by"] = try value()
                    case "--review": request["review"] = try value()
                    case "--after-mode": request["after_mode"] = try value()
                    case "--unsandboxed": request["sandbox"] = false
                    case "--ready": request["ready"] = true
                    default: throw CLIError("Unknown queue proposal add option: \(a)")
                    }
                    index += 1
                }
            }
        case "list" where args.contains("--all"):
            // Every repository with open work, whichever this folder is in.
            guard args.dropFirst().allSatisfy({ $0 == "--all" || $0 == "--json" }) else {
                throw CLIError("queue list --all supports only --json")
            }
            if request["repo"] != nil { throw CLIError("queue list takes --repo or --all, not both") }
            return ["action": "queue_overview"]
        case "list":
            request["action"] = "queue_list"
            var index = 1
            while index < args.count {
                let a = args[index]
                if a == "--json" {
                } else if a == "--refresh" {
                    request["refresh"] = true
                } else if (a == "--state" || a == "--stack") && index + 1 < args.count {
                    index += 1
                    request[String(a.dropFirst(2))] = args[index]
                } else {
                    throw CLIError("queue list supports only --state S, --stack s…, --refresh, --json and --all")
                }
                index += 1
            }
        case "overlap":
            // What else in the queue touches the same files (docs/queue.md,
            // "Overlapping work"): every open item's, or one's.
            request["action"] = "queue_list"
            for a in args.dropFirst() {
                if a == "--json" { continue }
                if a.hasPrefix("--") || request["id"] != nil {
                    throw CLIError("queue overlap supports only [item id] and --json")
                }
                request["action"] = "queue_show"
                request["id"] = a
            }
        case "show":
            request["action"] = "queue_show"
            try needId("an item id")
            for a in args.dropFirst(2) {
                guard a == "--refresh" else { throw CLIError("queue show supports only --refresh") }
                request["refresh"] = true
            }
        case "integration":
            // The next step for each stack's (or loose item's) accepted work,
            // from its integration view: text, or with --json the views, each
            // with its `next`. A stack id or an item id narrows it to that one.
            request["action"] = "queue_list"
            for a in args.dropFirst() {
                if a == "--json" { continue }
                if a == "--refresh" {
                    request["refresh"] = true
                } else if !a.hasPrefix("--") && request["id"] == nil && request["stack"] == nil {
                    if a.hasPrefix("q") {
                        request["action"] = "queue_show"
                        request["id"] = a
                    } else {
                        request["stack"] = a
                    }
                } else {
                    throw CLIError("queue integration supports only [stack or item id], --refresh and --json")
                }
            }
        case "audit":
            // Whether every accepted revision reached origin's default branch. Reads only.
            request["action"] = "queue_audit"
            for a in args.dropFirst() {
                if a == "--json" { continue }
                if a.hasPrefix("--") || request["id"] != nil {
                    throw CLIError("queue audit supports only [stack or item id] and --json")
                }
                request["id"] = a
            }
        case "check-merge":
            // The accepted work's checks combined with its target as it is
            // now. Publishes and merges nothing.
            request["action"] = "queue_merge_check"
            try needId("a stack or item id")
            for a in args.dropFirst(2) {
                if a == "--wait" { request["wait"] = true }
                else if a == "--cancel" { request["cancel"] = true }
                else { throw CLIError("queue check-merge supports only --wait and --cancel") }
            }
            if request["wait"] != nil && request["cancel"] != nil {
                throw CLIError("queue check-merge takes --wait or --cancel, not both")
            }
        case "why":
            // Why its checks came to what they did, and what to do next: the
            // checks_explain queue show has, as text, or with --json the object.
            request["action"] = "queue_show"
            try needId("an item id")
            for a in args.dropFirst(2) where a != "--json" { throw CLIError("queue why supports only --json") }
        case "recheck":
            request["action"] = "queue_recheck"
            try needId("an item id")
            if args.count > 2 { throw CLIError("queue recheck takes one id") }
        case "update":
            // Update onto its base branch and recheck: only what `queue why`
            // offers, with the commits it showed; without them, those it shows now.
            request["action"] = "queue_update_base"
            try needId("an item id")
            var index = 2
            while index < args.count {
                let a = args[index]
                guard (a == "--expect-head" || a == "--expect-onto") && index + 1 < args.count else {
                    throw CLIError("queue update supports only --expect-head <commit> and --expect-onto <commit>")
                }
                request[a == "--expect-head" ? "expect_head" : "expect_onto"] = args[index + 1]
                index += 2
            }
        case "ready", "unready", "resume", "accept", "decide":
            request["action"] = "queue_" + sub
            try needId(sub == "ready" ? "an item or stack id" : "an item id")
            // --for <key>: from the item's lead, a verdict it was given.
            if sub == "accept" && args.count > 2 && args[2] == "--for" {
                if args.count < 5 { throw CLIError("queue accept --for takes the verdict's key, then why it's done") }
                request["for"] = args[3]
                request["text"] = try textArgument(Array(args.dropFirst(4)))
                break
            }
            if args.count > 2 { throw CLIError("queue \(sub) takes one id") }
        case "retry":
            request["action"] = "queue_retry"
            try needId("an item id")
            for a in args.dropFirst(2) {
                guard a == "--unsandboxed" else { throw CLIError("queue retry supports only --unsandboxed") }
                request["unsandboxed"] = true
            }
        case "allow":
            request["action"] = "queue_allow"
            try needId("an item id and a path")
            if args.count != 3 { throw CLIError("queue allow takes an item id and one path") }
            request["path"] = URL(fileURLWithPath: args[2]).standardizedFileURL.path
        case "send-back":
            request["action"] = "queue_send_back"
            try needId("an item id and your feedback")
            if args.count < 3 { throw CLIError("queue send-back requires your feedback (or - to read it from stdin)") }
            // --for <key>: from the item's lead, a verdict it was given.
            if args[2] == "--for" {
                if args.count < 5 { throw CLIError("queue send-back --for takes the verdict's key, then the feedback") }
                request["for"] = args[3]
                args.removeSubrange(2...3)
            }
            request["text"] = try textArgument(Array(args.dropFirst(2)))
        case "verdict":
            // The item's reviewer's, from its pane: accept | follow_ups | send_back | needs_you.
            request["action"] = "queue_verdict"
            try needId("an item id, a verdict and its text")
            if args.count < 4 {
                throw CLIError("queue verdict requires the verdict (accept | follow_ups | send_back | needs_you) and its "
                    + "text (or - to read it from stdin)")
            }
            request["verdict"] = args[2]
            var words = Array(args.dropFirst(3))
            takeClaims(&words, &request)
            if words.isEmpty { throw CLIError("queue verdict requires its text, besides --claims") }
            request["text"] = try textArgument(words)
        case "answer", "escalate":
            // The item's lead's, from its pane: the answer goes to the worker, an
            // escalation hands the question to the person.
            request["action"] = "queue_" + sub
            try needId(sub == "answer" ? "an item id and the answer" : "an item id and why it's the person's")
            if args.count < 3 {
                throw CLIError(sub == "answer" ? "queue answer requires the answer (or - to read it from stdin)"
                    : "queue escalate requires why it's the person's to decide (or - to read it from stdin)")
            }
            // --for <key>: the question it replies to, as the lead was given it.
            if args[2] == "--for" {
                if args.count < 5 { throw CLIError("queue \(sub) --for takes the question's key, then the text") }
                request["for"] = args[3]
                args.removeSubrange(2...3)
            }
            if sub == "answer" {
                request["text"] = try textArgument(Array(args.dropFirst(2)))
                break
            }
            // --reply: what the lead proposes the person sends, apart from why.
            var why: [String] = []
            var index = 2
            while index < args.count {
                if args[index] != "--reply" {
                    why.append(args[index])
                    index += 1
                    continue
                }
                if index + 1 >= args.count || request["reply"] != nil {
                    throw CLIError("queue escalate takes one --reply <text>, the reply you propose the person sends")
                }
                request["reply"] = args[index + 1]
                index += 2
            }
            if why.isEmpty { throw CLIError("queue escalate requires why it's the person's to decide, besides --reply") }
            request["text"] = try textArgument(why)
        case "draft":
            // From the pane Cortland asked (Ask an agent): a draft of the person's
            // answer, into their answer box; never to the worker.
            request["action"] = "queue_draft"
            try needId("an item id and the answer")
            var answer: [String] = []
            var index = 2
            while index < args.count {
                let a = args[index]
                if (a == "--why" || a == "--yours") && index + 1 < args.count {
                    request[String(a.dropFirst(2))] = args[index + 1]
                    index += 2
                    continue
                }
                if a.hasPrefix("--") { throw CLIError("queue draft supports only --why <text> and --yours <text>") }
                answer.append(a)
                index += 1
            }
            if !answer.isEmpty { request["text"] = try textArgument(answer) }
            if request["text"] == nil && request["yours"] == nil {
                throw CLIError("queue draft requires the answer with --why \"<what settles it>\", or --yours \"<why it's the "
                    + "person's, and the trade-off>\"")
            }
        case "overrule":
            request["action"] = "queue_overrule"
            try needId("an item id and your correction")
            if args.count < 3 { throw CLIError("queue overrule requires your correction (or - to read it from stdin)") }
            request["text"] = try textArgument(Array(args.dropFirst(2)))
        case "set-lead":
            // Yours: hand the stack (and its unfinished items) to another agent's pane, or none.
            request["action"] = "queue_set_lead"
            try needId("an item or stack id and a pane (or none)")
            if args.count != 3 { throw CLIError("queue set-lead takes an item or stack id and one pane (or none)") }
            request["pane"] = args[2]
        case "drop":
            request["action"] = "queue_drop"
            try needId("an item or stack id")
            for a in args.dropFirst(2) {
                guard a == "--remove-worktree" else { throw CLIError("queue drop supports only --remove-worktree") }
                request["remove_worktree"] = true
            }
        case "new":
            if args.count > 1 { throw CLIError("queue new takes no arguments") }
            request["action"] = "queue_template"
        case "order":
            request["action"] = "queue_order"
            let ids = args.dropFirst().flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
                .filter { !$0.isEmpty }
            if ids.isEmpty { throw CLIError("queue order requires item ids in their new order") }
            request["ids"] = ids
        case "start", "stop", "status":
            if args.count > 1 { throw CLIError("queue \(sub) takes no arguments") }
            request["action"] = "queue_" + sub
        default:
            throw CLIError("queue requires a subcommand: add | propose | proposal | list | show | why | ready | unready | resume | accept | "
                + "send-back | decide | retry | allow | recheck | update | verdict | answer | escalate | overrule | draft | set-lead | drop | "
                + "order | new | start | stop | status")
        }
        return request
    }

    /// An absolute path without "." or ".." parts or doubled slashes (as Qt's
    /// QDir::cleanPath, which the Linux cortland-ctl uses for --repo).
    static func cleanPath(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    private static func textArgument(_ words: [String]) throws -> String {
        if words == ["-"] {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let text = String(data: data, encoding: .utf8) else { throw CLIError("Couldn't read stdin") }
            return text
        }
        return words.joined(separator: " ")
    }

    /// `--claims <file | ->` out of a report's or verdict's words, into the
    /// request: the list is sent as it is, and cortlandd says what's wrong with it.
    /// One that can't be read is left out and said so here: the text still goes.
    private static func takeClaims(_ words: inout [String], _ request: inout [String: Any]) {
        guard let at = words.firstIndex(of: "--claims") else { return }
        let path = at + 1 < words.count ? words[at + 1] : ""
        words.removeSubrange(at..<min(at + 2, words.count))
        let most = 64 * 1024
        var why = "", json = Data()
        if path.isEmpty {
            why = "--claims needs a file, or - for stdin"
        } else if path == "-" && words == ["-"] {
            why = "the text and the list can't both come from stdin"
        } else {
            do {
                let file = path == "-" ? FileHandle.standardInput : try FileHandle(forReadingFrom: URL(fileURLWithPath: expandTilde(path)))
                while json.count <= most, let more = try file.read(upToCount: most + 1 - json.count), !more.isEmpty { json += more }
                if json.count > most { why = "it's over 64 KiB" }
            } catch {
                why = "couldn't read \(path): \(error.localizedDescription)"
            }
        }
        if why.isEmpty { request["claims"] = String(decoding: json, as: UTF8.self) } else { warn("The --claims list isn't sent: \(why)") }
    }

    /// What cortlandd made of that list, after the text went.
    private static func sayClaims(_ request: [String: Any], _ result: [String: Any]?) {
        guard request["claims"] != nil else { return }
        if result?["claims"] == nil { return warn("The --claims list wasn't taken: the running Cortland doesn't know it") }
        if let note = result?["claims_note"] as? String { warn(note) }
    }

    private static func taskRequest(_ args: [String]) throws -> [String: Any] {
        switch args.first {
        case "new":
            var request: [String: Any] = ["action": "task_new"]
            var words: [String] = []
            var index = 1
            while index < args.count {
                if args[index] == "--title" {
                    guard index + 1 < args.count else { throw CLIError("--title requires a value") }
                    request["name"] = args[index + 1]
                    index += 2
                } else {
                    words.append(args[index])
                    index += 1
                }
            }
            guard !words.isEmpty else {
                throw CLIError("task new requires the person's request, word for word (or - to read it from stdin)")
            }
            request["text"] = try textArgument(words)
            return request
        case "spawn":
            guard args.count >= 2 else { throw CLIError("task spawn requires a task id") }
            var request: [String: Any] = ["action": "task_spawn", "task": args[1]]
            var index = 2
            while index < args.count {
                let option = args[index]
                if option == "--" {
                    index += 1
                    break
                }
                guard option.hasPrefix("--") else { break }
                if option == "--brief" || option == "--no-brief" {
                    request["brief"] = option == "--brief"
                    index += 1
                    continue
                }
                if option == "--headless" || option == "--pane" {
                    request["headless"] = option == "--headless"
                    index += 1
                    continue
                }
                index += 1
                guard index < args.count else { throw CLIError("\(option) requires a value") }
                switch option {
                case "--role": request["role"] = args[index]
                case "--part": request["text"] = args[index]
                case "--done-when": request["done_when"] = args[index]
                case "--name": request["name"] = args[index]
                case "--direction": request["direction"] = args[index]
                case "--cwd": request["cwd"] = expandTilde(args[index])
                case "--worktree": request["worktree"] = args[index]
                default: throw CLIError("Unknown task spawn option: \(option)")
                }
                index += 1
            }
            let command = Array(args.dropFirst(index))
            guard !command.isEmpty else { throw CLIError("task spawn requires a command, e.g. -- codex") }
            request["command"] = command
            return request
        case "status":
            var request: [String: Any] = ["action": "task_status"]
            if args.count > 1 { request["task"] = args[1] }
            return request
        case "note":
            guard args.count >= 3 else { throw CLIError("task note requires a task id and the note") }
            return ["action": "task_note", "task": args[1], "text": try textArgument(Array(args.dropFirst(2)))]
        case "accept":
            guard args.count >= 2 else { throw CLIError("task accept requires a worker id") }
            return ["action": "task_accept", "pane_id": args[1], "text": args.dropFirst(2).joined(separator: " ")]
        case "close":
            guard args.count >= 2 else { throw CLIError("task close requires a worker id") }
            if let unknown = args.dropFirst(2).first(where: { $0 != "--force" }) {
                throw CLIError("task close supports only --force, not \(unknown)")
            }
            return ["action": "task_close", "pane_id": args[1], "force": args.dropFirst(2).contains("--force")]
        case "done":
            guard args.count >= 2 else { throw CLIError("task done requires a task id") }
            var request: [String: Any] = ["action": "task_done", "task": args[1], "force": false]
            var index = 2
            while index < args.count {
                if args[index] == "--force" {
                    request["force"] = true
                    index += 1
                } else if args[index] == "--summary", index + 1 < args.count {
                    request["text"] = args[index + 1]
                    index += 2
                } else {
                    throw CLIError("task done supports only --summary <text> and --force")
                }
            }
            return request
        default:
            throw CLIError("task requires a subcommand: new | spawn | status | note | accept | close | done")
        }
    }

    private static func waitRequest(_ args: [String]) throws -> [String: Any] {
        if args.first == "children" {
            var request: [String: Any] = ["action": "wait_children", "timeout_ms": 30_000]
            var index = 1
            while index < args.count {
                if args[index] == "--timeout", index + 1 < args.count, let timeout = Int(args[index + 1]) {
                    request["timeout_ms"] = timeout
                    index += 2
                } else if args[index] == "--pane", index + 1 < args.count {
                    request["pane_id"] = args[index + 1]
                    index += 2
                } else if args[index] == "any" {  // reads naturally: wait children any
                    index += 1
                } else {
                    throw CLIError("wait children supports only --timeout <milliseconds> and --pane <pane>")
                }
            }
            return request
        }
        guard args.count >= 3 else { throw CLIError("wait requires agent-status/output, a pane ID, and a value") }
        var request: [String: Any] = ["pane_id": args[1], "timeout_ms": 30_000]
        switch args[0] {
        case "agent-status":
            request["action"] = "wait_agent_status"
            request["status"] = args[2]
        case "output":
            request["action"] = "wait_output"
            request["match"] = args[2]
        default:
            throw CLIError("Unknown wait target: \(args[0])")
        }
        var index = 3
        while index < args.count {
            guard args[index] == "--timeout", index + 1 < args.count, let timeout = Int(args[index + 1]) else {
                throw CLIError("wait supports only --timeout <milliseconds>")
            }
            request["timeout_ms"] = timeout
            index += 2
        }
        return request
    }

    /// `wait event`: blocks until the next event (optionally narrowed by pane
    /// and type) and prints it as one JSON line — the CLI twin of the MCP
    /// cortland_wait_event tool. Subscribes without the backlog replay, so only
    /// events emitted after the call starts can satisfy the wait. Exits 1 on
    /// timeout, matching the other `wait` verbs.
    private static func runWaitEvent(_ options: [String], client: CortlandIPCClient) {
        var request: [String: Any] = ["action": "events", "backlog": false]
        var timeoutMS = 30_000
        var index = 0
        while index < options.count {
            switch options[index] {
            case "--pane":
                index += 1
                guard index < options.count else { fail("--pane requires a pane id") }
                request["pane_id"] = options[index]
            case "--type":
                index += 1
                guard index < options.count else { fail("--type requires an event type") }
                request["type"] = options[index]
            case "--timeout":
                index += 1
                guard index < options.count, let timeout = Int(options[index]) else {
                    fail("--timeout requires milliseconds")
                }
                timeoutMS = timeout
            default:
                fail("Unknown wait event option: \(options[index])")
            }
            index += 1
        }

        var matched: Data?
        let outcome = client.waitForLine(request, timeoutMS: timeoutMS) { line in
            // A rejection (bad pane, too many subscribers) comes instead of hello.
            if let error = CortlandIPCClient.rejection(in: line) { fail(error) }
            // The hello connection marker always arrives first; everything
            // after it is a live event the server already filtered.
            guard let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  (event["type"] as? String) != "hello" else { return false }
            matched = line
            return true
        }
        switch outcome {
        case .matched:
            if let matched { FileHandle.standardOutput.write(matched) }
        case .timedOut:
            exit(1)
        case .disconnected:
            fail("Cortland is not responding")
        }
    }

    /// One status line now; with --follow, another whenever it changes (woken
    /// by Cortland's events, and every few seconds for edits waiting for
    /// review). While Cortland isn't running it says so and keeps trying, so a
    /// bar's long-running module never has to be restarted.
    private static func runStatus(_ options: [String], client: CortlandIPCClient) -> Never {
        var follow = false
        for option in options {
            guard option == "--follow" else { fail("Unknown status option: \(option)") }
            follow = true
        }
        var last = ""
        func report() -> Bool {
            let response = client.send(["action": "status_summary"])
            let running = response?["ok"] as? Bool == true
            let line = BarStatus.line(BarStatus.render(
                summary: response?["result"] as? [String: Any] ?? [:], running: running))
            if line != last {
                FileHandle.standardOutput.write(Data(line.utf8))
                last = line
            }
            return running
        }
        guard follow else {
            _ = report()
            exit(0)
        }
        while true {
            guard report() else {
                sleep(3)
                continue
            }
            // An event wakes us to refresh at once. A refusal ({"ok":false},
            // say too many subscribers) or a dropped connection would come back
            // at once too, so wait before trying again rather than spin.
            var refused = false
            let outcome = client.waitForLine(["action": "events", "backlog": false], timeoutMS: 3000) { line in
                guard let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      !event.isEmpty else { return false }
                if let ok = event["ok"] as? Bool, !ok { refused = true }
                return event["type"] as? String != "hello"
            }
            if case .disconnected = outcome { refused = true }
            if refused { sleep(3) }
        }
    }

    /// This cortland-ctl's build, as cortlandd's `ping` names its own: the
    /// Info.plist of the app it ships in (through the /usr/local/bin symlink).
    /// Empty when it isn't in an app (a `swift build` product).
    private static func ownBuildID() -> String {
        let environment = ProcessInfo.processInfo.environment
        if let id = environment["CORTLAND_DAEMON_BUILD_ID"], !id.isEmpty { return id }
        var size = UInt32(0)
        _ = _NSGetExecutablePath(nil, &size)
        var raw = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&raw, &size) == 0,
              let real = realpath(raw, nil) else { return "" }
        defer { free(real) }
        let macOS = URL(fileURLWithPath: String(cString: real)).deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents",
              let bundle = Bundle(url: contents.deletingLastPathComponent()) else { return "" }
        let id = DaemonBuild.id(environment: [:], bundle: bundle)
        return id == "dev" ? "" : id
    }

    private static func shouldPrintJSON(_ args: [String]) -> Bool {
        args.first == "pane" && args.count > 1 && ["list", "current", "split", "focus", "rename"].contains(args[1])
    }

    private static func printCompactJSON(_ value: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return }
        print(string)
    }

    /// A JSON object as JSONValue (what CortlandDaemonProtocol's helpers take).
    private static func jsonValues(_ object: [String: Any]) -> [String: JSONValue] {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let v = try? JSONDecoder().decode([String: JSONValue].self, from: data) else { return [:] }
        return v
    }

    private static func printJSONValue(_ value: JSONValue) {
        guard let data = try? JSONEncoder().encode(value), let any = try? JSONSerialization.jsonObject(with: data) else { return }
        printJSON(any)
    }

    private static func printJSON(_ value: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return }
        print(string)
    }

    // MARK: - Help

    /// Commands whose next word is a subcommand.
    private static let groups: Set<String> = ["pane", "task", "queue", "wait", "worktree", "approval"]

    /// The command `args` asks the help of ([] for all of it), or nil when it
    /// asks for none: --help or -h right after a command or its subcommand, or
    /// as the whole text of one that sends text. Not in what's meant for
    /// another program: after run's, task spawn's or --exec's command, or in
    /// the text of pane send-text and pane run.
    private static func helpAsked(_ input: [String]) -> [String]? {
        func isHelp(_ word: String) -> Bool { word == "--help" || word == "-h" }
        var args = input
        if isHelp(args[0]) || args[0] == "help" { return [] }
        if args[0] == "queue" { args = without(["--repo"], args) }
        let sub = args.count > 1 ? args[1] : ""
        let depth = args[0] == "queue" && sub == "proposal" ? 3 : groups.contains(args[0]) ? 2 : 1
        if let at = args.indices.dropFirst().prefix(depth).first(where: { isHelp(args[$0]) }) { return Array(args[..<at]) }

        let text: [String]
        switch (args[0], sub) {
        case ("ask", _): text = Array(args.dropFirst())
        case ("report", _): text = without(["--claims"], Array(args.dropFirst()))
        case ("send", _): text = Array(args.dropFirst(2))
        case ("task", "new"): text = without(["--title"], Array(args.dropFirst(2)))
        case ("task", "note"), ("task", "accept"), ("pane", "rename"): text = Array(args.dropFirst(3))
        case ("queue", "add"):
            text = without(["--file", "--title", "--after", "--after-mode", "--paths", "--worker", "--done-when", "--fix-of",
                            "--test", "--distinct", "--uncertain"], args.dropFirst(2).filter { $0 != "--check" && $0 != "--ready" })
        case ("queue", "propose"): text = without(["--file"], Array(args.dropFirst(2)))
        case ("queue", "proposal"): text = sub == "proposal" && args.count > 2 && args[2] == "change" ? Array(args.dropFirst(4)) : []
        case ("queue", "verdict"): text = without(["--claims"], Array(args.dropFirst(4)))
        case ("queue", "answer"), ("queue", "escalate"), ("queue", "send-back"), ("queue", "accept"), ("queue", "overrule"),
             ("queue", "draft"):
            text = without(["--for", "--reply", "--why", "--yours"], Array(args.dropFirst(3)))
        default: text = []
        }
        return text.count == 1 && isHelp(text[0]) ? Array(args.prefix(groups.contains(args[0]) ? 2 : 1)) : nil
    }

    /// `words` without these options and the value after each.
    private static func without(_ options: Set<String>, _ words: [String]) -> [String] {
        var out: [String] = []
        var index = 0
        while index < words.count {
            if options.contains(words[index]) {
                index += 2
            } else {
                out.append(words[index])
                index += 1
            }
        }
        return out
    }

    /// `command`'s part of the usage text (a command, or one and its
    /// subcommand); all of it when it has none of its own.
    private static func help(for command: [String]) -> String {
        guard let name = command.first else { return usage }
        let lines = usage.components(separatedBy: "\n")
        // An entry: a line two spaces in, and the deeper ones under it.
        var entries: [[String]] = []
        for line in lines.dropFirst() {
            if line.hasPrefix("   "), !entries.isEmpty { entries[entries.count - 1].append(line) } else { entries.append([line]) }
        }
        let named = entries.map { commands(inEntry: $0[0]) }
        func part(_ matches: ((command: String, sub: String)) -> Bool) -> [String] {
            var out: [String] = []
            var shares = false  // the entry before has its description in this one
            for (entry, names) in zip(entries, named) where names.contains(where: matches) || shares {
                out += entry
                // Queue commands listed together have one description, under the last.
                shares = names.first?.command == "queue" && entry.count == 1 && !entry[0].dropFirst(2).contains("  ")
            }
            return out
        }
        var found = command.count > 1 ? part { $0.command == name && $0.sub == command[1] } : []
        if found.isEmpty { found = part { $0.command == name } }
        return found.isEmpty ? usage : ([lines[0]] + found).joined(separator: "\n")
    }

    /// The commands an entry's first line is for, such as "pane focus|close
    /// <pane>" or "ask <text | -> | report <text | ->".
    private static func commands(inEntry line: String) -> [(command: String, sub: String)] {
        var parts = [""]
        var depth = 0
        for c in line {
            if c == "<" || c == "[" { depth += 1 }
            if c == ">" || c == "]" { depth -= 1 }
            if c == "|" && depth == 0 && parts[parts.count - 1].hasSuffix(" ") { parts.append("") } else { parts[parts.count - 1].append(c) }
        }
        let words = parts.map { $0.split(separator: " ").map(String.init) }
        guard let first = words[0].first else { return [] }
        guard groups.contains(first) else { return words.compactMap { $0.first.map { (command: $0, sub: "") } } }
        return words.flatMap { part in
            ((part.first == first ? part.dropFirst().first : part.first) ?? "").split(separator: "|").map { (command: first, sub: String($0)) }
        }
    }

    private static let usage = """
        Usage: cortland-ctl <command>
          ping | new-tab [cwd] | open-diff <file>
          agent-ready | agent-busy | agent-done | agent-idle
          agent-list                                       fleet status for every agent pane as JSON
          agent-summary [pane]                             detailed status (title, repo, last message, question) as JSON
          status [--follow]                                agents working and needing you, as Waybar-style JSON
                                                           (one line; --follow prints a line per change)
          attention                                        raise Cortland on the next agent needing you
          open-url <url>                                   open an http or https link in your browser
          Every <pane> takes a pane id, a short id (482 or #482, shown on the tab
          or the pane's header), a pane's name, or the title of a tab with one pane.
          pane list | current
          pane split <pane> [--direction right|down] [--cwd dir] [--worktree branch] [--name name] [--no-focus]
                     [--sandbox] [--no-network] [--exec command args...]
                              --sandbox (experimental): the new pane can write only its
                              repository or worktree, temporary folders, caches and agent
                              state, and can't read credentials such as ~/.ssh
                              --no-network also cuts it off from the network (implies --sandbox)
          pane sandbox-info [pane]                         whether a pane is sandboxed, its network, and what
                                                           it can reach (mounts), as JSON
                              a mount's mode is rw, ro, or none for a path it can't
                              read or write (Linux has no none: it leaves those out);
                              the closest listed folder above a path decides
                              network_mode is open, listed (only the hosts in
                              allow_hosts) or offline
                              refused_hosts: the hosts its sandbox refused, each with
                              its port, how often, and the config.toml line that would
                              allow it (only the person can add it)
          pane rename <pane> [name]                        name a pane; no name clears it
          pane focus|close <pane>
          pane send-text <pane> <text> | send-key <pane> <key> | run <pane> <command>
          pane read <pane> [--source visible|recent] [--lines count] [--since cursor] [--json]
                              wait first, then read once; never poll in a loop.
                              --source visible (default) is the screen: use it to check
                              progress. --source recent is the scrollback transcript
                              --since returns only recent output after a prior read's
                              cursor (printed to stderr); re-reads in full on a stale one
                              On a pane running a full-screen program (an agent CLI,
                              vim), recent returns the scrollback from before it started
                              plus the current screen, and --since returns that screen
                              when anything has been written since the cursor — a
                              repaint overwrites cells, so there is no line-by-line delta
          run [--name n] [--direction right|down] [--cwd dir] [--worktree branch] [--focus] -- command args...
                              start a worker beside this pane that reports back to it: when its
                              program ends, this pane gets "<cortland from=…>exited 0. Last lines: …"
          send <pane> <message>                            type a message into another agent's pane,
                              in an envelope Cortland writes (from = this pane's name or #short id)
          wait children [--timeout ms] [--pane pane]       block until this pane's workers exit, message,
                              finish a turn, or stop for input; prints the events. Exits 1 on timeout.
          task new <request | -> [--title t]               start a task with the person's request, verbatim;
                              this pane becomes its lead. Prints the task id and its file.
          task spawn <task> [--role r] [--part text] [--done-when text] [--name n] [--direction d]
                    [--cwd dir] [--worktree branch] [--brief | --no-brief] [--headless | --pane] -- command...
                              start the task's next worker; an agent CLI gets Cortland's brief.
                              --headless starts it with no pane (read, send, ask, report and
                              wait work the same); --pane overrides [tasks] headless_workers
          task status [task] | note <task> <text | -> | accept <worker> [message]
          task close <worker> [--force] | done <task> [--summary text] [--force]
          ask <text | -> | report <text | -> [--claims <file | ->]
                              from a task's worker, to its lead; --claims (a queue item's worker): what
                              it ran or looked at, as JSON, at most 5 claims and 3 gaps, a line each (120
                              characters); file: in the evidence folder. What's wrong in it is said and
                              left out; the report goes in all the same:
                              {"claims": [{"what": "swift test", "result": "3745 passed", "file": "tests.txt"}],
                               "not_shown": ["the new failure message was never seen failing"]}
          … | proof                                        show the work works, as JSON on stdin:
                              {"summary": "<one sentence: what was done>",
                               "parts": [{"asked": "<a part of the request, in the person's words>",
                                          "proof": "<how it is shown to work; "" if not proved>",
                                          "kind": "test|command|note|screenshot",
                                          "run": "<shell command>",       (run: only with kind command)
                                          "expect": {"exit": 0, "contains": ["<text>"], "lacks": ["<text>"]},
                                                                          (expect: only with run)
                                          "steps": [{"open": "/settings"}, {"type": "Ada", "into": "#name"},
                                                    {"click": "text=Save"}, {"wait": "text=Saved"},
                                                    {"reload": true}, {"expect": "#name", "value": "Ada"},
                                                    {"expect": "#status", "text": "Saved"}, {"gone": ".error"},
                                                    {"shot": "Settings saved"}]}],  (steps: only with kind screenshot)
                               "want": "card"}                 (want is optional: ask for a full card)
                              list every part of the request, including ones you couldn't prove.
                              If you need a file, put it in $CORTLAND_PROOF_DIR, never in the checkout.
                              Cortland runs each "run" itself in your checkout (as the checks run),
                              puts its real output on the card and checks "expect" against it; for
                              "steps", Cortland starts the site ([proof] serve and url in
                              .cortland/verify.toml), runs them in a headless Chrome/Chromium/Brave/Edge,
                              checks each expect/gone (a selector is CSS or text=…; wait also takes
                              milliseconds) and puts the screenshots on the card.
                              Each part is judged: verified (an expected result Cortland checked held),
                              seen but not checked (ran, nothing to check it against), the agent's word,
                              not proved, failed, or couldn't run. Only verified parts count: the card
                              says Works only when every part is, the checks passed and nothing in the
                              request's checklist is left out.
                              kept with the task's worker (or the pane), and Cortland decides how
                              loudly to show it: nothing, an inbox line, or a card
          wait agent-status <pane> <idle|working|ready|done> [--timeout ms]
          wait output <pane> <text> [--timeout ms]
          wait event [--pane pane] [--type agent_state|command|diff|telemetry] [--timeout ms]
                              block until the next matching event and print it as JSON;
                              exits 1 on timeout. Current state is not replayed.
          worktree list [--cwd dir]                        list worktrees as JSON (branch, path, head)
          worktree remove <branch> [--cwd dir] [--force]   tear down a --worktree split
          worktree prune [--cwd dir]                       drop stale worktree entries
          verify [--pane pane] [--full] [--wait]           run this repository's checks ([verify] commands, or its
                              allowed .cortland/verify.toml) as after an agent's turn;
                              --wait prints the results as JSON and exits 1 if any failed;
                              --full runs every check where a queue item's change would
                              run only its verify.toml `narrow` one.
                              A run in progress is joined; if the last run passed and no
                              file or command changed since it began, that result comes
                              back at once with "reused": true and nothing runs
          events [--follow] [--pane pane] [--type agent_state|command|diff]
                              stream events as JSONL; replays current pane state on connect
          queue add "<spec>" | --file spec.md [--title T] [--after q…] [--after-mode accept|checks|merged]
                    [--paths file[,folder…]] [--worker CMD] [--done-when TEXT] [--ready]
                    [--fix-of q… [--test name[,name…]] [--distinct why | --uncertain why] [--check]]
                              add an item to this repository's work queue (<repo>/.cortland/queue),
                              a draft unless you add it --ready; a stack: true file adds one item
                              per "## " phase, each after the one before. Prints its id as JSON.
                              From an agent's pane it's always a draft, without worker, review_by,
                              review: accept|off, sandbox: false or sandbox_allow.
                              --fix-of: a fix for that item, first compared with the queue's items and the default
                              branch by its failing tests (--test; else those its spec names). One an agent adds that
                              may be known already isn't added: it prints what has it, and what to do. --distinct:
                              why it's another problem; --uncertain: why you can't tell; each names the items found,
                              and is kept in the draft. --check: compare only, as JSON; adds nothing
          queue propose <plan | -> | --file plan.md
                              propose a plan (one item, or stack: true) for the person to preview in the queue
                              panel: they choose workers, reviewers and how hands-off, then Add it; prints its id
                              (p…). Nothing is added until they do; a newer proposal from this pane replaces it
          queue proposal add <p…> [--mode check|signoff|overnight] [--worker cmd] [--review-by cmd]
                             [--review mode] [--after-mode accept|checks|merged] [--unsandboxed] [--ready]
          queue proposal change <p…> [what to change] | queue proposal discard <p…>
                              yours, as the panel's Add, Change and Discard
          queue list [--state S] [--stack s…] [--json]     its items in panel order, as JSON
          queue list --all [--json]
                              every repository with open work: its runner, what needs you, and each open
                              item's step, phase and PR as last known. Not from a sandboxed pane or a
                              queue worker's
          queue show <id>                                  one item, its spec too, as JSON
          queue ready <id|stack> | unready <id>            draft → ready (approving its worker, review and
                              sandbox fields as they are) | back to draft before it starts
          queue drop <id|stack> | order <q…> [q…]          drop items | set their panel order
          queue start | stop | status                      this repository's runner: on, off, and where it stands
          queue resume <id>                                review|blocked → running: its gone worker, in its
                                                           own conversation
          queue integration [stack|id] [--refresh] [--json]
                              what each stack's (or loose item's) accepted work still needs: its PR, what
                              remains, why, and the one next step (text; --json: the views with their `next`)
          queue audit [stack|id] [--json]
                              whether every accepted revision (dismissed and past work too) reached origin's
                              default branch, at the commit it's at now; what hasn't or can't be verified, why,
                              and what to do. Asks origin and GitHub; fetches, pushes and merges nothing.
                              Exit 1 unless all clear: everything accepted landed and nothing is unresolved
          queue check-merge <stack|id> [--wait] | queue check-merge <stack|id> --cancel
                              yours: run the checks on its accepted commit combined with its target (main) as
                              both are now, in a checkout of their own; only a pass makes it ready to merge, and
                              only until either moves. Moves no branch, pushes and merges nothing. --wait: until
                              they end; exit 1 unless it's ready. Conflicts: queue integration names the files
          queue overlap [id] [--json]
                              which open items plan or make changes to the same files with no order
                              between them, and what to do about it. Advice: it never holds an item back
          queue why <id> [--json]                          why its checks came to what they did (wait and run
                                                           time, each failure's class, the attempt) and what to
                                                           do next: what the queue panel says
          queue recheck <id>                               in review: run its checks again as its worktree is
                                                           (clean only)
          queue update <id> [--expect-head <commit> --expect-onto <commit>]
                              when queue why offers it: update its branch onto its base branch (rebase, nothing
                              uncommitted, stopped with nothing changed on a conflict or if either moved), then recheck
          queue accept <id> | send-back <id> <feedback | ->  yours: accept an item in review | send it back
                                                           to its worker with your feedback
          queue retry <id> [--unsandboxed]                 yours: review|blocked|stale → ready: a fresh run, in a
                                                           new worktree and branch
          queue allow <id> <path>                          yours, after "sandbox denied": let this item's
                                                           sandbox write <path>, and run it again (a host
                                                           goes in allow_hosts in config.toml, then retry)
          queue decide <id>                                while the agent reviews it: stop the reviewer, and
                                                           the item is yours
          queue verdict <id> accept|follow_ups|send_back|needs_you <text | -> [--claims <file | ->]
                              from the item's reviewer only: its one verdict, with a sign-off or feedback;
                              --claims: what it ran, as report takes it
          queue answer <id> [--for <key>] <answer | ->
          queue escalate <id> [--for <key>] <why | -> [--reply <text>]
                              from the item's lead only (the pane that added it): answer its worker's
                              question, or hand it to the person (scope changes, product choices);
                              --reply: the reply you propose, which they edit and send themselves;
                              --for: the question it's for, as the question's message gives it
          queue send-back <id> --for <key> <feedback | ->
          queue accept <id> --for <key> <why | ->
          queue escalate <id> --for <key> <why | -> [--reply <feedback>]
                              from the item's lead only, once: decide a reviewer's send back past the
                              automatic rounds, with the key its message gives (accept: only where the
                              person let an agent accept)
          queue draft <id> <answer | -> --why <text>   queue draft <id> --yours <why>
                              from the pane Cortland asked to draft (Ask an agent): your draft goes to the
                              person's answer box, not the worker; --yours: it's theirs to decide, and why
          queue overrule <id> <correction | ->
                              yours: correct the lead's answer; the worker gets it as a correction
          queue set-lead <id|stack> <pane | none>
                              yours: the stack's lead (its unfinished items too) is now that agent's pane
                              (not a task's worker or reviewer); none: its questions are yours
          queue new                                        a new spec from the template; prints its file
          queue … --repo <path>                            that repository's queue, not this folder's
                              ready, unready, drop, order, start, stop, resume, accept, send-back, decide, recheck,
                              allow, update, overrule and set-lead are the person's: not from an agent's pane
        """

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }

    /// Non-fatal diagnostic on stderr, so stdout stays the pane's text.
    private static func warn(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

private struct CLIError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

