import Darwin
import Foundation
import TOMLKit

/// Codex in a sandboxed pane. ~/.codex holds every project's conversations, prompts
/// and databases, so a pane's Codex gets another folder (CODEX_HOME), which the
/// panes of one workspace share: `SandboxFolders`. The rules are those of the Linux
/// app's codexsandbox.cpp, which mounts that folder over ~/.codex instead.
///
/// Conversations are one file each (sessions/YYYY/MM/DD/rollout-*.jsonl), and stay
/// in ~/.codex/sessions: the workspace's are hard linked into its folder, and ones
/// begun there are linked out. What Codex adds is then in both. It makes its
/// databases again from them.
///
/// The login is only ever copied in, without its refresh token: nothing in a
/// sandbox can renew it, or put another account's in its place outside.
/// `CodexRenewal` has the person's own Codex renew it.
public enum SandboxCodex {
    typealias Workspace = SandboxFolders.Workspace
    typealias Descriptor = SandboxSessions.Descriptor

    static let part = "codex"
    private static let logins = ["auth.json", ".credentials.json"]
    private static let maxFirstLine = 8 << 20

    // MARK: - Settings

    /// In ~/.codex: settings, instructions, plugins and what they run. Read-only in
    /// a sandbox, and linked into its folder. `config.toml` is copied: `config`.
    static let settings = [
        "AGENTS.md", "AGENTS.override.md", "prompts", "rules", "skills", "hooks.json", "packages", "plugins", "vendor_imports",
        ".tmp/marketplaces", ".tmp/bundled-marketplaces", "agents", "themes", "hooks", "bin", "scripts",
        // The app that the bundled Computer Use plugin runs. Beside it are its sessions.
        "computer-use/Codex Computer Use.app",
    ]
    /// Scripts that shells source, and the socket and state of the background server
    /// that Codex's windows share. With one of those for a whole workspace, a pane's
    /// Codex would run in another pane's sandbox. Codex works without.
    static let privateState = ["shell_snapshots", "app-server-control", "app-server-daemon"]

    /// Every project's conversations, prompts and databases, and the logins. Someone's
    /// dotfiles may have any of these as links.
    static func isPrivate(_ name: String) -> Bool {
        ["sessions", "archived_sessions", "attachments", "memories", "ambient-suggestions", "log", "sqlite"].contains(name) || logins.contains(name)
            || ["history.jsonl", "session_index.jsonl", ".codex-global-state.json"].contains { name.hasPrefix($0) } || name.contains(".sqlite")
    }

    /// The person's config.toml, as the Codex that uses folder `own` needs it:
    /// - It knows the hooks the person has trusted by the path of the file they're
    ///   in, and wouldn't run them from another.
    /// - It doesn't start its background server (`privateState`).
    static func config(_ saved: String, home: String, own: String) -> String {
        var lines = saved.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            for codex in Set([home + "/.codex/", Sandbox.realPath(home + "/.codex") + "/"]) {
                let header = "[hooks.state.\"" + codex
                if line.hasPrefix(header) { lines[index] = "[hooks.state.\"" + own + "/" + line.dropFirst(header.count) }
            }
        }
        let text = lines.joined(separator: "\n")
        let setting = "daemon_auto_start"
        if let table = lines.firstIndex(where: { $0.range(of: #"^\s*\[\s*features\s*\]"#, options: .regularExpression) != nil }) {
            let end = lines[(table + 1)...].firstIndex { $0.range(of: #"^\s*\["#, options: .regularExpression) != nil } ?? lines.endIndex
            lines[(table + 1)..<end].removeAll { $0.range(of: "^\\s*\(setting)\\s*=", options: .regularExpression) != nil }
            lines.insert(setting + " = false", at: table + 1)
        } else {
            lines.removeAll { $0.range(of: "^\\s*features\\.\(setting)\\s*=", options: .regularExpression) != nil }
            lines.insert("features.\(setting) = false", at: 0)
        }
        // Written some other way (features = {...}): better as it was than broken.
        let changed = lines.joined(separator: "\n")
        return (try? TOMLTable(string: changed)) != nil ? changed : text
    }

    // MARK: - For a pane

    /// Gets the workspace's folder ready for a pane, with its conversations, the
    /// settings and the login. `settings`: paths in ~/.codex (`Sandbox.codexSettings`).
    /// - Returns: the folder for CODEX_HOME, and what the person should know.
    static func prepare(_ w: Workspace, settings: [String]) -> (folder: String?, notice: String?) {
        let base = SandboxFolders.base(home: w.home)
        guard let folder = SandboxFolders.make(w, part), let lock = takeLock(base),
              let codex = SandboxSessions.openFolder(folder + "/" + part) else {
            return (nil, "Codex can't start here: \(SandboxFolders.folder(w)) can't be written.")
        }
        defer { withExtendedLifetime(lock) {} }
        var notices: [String] = []
        let real = w.home + "/.codex", own = folder + "/" + part
        let items = Set(settings).union(Self.settings)
        for item in items.union(SandboxFolders.links(in: codex)) {
            SandboxFolders.setLink(item, to: items.contains(item) && SandboxSessions.exists(real + "/" + item) ? real + "/" + item : nil, in: codex, folder: folder)
        }
        let saved = SandboxFolders.read(real + "/config.toml")
        if saved.data != nil || saved.gone {
            write("config.toml", Data(config(String(decoding: saved.data ?? Data(), as: UTF8.self), home: w.home, own: own).utf8))
        }
        var ledger = Ledger(base)
        if linkIn(folder, w, &ledger) {
            notices.append("What you add to an earlier Codex conversation here stays in sandboxed panes: ~/.codex is on another volume than \(base).")
        }
        _ = ledger.save()
        syncLogins(into: folder, home: w.home)
        // So that Codex isn't a new installation in each workspace, and doesn't ask
        // there again about an update the person put off.
        for name in ["installation_id", "version.json"] where name == "version.json" || SandboxSessions.info(name, in: codex) == nil {
            if let data = SandboxFolders.read(real + "/" + name).data { write(name, data) }
        }
        if let expires = savedLogin(home: w.home).flatMap(expiry), expires <= Date() {
            notices.append("Codex's login has expired. Cortland tries to renew it; if Codex still asks you to sign in, do that "
                + "in an ordinary pane.")
        }
        return (own, notices.isEmpty ? nil : notices.joined(separator: "\n  "))

        func write(_ name: String, _ data: Data) {
            if let there = SandboxSessions.info(name, in: codex), there.st_mode & S_IFMT == S_IFDIR {
                SandboxFolders.setAside(name, in: codex, folder: folder)
            }
            _ = SandboxFolders.save(name, data, in: codex, staging: folder)
        }
    }

    private static func takeLock(_ base: String) -> Descriptor? { SandboxFolders.lock(base + "/codex.lock") }

    // MARK: - Conversations

    /// The id in a conversation's file name; nil when Codex doesn't name one so.
    static func id(of name: String, compressed: Bool = false) -> String? {
        let pattern = #"^rollout-\d{4}-\d\d-\d\dT[\d-]+-([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})\.jsonl"# + (compressed ? #"(\.zst)?$"# : "$")
        guard name.range(of: pattern, options: .regularExpression) != nil,
              let end = name.range(of: ".jsonl") else { return nil }
        return String(name[..<end.lowerBound].suffix(36))
    }

    private struct Conversation {
        var day: [String]  // YYYY, MM, DD
        var name: String
        var id: String
        var path: String { (day + [name]).joined(separator: "/") }
    }

    /// The conversations three folders of digits down from `sessions`.
    private static func each(in sessions: Descriptor, _ visit: (Descriptor, Conversation) -> Void) {
        func walk(_ at: Descriptor, _ day: [String]) {
            for name in SandboxSessions.entries(at) {
                if day.count == 3 {
                    if let id = id(of: name) { visit(at, Conversation(day: day, name: name, id: id)) }
                } else if (2...4).contains(name.utf8.count), name.utf8.allSatisfy({ (48...57).contains($0) }),
                          let next = SandboxSessions.openFolder(name, in: at) {
                    walk(next, day + [name])
                }
            }
        }
        walk(sessions, [])
    }

    private static func dayFolder(_ c: Conversation, in sessions: Descriptor) -> Descriptor? {
        var at = sessions
        for part in c.day {
            mkdirat(at.fd, part, 0o700)
            guard let next = SandboxSessions.openFolder(part, in: at) else { return nil }
            at = next
        }
        return at
    }

    /// ~/.codex/sessions, which may itself be a link (someone's dotfiles).
    private static func realSessions(_ home: String, create: Bool = false) -> Descriptor? {
        let path = home + "/.codex/sessions"
        if create { SandboxSessions.makeFolder(path) }
        return SandboxSessions.openFolder(Sandbox.realPath(path))
    }

    /// Where the conversation in a file began, when its first line says that it's
    /// the one called `id`. Nil otherwise, as while that line is being written.
    private static func startedIn(_ file: Descriptor, _ id: String) -> String? {
        var found: String?
        SandboxSessions.lines(file, from: 0, limit: maxFirstLine) { line in
            if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], object["type"] as? String == "session_meta",
               let meta = object["payload"] as? [String: Any], meta["id"] as? String == id,
               let cwd = meta["cwd"] as? String, cwd.hasPrefix("/") {
                found = SandboxSessions.clean(cwd)
            }
            return false
        }
        return found
    }

    /// Whether a conversation begun in `cwd` is the workspace's. With no workspace,
    /// only what began where a pane without one starts: home, or a folder holding it.
    private static func belongs(_ cwd: String, _ w: Workspace) -> Bool {
        w.root.isEmpty ? Sandbox.isWithin(w.home, cwd) : Sandbox.isWithin(cwd, w.root)
    }

    /// Each conversation that is or was in ~/.codex/sessions: where it began, as it
    /// said when first seen there. A sandbox can rewrite the first line of one it
    /// has, so what a file says later isn't asked again, or it could pass one off
    /// as another project's and be read into that project's sandboxes.
    private struct Ledger {
        let path: String
        var startedIn: [String: String]
        private var changed = false

        init(_ base: String) {
            path = base + "/codex-conversations.json"
            startedIn = FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        }

        mutating func add(_ id: String, _ cwd: String) {
            startedIn[id] = cwd
            changed = true
        }

        func save() -> Bool { !changed || (try? JSONEncoder().encode(startedIn)).map { SandboxFolders.save(path, $0) } == true }
    }

    /// A file under a name that no sandbox can reach, so that what's checked is what
    /// is then used: macOS can't link a file that is held open.
    private final class Staged {
        let folder: Descriptor
        let name = ".linking-" + UUID().uuidString
        let file: Descriptor
        let info: stat

        init?(_ name: String, in at: Descriptor, by folder: Descriptor) {
            guard linkat(at.fd, name, folder.fd, self.name, 0) == 0 else { return nil }
            guard let file = Descriptor(openat(folder.fd, self.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)),
                  let info = file.info, info.st_mode & S_IFMT == S_IFREG else {
                unlinkat(folder.fd, self.name, 0)
                return nil
            }
            (self.folder, self.file, self.info) = (folder, file, info)
        }
        deinit { unlinkat(folder.fd, name, 0) }
    }

    private static func same(_ a: stat, _ b: stat) -> Bool { a.st_dev == b.st_dev && a.st_ino == b.st_ino }

    /// Links the workspace's conversations into its folder, and notes where every
    /// one in ~/.codex/sessions began.
    /// - Returns: whether they're on another volume, so copies were made.
    private static func linkIn(_ folder: String, _ w: Workspace, _ ledger: inout Ledger) -> Bool {
        guard let staging = SandboxSessions.openFolder(folder), let codex = SandboxSessions.openFolder(part, in: staging),
              let real = realSessions(w.home) else { return false }
        if let there = SandboxSessions.info("sessions", in: codex), there.st_mode & S_IFMT != S_IFDIR {
            SandboxFolders.setAside("sessions", in: codex, folder: folder)
        }
        mkdirat(codex.fd, "sessions", 0o700)
        guard let own = SandboxSessions.openFolder("sessions", in: codex) else { return false }
        var otherVolume = false
        var known = ledger
        each(in: real) { at, c in
            func open() -> Descriptor? {
                let held = Descriptor(openat(at.fd, c.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
                return (held?.info?.st_mode ?? 0) & S_IFMT == S_IFREG ? held : nil
            }
            if known.startedIn[c.id] == nil {
                guard let file = open(), let cwd = startedIn(file, c.id) else { return }
                // Begun outside: one begun in a sandbox was noted when it was published.
                known.add(c.id, Sandbox.realPath(cwd))
            }
            guard !w.root.isEmpty, belongs(known.startedIn[c.id] ?? "", w), let there = SandboxSessions.info(c.name, in: at),
                  there.st_mode & S_IFMT == S_IFREG, let to = dayFolder(c, in: own) else { return }
            let mine = SandboxSessions.info(c.name, in: to)
            if let mine, same(mine, there) { return }
            if there.st_dev != staging.info?.st_dev {
                otherVolume = true
                if mine == nil { _ = SandboxSessions.copy(c.name, in: at, to: c.name, in: to) }
                return
            }
            guard let staged = Staged(c.name, in: at, by: staging) else { return }
            if mine == nil {
                linkat(staging.fd, staged.name, to.fd, c.name, 0)
            } else if let held = Descriptor(openat(to.fd, c.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)),
                      (held.info?.st_mode ?? 0) & S_IFMT == S_IFREG, continues(staged.file, held) {
                // Codex outside writes a new file when it unpacks an old conversation.
                // The one here then gives way if that has all of it; else each keeps its own.
                renameat(staging.fd, staged.name, to.fd, c.name)
            }
        }
        ledger = known
        return otherVolume
    }

    /// Whether `longer` begins with all of `shorter`.
    private static func continues(_ longer: Descriptor, _ shorter: Descriptor) -> Bool {
        var a = [UInt8](repeating: 0, count: 1 << 20), b = a, at: off_t = 0
        while true {
            let count = pread(shorter.fd, &b, b.count, at)
            if count <= 0 { return count == 0 }
            guard pread(longer.fd, &a, count, at) == count, a[..<count] == b[..<count] else { return false }
            at += off_t(count)
        }
    }

    /// Every conversation's id in ~/.codex, whatever file it's in.
    private static func knownOutside(_ home: String) -> Set<String> {
        var out: Set<String> = []
        for top in ["sessions", "archived_sessions"] {
            var pending = [Sandbox.realPath(home + "/.codex/" + top)]
            while let folder = pending.popLast() {
                for (name, isFolder) in Sandbox.contents(of: folder) {
                    if isFolder { pending.append(folder + "/" + name) } else if let id = id(of: name, compressed: true) { out.insert(id) }
                }
            }
        }
        return out
    }

    /// Links conversations begun in the workspace's sandboxes into ~/.codex/sessions.
    /// Only a regular file named as Codex does, whose own first line says it is that
    /// conversation and began in the workspace; never over or beside one that's
    /// there. One that was there once and is gone was deleted: it isn't put back.
    /// - Parameter closing: no more is coming (a copy is made where a link can't be).
    /// - Returns: whether every conversation in the folder is in ~/.codex/sessions.
    @discardableResult
    static func publish(_ folder: String, closing: Bool) -> Bool {
        guard let w = SandboxFolders.workspace(of: folder), Sandbox.isFolder(w.home + "/.codex"),
              let lock = takeLock(SandboxFolders.base(home: w.home)),
              let staging = SandboxSessions.openFolder(folder), let codex = SandboxSessions.openFolder(part, in: staging) else { return false }
        defer { withExtendedLifetime(lock) {} }
        guard let own = SandboxSessions.openFolder("sessions", in: codex) else { return true }  // none yet
        guard let real = realSessions(w.home, create: true) else { return false }
        var ledger = Ledger(SandboxFolders.base(home: w.home)), outside: Set<String>?, complete = true
        each(in: own) { at, c in
            guard let here = SandboxSessions.info(c.name, in: at), here.st_mode & S_IFMT == S_IFREG else { return }  // not a conversation
            if ledger.startedIn[c.id] != nil {
                // Codex packs old ones, and gives the packed file the time of the one it was.
                if let there = SandboxSessions.info(c.path, in: real) {
                    complete = complete && same(here, there)
                } else {
                    let packed = SandboxSessions.info(c.path + ".zst", in: real)
                    complete = complete && packed.map { here.st_mtimespec.tv_sec <= $0.st_mtimespec.tv_sec } == true
                }
                return
            }
            guard let staged = Staged(c.name, in: at, by: staging), let cwd = startedIn(staged.file, c.id), belongs(cwd, w) else {
                complete = false
                return
            }
            let there = outside ?? knownOutside(w.home)
            outside = there
            guard !there.contains(c.id), let to = dayFolder(c, in: real) else {
                complete = false
                return
            }
            let placed = to.info?.st_dev == staged.info.st_dev
                ? linkat(staging.fd, staged.name, to.fd, c.name, 0) == 0
                : closing && SandboxSessions.copy(staged.name, in: staging, to: c.name, in: to)
            if placed {
                ledger.add(c.id, cwd)
            } else {
                complete = false
            }
        }
        return ledger.save() && complete
    }

    /// Publishes for every workspace, and deletes the folders of those that are gone
    /// from disk, not in `live` and unused for `age`, once each conversation in them
    /// is in ~/.codex too.
    /// - Parameter live: the workspaces of the sandboxed panes that run.
    public static func tidy(home: String, live: Set<String>, unusedFor age: TimeInterval = 24 * 60 * 60) {
        for folder in SandboxFolders.all(home: home, with: part) {
            guard let w = SandboxFolders.workspace(of: folder) else { continue }
            let complete = publish(folder, closing: !live.contains(w.root))
            guard complete, !live.contains(w.root), SandboxFolders.isGone(w, folder, unusedFor: age) else { continue }
            try? FileManager.default.removeItem(atPath: folder + "/" + part)
            SandboxFolders.removeIfUnused(folder)
        }
    }

    /// Why a conversation begun in `directory` can't be resumed in a sandboxed pane,
    /// which starts there: it sees only its project's. Nil when it can.
    /// - Parameter usesReal: the person opened ~/.codex to it, with every project's.
    public static func whyNotInSandbox(directory: String?, home: String, usesReal: Bool) -> String? {
        if usesReal { return nil }
        if let directory, Sandbox.isFolder(directory), ApprovalPolicy.projectRoot(from: directory, home: home) != nil { return nil }
        let place = (directory.map { ($0 as NSString).abbreviatingWithTildeInPath }).map { "in \($0), which is no project folder now" } ?? "in a folder it doesn't name"
        return "This Codex conversation was begun \(place), and a sandboxed pane sees only its project's conversations. "
            + SandboxFolders.turnOff
    }

    // MARK: - Logins

    /// Whether Codex has run in the workspace's sandboxes.
    public static func used(home: String, workspace: String) -> Bool {
        Sandbox.contents(of: SandboxFolders.folder(.init(home: home, root: workspace)) + "/" + part).keys.contains { $0.hasSuffix(".sqlite") }
    }

    /// Brings every workspace's copies of Codex's logins (auth.json, and the MCP
    /// servers' .credentials.json) up to date: replaced when the person's changed,
    /// deleted when they signed out. One that can't be read, or isn't a whole login,
    /// changes nothing. Never writes in ~/.codex.
    public static func syncLogins(home: String) {
        let folders = SandboxFolders.all(home: home, with: part)
        guard !folders.isEmpty, let lock = takeLock(SandboxFolders.base(home: home)) else { return }
        defer { withExtendedLifetime(lock) {} }
        for folder in folders { syncLogins(into: folder, home: Sandbox.realPath(home)) }
    }

    private static func syncLogins(into folder: String, home: String) {
        guard let codex = SandboxSessions.openFolder(folder + "/" + part) else { return }
        for name in logins {
            let saved = SandboxFolders.read(home + "/.codex/" + name), note = folder + "/copied-" + name
            if saved.gone {
                // Only what was copied in: a sign-in made in here stays in here. That
                // one has a refresh token, which a copy never does.
                guard SandboxSessions.exists(note) else { continue }
                if !hasRefreshToken(SandboxFolders.read(name, in: codex).data) { unlinkat(codex.fd, name, 0) }
                unlink(note)
                continue
            }
            guard let data = saved.data, let copy = name == "auth.json" ? loginForSandbox(data) : credentialsForSandbox(data) else { continue }
            _ = SandboxFolders.save(note, Data())
            if SandboxSessions.info(name, in: codex).map({ $0.st_mode & 0o777 }) == 0o600,
               SandboxFolders.read(name, in: codex).data == copy { continue }
            _ = SandboxFolders.save(name, copy, in: codex, staging: folder)
        }
    }

    /// Without anything called refresh_token, however deep. `blank` keeps the field,
    /// empty: Codex takes an auth.json that lacks it for no login at all.
    private static func withoutRefreshTokens(_ value: Any, blank: Bool) -> Any {
        if let list = value as? [Any] { return list.map { withoutRefreshTokens($0, blank: blank) } }
        guard let object = value as? [String: Any] else { return value }
        var out: [String: Any] = [:]
        for (key, value) in object {
            if key != "refresh_token" { out[key] = withoutRefreshTokens(value, blank: blank) } else if blank { out[key] = "" }
        }
        return out
    }

    private static func hasRefreshToken(_ data: Data?) -> Bool {
        func has(_ value: Any) -> Bool {
            if let list = value as? [Any] { return list.contains(where: has) }
            guard let object = value as? [String: Any] else { return false }
            return object.contains { $0.key == "refresh_token" ? ($0.value as? String)?.isEmpty == false : has($0.value) }
        }
        return data.flatMap { try? JSONSerialization.jsonObject(with: $0) }.map(has) ?? false
    }

    private static func object(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
    private static func json(_ value: Any) -> Data? { try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) }

    private static func credentialsForSandbox(_ saved: Data) -> Data? {
        object(saved).flatMap { json(withoutRefreshTokens($0, blank: false)) }
    }

    /// What a sandbox gets of a saved login: all of it but the refresh token. Nil
    /// when `saved` isn't a usable login.
    static func loginForSandbox(_ saved: Data) -> Data? {
        guard let login = object(saved) else { return nil }
        if let tokens = login["tokens"] as? [String: Any] {
            for name in ["id_token", "access_token"] where (tokens[name] as? String ?? "").isEmpty { return nil }
        } else {
            let keys = ["OPENAI_API_KEY", "personal_access_token", "agent_identity", "bedrock_api_key", "bedrock_access_keys"]
            guard keys.contains(where: { (login[$0] as? String)?.isEmpty == false || (login[$0] as? [String: Any])?.isEmpty == false }) else { return nil }
        }
        return json(withoutRefreshTokens(login, blank: true))
    }

    /// When a login's access token expires; nil for one that doesn't, such as an API
    /// key, or that doesn't say.
    static func expiry(_ saved: Data) -> Date? {
        guard let token = (object(saved)?["tokens"] as? [String: Any])?["access_token"] as? String else { return nil }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var claims = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        claims += String(repeating: "=", count: (4 - claims.count % 4) % 4)
        guard let data = Data(base64Encoded: claims), let exp = object(data)?["exp"] as? Double, exp > 0 else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// The person's own, as saved.
    static func savedLogin(home: String) -> Data? { SandboxFolders.read(home + "/.codex/auth.json").data }
}
