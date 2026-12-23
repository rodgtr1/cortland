import Foundation

/// Preferences > Agents > Remove…: takes out what Cortland wrote for one agent
/// and nothing else, after a preview. A port of Linux's AgentInstaller removal
/// (planRemoval, removalPreview, remove).
///
/// Ownership is decided from what `AgentIntegrationInstaller.install` writes,
/// never guessed: a hook is Cortland's when its command is exactly one Cortland
/// writes for that event (a helper path, quoted the way `shellQuotedIfNeeded`
/// quotes it, plus the arguments), and anything else that names a Cortland
/// helper makes the removal refuse, changing nothing. That also guarantees
/// `integrationInstalled` is false afterwards, which keeps the launch
/// reconcile from writing the hooks back.
///
/// The person's own hooks, settings, skills and symlinks stay, and so do the
/// helpers (they live in the app bundle, or in ~/.local/bin where other agents
/// still use them).
nonisolated enum AgentIntegrationRemoval {
    typealias AgentID = AgentIntegrationInstaller.AgentID

    /// What `remove` would do. `error` non-nil: it refuses, changing nothing.
    struct Plan: Equatable {
        var error: String?
        /// What will go, for the preview.
        var changes: [String] = []
        /// What stays, for the preview.
        var keeps: [String] = []
        /// The settings file to rewrite or delete.
        var hooksURL: URL?
        var hooksContent = Data()
        var deleteHooksFile = false
        /// Cortland's skill copies to delete.
        var skillDirs: [URL] = []

        var ok: Bool { error == nil }
        /// Remove… is offered: something to remove, or a refusal to explain.
        var removable: Bool { error != nil || !changes.isEmpty }
    }

    /// The bundled skills, by folder name, that a copy must match byte for
    /// byte to count as Cortland's. Injectable for tests.
    static func bundledSkills() -> [String: URL] {
        var out: [String: URL] = [:]
        for name in [InstalledSkillRefresher.skillName, InstalledSkillRefresher.queueSkillName,
                     InstalledSkillRefresher.delegateSkillName, InstalledSkillRefresher.secondOpinionSkillName] {
            if let url = InstalledSkillRefresher.bundledSkillDirectory(named: name) { out[name] = url }
        }
        return out
    }

    static func plan(
        _ agent: AgentID,
        home: URL = AgentIntegrationInstaller.home,
        bundledSkills: [String: URL] = bundledSkills()
    ) -> Plan {
        var plan = Plan()
        let planner = Planner(home: home)
        switch agent {
        case .claude: planner.claude(&plan)
        case .codex: planner.codex(&plan)
        case .pi: planner.pi(&plan)
        case .agy: planner.agy(&plan)
        }
        if plan.error != nil {
            plan.keeps = []
            return plan
        }
        planner.skills(agent, bundled: bundledSkills, &plan)
        plan.keeps.append(
            "The helpers (cortland-ctl, cortland-agent-status, cortland-telemetry): Cortland's panes and any "
                + "other connected agent use them"
        )
        return plan
    }

    /// Carries out a fresh plan (the files may have changed since the preview).
    /// Returns nil when done, else why not. The hooks go first: until they are
    /// gone nothing else is touched, and once they are, the launch reconcile
    /// leaves this agent alone.
    @discardableResult
    static func remove(
        _ agent: AgentID,
        home: URL = AgentIntegrationInstaller.home,
        bundledSkills: [String: URL] = bundledSkills()
    ) -> String? {
        let plan = plan(agent, home: home, bundledSkills: bundledSkills)
        if let error = plan.error { return error }
        let fm = FileManager.default
        let display = Planner(home: home).display
        if let url = plan.hooksURL {
            do {
                if plan.deleteHooksFile {
                    try fm.removeItem(at: url)
                } else {
                    // Through a symlink (dotfiles repo) to its target, so the link survives.
                    try plan.hooksContent.write(to: Config.resolvingSymlinkForWrite(url), options: .atomic)
                }
            } catch {
                return "Can't write \(display(url)), so nothing was removed."
            }
        }
        var failed: [String] = []
        for dir in plan.skillDirs {
            if isSymlink(dir) { continue }
            do { try fm.removeItem(at: dir) } catch { failed.append(display(dir)) }
        }
        if !failed.isEmpty {
            return "Cortland's hooks are removed, but \(failed.joined(separator: ", ")) couldn't be deleted. "
                + "Remove it again, or delete it yourself; Cortland won't put it back."
        }
        return nil
    }

    // MARK: - Ownership

    /// Helper names whose mention marks a Cortland hook. The pre-rename names
    /// count too: every install strips them, so they are Cortland's.
    static let helperNames = ["cortland-agent-status", "cortland-telemetry"]

    static func mentionsHelper(_ text: String) -> Bool {
        (helperNames + AgentIntegrationInstaller.legacyHelperNames).contains { text.contains($0) }
    }

    /// "<helper path> <args>" as Cortland writes it: the path bare, or in
    /// single quotes with no quote inside. Returns "<helper name> <args>", or
    /// nil when it isn't one of Cortland's helpers.
    static func helperSignature(_ command: String) -> String? {
        let pattern = #"^(?:'([^']*)'|([A-Za-z0-9/._+\-@%:,=]+))(?: (.*))?$"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let m = re.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) else {
            return nil
        }
        func group(_ i: Int) -> String? {
            Range(m.range(at: i), in: command).map { String(command[$0]) }
        }
        let path = group(1) ?? group(2) ?? ""
        let name = path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? path
        guard (helperNames + AgentIntegrationInstaller.legacyHelperNames).contains(name) else { return nil }
        let args = group(3) ?? ""
        return args.isEmpty ? name : "\(name) \(args)"
    }

    /// The (event, signature) pairs install writes for an agent.
    static func ownedHooks(_ agent: AgentID) -> Set<String> {
        var out = Set<String>()
        var table = AgentIntegrationInstaller.statusHooks + AgentIntegrationInstaller.sharedRefinementHooks
        if agent == .claude {
            table += AgentIntegrationInstaller.claudeOnlyStatusHooks
            out.insert("Stop\tcortland-telemetry")
            out.insert("SessionStart\tcortland-telemetry")
            out.insert("PreToolUse\tcortland-agent-status edit-gate")
        } else {
            out.insert("Stop\tcortland-telemetry codex")
        }
        for (event, state) in table { out.insert("\(event)\tcortland-agent-status \(state)") }
        return out
    }

    static func isOwnedHook(_ agent: AgentID, event: String, command: String) -> Bool {
        guard let sig = helperSignature(command) else { return false }
        // A pre-rename helper on any event: every install strips those.
        if let name = sig.split(separator: " ").first,
           AgentIntegrationInstaller.legacyHelperNames.contains(String(name)) { return true }
        return ownedHooks(agent).contains("\(event)\t\(sig)")
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private static func eventList(_ events: [String]) -> String {
        Array(Set(events)).sorted().joined(separator: ", ")
    }

    private static func jsonText(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
            return "\(value)"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func removedText(_ count: Int, _ path: String, _ events: [String]) -> String {
        count == 1
            ? "Remove Cortland's hook from \(path) (\(eventList(events)))"
            : "Remove Cortland's \(count) hooks from \(path) (\(eventList(events)))"
    }

    // MARK: - Planner

    private struct Planner {
        let home: URL

        func display(_ url: URL) -> String {
            let path = url.path, h = home.path
            if path == h { return "~" }
            if path.hasPrefix(h + "/") { return "~" + path.dropFirst(h.count) }
            return path
        }

        private func linkKeep(_ url: URL, _ plan: inout Plan) {
            guard isSymlink(url) else { return }
            plan.keeps.append("\(display(url)) stays a link to \(url.resolvingSymlinksInPath().path)")
        }

        private func read(_ url: URL) -> Data? { try? Data(contentsOf: url) }

        private func isBlank(_ data: Data) -> Bool {
            String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        private func parseObject(_ data: Data, _ url: URL, _ plan: inout Plan) -> [String: Any]? {
            guard let parsed = try? JSONSerialization.jsonObject(with: data),
                  let object = parsed as? [String: Any] else {
                plan.error = "\(display(url)) isn't a valid JSON object, so nothing was changed. Fix it, then try again."
                return nil
            }
            return object
        }

        func claude(_ plan: inout Plan) {
            let url = home.appendingPathComponent(".claude/settings.json")
            guard let raw = read(url), !isBlank(raw) else { return }
            guard var settings = parseObject(raw, url, &plan) else { return }
            guard mentionsHelper(String(decoding: raw, as: UTF8.self)) else { return }
            var removedEvents: [String] = []
            var removed = 0, others = 0
            if var hooks = settings["hooks"] as? [String: Any] {
                for event in hooks.keys.sorted() {
                    guard let groups = hooks[event] as? [Any] else { continue }
                    var kept: [Any] = []
                    var changed = false
                    for g in groups {
                        guard var group = g as? [String: Any], let handlers = group["hooks"] as? [Any] else {
                            kept.append(g)
                            continue
                        }
                        var keptHandlers: [Any] = []
                        for h in handlers {
                            let command = (h as? [String: Any])?["command"] as? String ?? ""
                            if isOwnedHook(.claude, event: event, command: command) {
                                removed += 1
                                removedEvents.append(event)
                                changed = true
                            } else {
                                keptHandlers.append(h)
                                others += 1
                            }
                        }
                        // A group left with no handlers did nothing but hold ours.
                        if keptHandlers.isEmpty && !handlers.isEmpty { continue }
                        group["hooks"] = keptHandlers
                        kept.append(group)
                    }
                    guard changed else { continue }
                    if kept.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = kept }
                }
                if hooks.isEmpty { settings.removeValue(forKey: "hooks") } else { settings["hooks"] = hooks }
            }
            // Whatever still names a helper wasn't written by Cortland: say where.
            var whereFound: [String] = []
            for key in settings.keys.sorted() {
                let value = settings[key] as Any
                if key == "hooks", let hooks = value as? [String: Any] {
                    for event in hooks.keys.sorted() where mentionsHelper(jsonText([event: hooks[event] as Any])) {
                        whereFound.append("hooks.\(event)")
                    }
                } else if mentionsHelper(jsonText([key: value])) {
                    whereFound.append(key)
                }
            }
            if !whereFound.isEmpty {
                plan.error = "\(display(url)) runs a Cortland helper in a way Cortland didn't write "
                    + "(\(whereFound.joined(separator: ", "))), so nothing was changed. "
                    + "Edit or remove that entry yourself, then try again."
                return
            }
            guard removed > 0 else { return }
            plan.hooksURL = url
            plan.hooksContent = (try? JSONSerialization.data(
                withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]
            )) ?? Data("{}".utf8)
            plan.changes.append(removedText(removed, display(url), removedEvents))
            plan.keeps.append(
                others == 0 ? "Your other settings in \(display(url))"
                    : others == 1 ? "Your other settings in \(display(url)), and your other hook"
                    : "Your other settings in \(display(url)), and your \(others) other hooks"
            )
            linkKeep(url, &plan)
        }

        func codex(_ plan: inout Plan) {
            let url = home.appendingPathComponent(".codex/config.toml")
            guard let raw = read(url) else { return }
            let text = String(decoding: raw, as: UTF8.self)
            guard mentionsHelper(text) else { return }
            let lines = text.components(separatedBy: "\n")
            // The file as tables: each header line starts one, and its body
            // runs to the next header. That's all install ever appends.
            let headerRe = try! NSRegularExpression(pattern: #"^(\[\[[^\[\]]+\]\]|\[[^\[\]]+\])\s*(#.*)?$"#)
            func matches(_ re: NSRegularExpression, _ s: String) -> NSTextCheckingResult? {
                re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s))
            }
            var starts: [Int] = []
            for (i, line) in lines.enumerated() {
                let t = line.trimmingCharacters(in: .whitespaces)
                guard t.hasPrefix("[") else { continue }
                guard matches(headerRe, t) != nil else {
                    plan.error = "Line \(i + 1) of \(display(url)) doesn't read as a TOML table header, so nothing "
                        + "was changed. Fix it, then try again."
                    return
                }
                starts.append(i)
            }
            func header(_ k: Int) -> String { lines[starts[k]].trimmingCharacters(in: .whitespaces) }
            func end(_ k: Int) -> Int { k + 1 < starts.count ? starts[k + 1] : lines.count }
            func bodyLines(_ k: Int) -> [String] {
                (starts[k] + 1..<end(k)).map { lines[$0].trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            }
            let outerRe = try! NSRegularExpression(pattern: #"^\[\[hooks\.([A-Za-z]+)\]\]$"#)
            let commandRe = try! NSRegularExpression(pattern: #"^command\s*=\s*"((?:[^"\\]|\\["\\])*)"$"#)
            var drop = [Bool](repeating: false, count: lines.count)
            var removedEvents: [String] = []
            var removed = 0
            var k = 0
            while k < starts.count {
                defer { k += 1 }
                let h = header(k)
                guard let om = matches(outerRe, h), let r = Range(om.range(at: 1), in: h) else { continue }
                let event = String(h[r])
                let inner = "[[hooks.\(event).hooks]]"
                var j = k + 1
                var ours = 0, theirs = 0
                while j < starts.count && header(j) == inner {
                    var command: String?
                    var typed = false, other = false
                    for t in bodyLines(j) {
                        if command == nil, let cm = matches(commandRe, t), let cr = Range(cm.range(at: 1), in: t) {
                            command = String(t[cr])
                                .replacingOccurrences(of: "\\\"", with: "\"")
                                .replacingOccurrences(of: "\\\\", with: "\\")
                        } else if t.replacingOccurrences(of: " ", with: "") == "type=\"command\"" && !typed {
                            typed = true
                        } else {
                            other = true
                        }
                    }
                    if typed && !other, let command, isOwnedHook(.codex, event: event, command: command) {
                        for i in starts[j]..<end(j) { drop[i] = true }
                        ours += 1
                        removed += 1
                        removedEvents.append(event)
                    } else {
                        theirs += 1
                    }
                    j += 1
                }
                // Subtables of this entry other than its handlers: not Cortland's shape.
                let sub = j < starts.count
                    && (header(j).hasPrefix("[hooks.\(event).") || header(j).hasPrefix("[[hooks.\(event)."))
                if ours > 0 && theirs == 0 && !sub && bodyLines(k).isEmpty {
                    for i in starts[k]..<end(k) { drop[i] = true }
                }
            }
            var kept: [String] = []
            var firstStray: Int?
            for (i, line) in lines.enumerated() where !drop[i] {
                kept.append(line)
                if firstStray == nil && mentionsHelper(line) { firstStray = i }
            }
            if let firstStray {
                plan.error = "Line \(firstStray + 1) of \(display(url)) runs a Cortland helper in a way Cortland "
                    + "didn't write, so nothing was changed. Edit or remove it yourself, then try again."
                return
            }
            guard removed > 0 else { return }
            while let last = kept.last, last.trimmingCharacters(in: .whitespaces).isEmpty { kept.removeLast() }
            plan.hooksURL = url
            plan.hooksContent = kept.isEmpty ? Data() : Data((kept.joined(separator: "\n") + "\n").utf8)
            plan.changes.append(removedText(removed, display(url), removedEvents))
            plan.keeps.append(
                "Everything else in \(display(url)), including [features] hooks = true (your own hooks may need it)"
            )
            linkKeep(url, &plan)
        }

        func pi(_ plan: inout Plan) {
            let url = home.appendingPathComponent(".pi/agent/extensions/cortland-status.ts")
            let fm = FileManager.default
            if isSymlink(url) {
                let target = (try? fm.destinationOfSymbolicLink(atPath: url.path)) ?? "?"
                plan.error = "\(display(url)) is a link to \(target), which Cortland didn't make, so nothing was "
                    + "changed. Remove the link yourself if you want the extension gone."
                return
            }
            guard fm.fileExists(atPath: url.path) else { return }
            guard let data = read(url), Self.isBundledPiExtension(String(decoding: data, as: UTF8.self)) else {
                plan.error = "\(display(url)) doesn't look like the extension Cortland writes, so nothing was "
                    + "changed. Delete it yourself if it's yours to remove."
                return
            }
            plan.hooksURL = url
            plan.deleteHooksFile = true
            plan.changes.append("Delete Cortland's Pi extension, \(display(url))")
            plan.keeps.append("Your other Pi extensions and settings")
        }

        /// The extension install writes, with any telemetry path filled in.
        static func isBundledPiExtension(_ text: String) -> Bool {
            let parts = AgentIntegrationInstaller.piExtensionSource.components(separatedBy: "__CORTLAND_TELEMETRY_BIN__")
            guard parts.count == 2 else { return text == AgentIntegrationInstaller.piExtensionSource }
            guard text.hasPrefix(parts[0]), text.hasSuffix(parts[1]),
                  text.count >= parts[0].count + parts[1].count else { return false }
            let middle = text.dropFirst(parts[0].count).dropLast(parts[1].count)
            // A path as install escapes it: no bare quote, no line break.
            var escaped = false
            for c in middle {
                if c == "\n" || c == "\r" { return false }
                if escaped { escaped = false; continue }
                if c == "\\" { escaped = true; continue }
                if c == "\"" { return false }
            }
            return !escaped
        }

        func agy(_ plan: inout Plan) {
            let url = home.appendingPathComponent(".gemini/config/hooks.json")
            guard let raw = read(url), !isBlank(raw) else { return }
            guard var file = parseObject(raw, url, &plan) else { return }
            let name = AgentIntegrationInstaller.agyHookSetName
            let had = file[name] != nil
            guard had || mentionsHelper(String(decoding: raw, as: UTF8.self)) else { return }
            if had && !Self.isBundledAgySet(file[name]) {
                plan.error = "The Cortland hook set in \(display(url)) differs from the installed template. "
                    + "Review your changes before removing it. Nothing was changed."
                return
            }
            file.removeValue(forKey: name)
            let whereFound = file.keys.sorted().filter { mentionsHelper(jsonText([$0: file[$0] as Any])) }
            if !whereFound.isEmpty {
                plan.error = "The \(whereFound.joined(separator: ", ")) hook set in \(display(url)) runs a Cortland "
                    + "helper, and Cortland only writes its own \"\(name)\" set, so nothing was changed. "
                    + "Edit it yourself, then try again."
                return
            }
            guard had else { return }
            plan.hooksURL = url
            plan.hooksContent = (try? JSONSerialization.data(
                withJSONObject: file, options: [.prettyPrinted, .sortedKeys]
            )) ?? Data("{}".utf8)
            plan.changes.append("Remove Cortland's \"\(name)\" hook set from \(display(url))")
            plan.keeps.append(
                file.isEmpty ? "\(display(url)) itself, now with no hook sets"
                    : "Your other hook sets in \(display(url)) (\(file.keys.sorted().joined(separator: ", ")))"
            )
            linkKeep(url, &plan)
        }

        /// The set install writes, from whichever helper path it named: rebuilt
        /// from that path and compared whole.
        static func isBundledAgySet(_ value: Any?) -> Bool {
            guard let set = value as? [String: Any],
                  let pre = (set["PreInvocation"] as? [[String: Any]])?.first?["command"] as? String,
                  pre.hasSuffix(" busy") else { return false }
            let status = String(pre.dropLast(" busy".count))
            guard helperSignature(status) == "cortland-agent-status" else { return false }
            let stop = set["Stop"] as? [[String: Any]] ?? []
            let telemetry = stop.count > 1 ? stop[1]["command"] as? String : nil
            if let telemetry, helperSignature(telemetry) != "cortland-telemetry agy" { return false }
            let expected = AgentIntegrationInstaller.agyHookSet(statusCommand: status, telemetryCommand: telemetry)
            return NSDictionary(dictionary: set).isEqual(to: expected)
        }

        func skills(_ agent: AgentID, bundled: [String: URL], _ plan: inout Plan) {
            let root = AgentIntegrationInstaller.skillRoot(for: agent, home: home)
            let fm = FileManager.default
            var deleting: [String] = []
            for name in [InstalledSkillRefresher.skillName, InstalledSkillRefresher.queueSkillName,
                         InstalledSkillRefresher.delegateSkillName, InstalledSkillRefresher.secondOpinionSkillName] {
                let dir = root.appendingPathComponent(name, isDirectory: true)
                if isSymlink(dir) {
                    plan.keeps.append("\(display(dir)): a link you made")
                    continue
                }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
                // The delegate and second-opinion skills are Cortland's only
                // when they carry the marker.
                if Self.markedSkills.contains(name),
                   !fm.fileExists(atPath: dir.appendingPathComponent(InstalledSkillRefresher.managedMarker).path) {
                    plan.keeps.append("\(display(dir)): your own copy")
                    continue
                }
                guard let source = bundled[name], Self.matchesBundledSkill(name, dir: dir, bundled: source) else {
                    plan.keeps.append("\(display(dir)): it has files Cortland didn't write")
                    continue
                }
                plan.skillDirs.append(dir)
                deleting.append(name)
            }
            if !deleting.isEmpty {
                plan.changes.append(
                    "Delete Cortland's skills from \(display(root)): \(deleting.joined(separator: ", "))"
                )
            }
        }

        /// A familiar file name alone doesn't establish ownership: every entry
        /// must be one install writes, with the bundled bytes. A partial copy
        /// is fine; anything unknown keeps the whole directory.
        /// Skills Cortland installs with `managedMarker` (and only then owns).
        static let markedSkills: Set<String> = [InstalledSkillRefresher.delegateSkillName,
                                                InstalledSkillRefresher.secondOpinionSkillName]

        static func matchesBundledSkill(_ name: String, dir: URL, bundled: URL) -> Bool {
            let fm = FileManager.default
            guard let walker = fm.enumerator(atPath: dir.path) else { return false }
            while let rel = walker.nextObject() as? String {
                let url = dir.appendingPathComponent(rel)
                guard let type = try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType else {
                    return false
                }
                if type == .typeSymbolicLink { return false }
                if rel == "agents" && type == .typeDirectory { continue }
                guard type == .typeRegular else { return false }
                let expected: Data
                if Self.markedSkills.contains(name) && rel == InstalledSkillRefresher.managedMarker {
                    expected = Data(InstalledSkillRefresher.managedMarkerContent.utf8)
                } else {
                    guard InstalledSkillRefresher.managedFiles.contains(rel),
                          let source = try? Data(contentsOf: bundled.appendingPathComponent(rel)) else { return false }
                    expected = source
                }
                guard let actual = try? Data(contentsOf: url), actual == expected else { return false }
            }
            return true
        }
    }
}
