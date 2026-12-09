import Foundation
import CortlandIPCCore

@main
struct CortlandCtl {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard !args.isEmpty else { usageAndExit() }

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

        // `wait event` consumes the event stream until the first match rather
        // than making a single request/response — handled on the streaming path.
        if args.prefix(2).elementsEqual(["wait", "event"]) {
            runWaitEvent(Array(args.dropFirst(2)), client: client)
            return
        }

        do {
            let request = try makeRequest(args)
            // The server drops a parked wait_children when its client hangs up,
            // and a half-closed write side reads as a hang-up there.
            let waitsForChildren = request["action"] as? String == "wait_children"
            guard let response = client.send(request, halfCloseWrite: !waitsForChildren) else {
                fail("Cortland is not responding")
            }
            guard response["ok"] as? Bool == true else {
                fail(response["error"] as? String ?? "Cortland rejected the request")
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
            } else if args.first == "agent-list" {
                printJSON((response["result"] as? [String: Any])?["agents"] ?? [])
            } else if args.prefix(2).elementsEqual(["approval", "list"]) {
                printJSON((response["result"] as? [String: Any])?["approvals"] ?? [])
            } else if args.prefix(2).elementsEqual(["worktree", "list"]) {
                printJSON((response["result"] as? [String: Any])?["worktrees"] ?? [])
            } else if args.prefix(2).elementsEqual(["extension", "validate"]) {
                let validation = (response["result"] as? [String: Any])?["validation"] as? [String: Any]
                guard let validation else { fail("Cortland returned no validation result") }
                printJSON(validation)
                if validation["valid"] as? Bool != true { exit(1) }
            } else if args.prefix(2).elementsEqual(["extension", "install"]) {
                guard let installation = (response["result"] as? [String: Any])?["installation"] else {
                    fail("Cortland returned no install result")
                }
                printJSON(installation)
            } else if args.prefix(2).elementsEqual(["extension", "update"]) {
                guard let update = (response["result"] as? [String: Any])?["update"] else {
                    fail("Cortland returned no update result")
                }
                printJSON(update)
            } else if args.first == "ask" || args.first == "report" {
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
        case "ask", "report":
            guard args.count >= 2 else { throw CLIError("\(args[0]) requires the text (or - to read it from stdin)") }
            return ["action": "task_\(args[0])", "text": try textArgument(Array(args.dropFirst()))]
        case "send":
            guard args.count >= 3 else { throw CLIError("send requires a pane and a message") }
            return ["action": "pane_message", "pane_id": args[1], "text": args.dropFirst(2).joined(separator: " ")]
        case "wait":
            return try waitRequest(Array(args.dropFirst()))
        case "worktree":
            return try worktreeRequest(Array(args.dropFirst()))
        case "extension":
            return try extensionRequest(Array(args.dropFirst()))
        case "verify":
            return try verifyRequest(Array(args.dropFirst()))
        case "approval":
            return try approvalRequest(Array(args.dropFirst()))
        default:
            throw CLIError("Unknown command: \(args[0])")
        }
    }

    /// `verify [--pane pane] [--wait]`: the pane this shell runs in, unless
    /// one is named.
    private static func verifyRequest(_ args: [String]) throws -> [String: Any] {
        var request: [String: Any] = ["action": "verify_run", "wait": false]
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--wait":
                request["wait"] = true
            case "--pane":
                index += 1
                guard index < args.count else { throw CLIError("--pane requires a pane") }
                request["pane_id"] = args[index]
            default:
                throw CLIError("verify supports only --pane <pane> and --wait")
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

    /// `extension validate <folder>`: the folder is sent as an absolute path,
    /// a relative one resolved against the current directory.
    /// `extension install <url>`: the repository location, sent as typed.
    /// `extension update <id>`: an installed extension's id.
    private static func extensionRequest(_ args: [String]) throws -> [String: Any] {
        switch args.first {
        case "validate":
            guard args.count == 2 else { throw CLIError("extension validate requires exactly one folder") }
            let folder = URL(fileURLWithPath: expandTilde(args[1])).standardizedFileURL.path
            return ["action": "extension_validate", "path": folder]
        case "install":
            guard args.count == 2 else { throw CLIError("extension install requires exactly one repository URL") }
            return ["action": "extension_install", "url": args[1]]
        case "update":
            guard args.count == 2 else { throw CLIError("extension update requires exactly one extension id") }
            return ["action": "extension_update", "id": args[1]]
        default:
            throw CLIError("extension requires a subcommand: validate <folder> | install <url> | update <id>")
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
    private static func textArgument(_ words: [String]) throws -> String {
        if words == ["-"] {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let text = String(data: data, encoding: .utf8) else { throw CLIError("Couldn't read stdin") }
            return text
        }
        return words.joined(separator: " ")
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

    private static func shouldPrintJSON(_ args: [String]) -> Bool {
        args.first == "pane" && args.count > 1 && ["list", "current", "split", "focus", "rename"].contains(args[1])
    }

    private static func printCompactJSON(_ value: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return }
        print(string)
    }

    private static func printJSON(_ value: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return }
        print(string)
    }

    private static func usageAndExit() -> Never {
        print("""
        Usage: cortland-ctl <command>
          ping | new-tab [cwd] | open-diff <file>
          agent-ready | agent-busy | agent-done | agent-idle
          agent-list                                       fleet status for every agent pane as JSON
          Every <pane> takes a pane id, a short id (482 or #482, shown on the tab
          or the pane's header), a pane's name, or the title of a tab with one pane.
          pane list | current
          pane split <pane> [--direction right|down] [--cwd dir] [--worktree branch] [--name name] [--no-focus] [--exec command args...]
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
          ask <text | -> | report <text | ->               from a task's worker, to its lead
          wait agent-status <pane> <idle|working|ready|done> [--timeout ms]
          wait output <pane> <text> [--timeout ms]
          wait event [--pane pane] [--type agent_state|command|diff|telemetry] [--timeout ms]
                              block until the next matching event and print it as JSON;
                              exits 1 on timeout. Current state is not replayed.
          worktree list [--cwd dir]                        list worktrees as JSON (branch, path, head)
          worktree remove <branch> [--cwd dir] [--force]   tear down a --worktree split
          worktree prune [--cwd dir]                       drop stale worktree entries
          verify [--pane pane] [--wait]                    run this repository's checks ([verify] commands, or its
                              allowed .cortland/verify.toml) as after an agent's turn;
                              --wait prints the results as JSON and exits 1 if any failed.
                              A run in progress is joined; if the last run passed and no
                              file or command changed since it began, that result comes
                              back at once with "reused": true and nothing runs
          events [--follow] [--pane pane] [--type agent_state|command|diff]
                              stream events as JSONL; replays current pane state on connect
          extension validate <folder>                      check an extension folder (need not be installed);
                              runs its panel command once and prints errors and warnings
                              as JSON. Exits 1 when invalid.
          extension install <url>                          clone an extension's git repository into
                              ~/.config/cortland/extensions/<id>, disabled; never runs it.
                              Prints id, name, version, and enabled as JSON.
          extension update <id>                            git pull an extension installed from a URL;
                              prints id, updated, version_before, version_after, and
                              invalid (only when the manifest no longer validates).
                              An enabled extension whose code changed comes back
                              disabled ("disabled": true); re-enable it in Cortland.
        """)
        exit(1)
    }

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

