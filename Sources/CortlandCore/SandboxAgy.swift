import Darwin
import Foundation
import SandboxCheck

/// agy (Antigravity's CLI) in a sandboxed pane. ~/.gemini/antigravity-cli holds every
/// project's conversations, so a pane's agy gets a folder of its workspace's instead
/// (--gemini_dir, which Cortland's `agy` adds), as with Codex: `SandboxFolders`. The
/// rules are those of the Linux app's agysandbox.cpp.
///
/// An agy conversation is a database and a folder of files, which can't have two
/// names safely. So one begun in a sandbox stays in the workspace's folder, and
/// ~/.gemini/antigravity-cli gets links to it: conversations/<id>.db and brain/<id>.
///
/// agy outside follows whatever is in there, and a sandbox could swap a file for a
/// link to any other. So the links are there only while no sandbox has the folder:
/// they're removed before one starts, and put back when the last has ended and the
/// folder holds nothing but plain files and folders. Whether one runs is asked of
/// macOS, for each process: nothing depends on cortlandd living to see the end.
///
/// When agy outside has one of the conversations open, a sandbox gets another folder
/// of the workspace's. The conversations of all are brought into one again when none
/// is in use.
public enum SandboxAgy {
    typealias Workspace = SandboxFolders.Workspace
    typealias Descriptor = SandboxSessions.Descriptor

    static let part = "agy"
    /// Ends like the real one, by which a log's agent is known.
    static let real = "/.gemini/antigravity-cli"
    private static let login = "antigravity-oauth-token"
    /// How long a pane may take from being prepared to its sandbox running.
    private static let startingSeconds: TimeInterval = 60

    /// Read-only in a sandbox, and linked into its folder: of the CLI's own, and
    /// what's beside it in ~/.gemini.
    static let settings = ["settings.json", "bin", "builtin", "updater"]
    /// agy's own server and terminals: each pane's agy runs in its own sandbox only.
    static let privateState = ["daemon", "persistent_terminals"]
    /// Every project's conversations and what's kept of them, such as the cache's list
    /// of their titles, and the login.
    static func isPrivate(_ name: String) -> Bool {
        ["conversations", "brain", "implicit", "annotations", "scratch", "media_cas", "log", "cli.log", "cache", login].contains(name)
            || ["history.jsonl", "conversation_summaries.db", "jetbox_summaries_proto.pb"].contains { name.hasPrefix($0) }
    }
    /// Of Antigravity's other apps, whose conversations agy doesn't use.
    static let otherApps = ["antigravity", "antigravity-ide"]

    /// One of a workspace's folders, <workspace>/agy/<n>: what a sandbox sees, and
    /// beside it a note for each pane about to start.
    struct Slot {
        var path: String
        /// For --gemini_dir.
        var gemini: String { path + "/.gemini" }
        var data: String { path + SandboxAgy.real }
        var starting: String { path + "/starting" }
        /// The digest of the login last copied in.
        var note: String { path + "/login" }
    }

    // MARK: - For a pane

    /// Gets one of the workspace's folders ready for a pane that is about to start.
    /// - Parameters:
    ///   - scripts: scripts right in the CLI's folder, read-only as its settings.
    ///   - isUsed: the person has agy (`PaneLaunch`), so hears about its login.
    ///   - keychain: the person's login (`keychainLogin`).
    static func prepare(_ w: Workspace, paneID: String, scripts: [String] = [], isUsed: Bool,
                        keychain: (String) -> Login = keychainLogin) -> (gemini: String?, notice: String?) {
        let base = SandboxFolders.base(home: w.home)
        let failed: (String?, String?) = (nil, "agy can't start here: \(SandboxFolders.folder(w)) can't be written.")
        // Before the lock: macOS may ask the person about it.
        let login = isUsed ? savedLogin(home: w.home, keychain: keychain) : .none
        guard let folder = SandboxFolders.make(w, part), let lock = takeLock(base) else { return failed }
        defer { withExtendedLifetime(lock) {} }

        // One that a sandbox of the workspace has is shared with it: its links are
        // gone. Else the first that agy outside isn't using.
        let all = slots(in: folder)
        var chosen: Slot?, idle: [Slot] = [], busyOutside = false
        for slot in all {
            guard isFree(slot) else {
                if chosen == nil {
                    chosen = slot
                    removeLinks(to: slot, home: w.home)
                }
                continue
            }
            // Removed first and looked at after: from then on none can be opened.
            // One that was being opened just then shows a moment later.
            let linked = removeLinks(to: slot, home: w.home)
            if !linked.isEmpty { usleep(100_000) }
            if isOpenOutside(slot, home: w.home, linked) {
                putLinks(to: slot, home: w.home)
                busyOutside = true
            } else {
                idle.append(slot)
            }
        }
        if chosen == nil, !idle.isEmpty { chosen = idle.removeFirst() }
        let last = all.last.flatMap { Int(($0.path as NSString).lastPathComponent) } ?? 0
        let slot = chosen ?? Slot(path: "\(folder)/\(part)/\(last + 1)")
        for made in [slot.data, slot.starting] { SandboxSessions.makeFolder(made) }
        // Before anything else can let go of it: from here the links stay away.
        guard let gemini = SandboxSessions.openFolder(slot.gemini), let data = SandboxSessions.openFolder(slot.data),
              SandboxFolders.save(slot.starting + "/" + (paneID.isEmpty ? "pane" : paneID), Data()) else {
            for slot in slots(in: folder) where isFree(slot) { putLinks(to: slot, home: w.home) }
            return failed
        }
        for other in idle where isFree(other) { merge(other, into: slot) }
        // A sign-in made in the workspace's other folder.
        if chosen == nil, let (other, own) = all.lazy.compactMap({ other in signIn(in: SandboxSessions.openFolder(other.data)).map { (other, $0) } }).first,
           SandboxFolders.save(self.login, own, in: data, staging: slot.path), let copied = SandboxFolders.read(other.note).data {
            _ = SandboxFolders.save(slot.note, copied)
        }
        link(slot, gemini, data, home: w.home, scripts: scripts)
        copyFirstRun(slot, data, home: w.home)
        sync(login, into: slot, data)

        var notices: [String] = []
        if isUsed {
            let signedIn = signIn(in: data) != nil
            let own = signedIn && SandboxSessions.exists(slot.note) ? "It uses the copy made of your login earlier."
                : signedIn ? "It uses the sign-in made in this project's sandboxed panes." : "Sign in to agy once in here, for this project's sandboxed panes."
            switch login {
            case .saved: break
            case .keychain: notices.append("agy uses a copy of your login from the keychain here.")
            case .none: notices.append("There's no agy login in your keychain. \(own)")
            case .refused(let why): notices.append("agy's login couldn't be read from your keychain (\(why)). \(own)")
            }
        }
        if busyOutside {
            notices.append("agy outside this sandbox has a conversation of this workspace open, so the ones begun in earlier sandboxed "
                + "panes can't be resumed here. Close that agy, then open a new sandboxed pane, to have them again.")
        }
        return (slot.gemini, notices.isEmpty ? nil : notices.joined(separator: "\n  "))
    }

    /// Everything in ~/.gemini but Antigravity's folders, and the CLI's settings.
    private static func link(_ slot: Slot, _ gemini: Descriptor, _ data: Descriptor, home: String, scripts: [String]) {
        let there = Set(Sandbox.contents(of: home + "/.gemini").keys).subtracting(otherApps + ["antigravity-cli"])
        for name in there.union(SandboxFolders.links(in: gemini)) {
            SandboxFolders.setLink(name, to: there.contains(name) ? home + "/.gemini/" + name : nil, in: gemini, folder: slot.path)
        }
        let items = Set(settings + scripts)
        for name in items.union(SandboxFolders.links(in: data)) {
            let target = home + real + "/" + name
            SandboxFolders.setLink(name, to: items.contains(name) && SandboxSessions.exists(target) ? target : nil, in: data, folder: slot.path)
        }
    }

    /// Or agy asks its first questions again, in every workspace.
    private static func copyFirstRun(_ slot: Slot, _ data: Descriptor, home: String) {
        mkdirat(data.fd, "cache", 0o700)
        for item in ["installation_id", "jetski_state.pbtxt", "cache/onboarding.json"] {
            let name = (item as NSString).lastPathComponent
            guard let to = item == name ? data : SandboxSessions.openFolder("cache", in: data), SandboxSessions.info(name, in: to) == nil,
                  let saved = SandboxFolders.read(home + real + "/" + item).data else { continue }
            _ = SandboxFolders.save(name, saved, in: to, staging: slot.path)
        }
    }

    // MARK: - Links outside

    /// The sandbox of a pane has ended, or never started: puts the workspace's links
    /// back. False when a sandbox still has them, or is just ending.
    static func ended(_ folder: String, paneID: String) -> Bool {
        guard let w = SandboxFolders.workspace(of: folder), Sandbox.isFolder(folder + "/" + part) else { return true }
        guard let lock = takeLock(SandboxFolders.base(home: w.home)) else { return false }
        defer { withExtendedLifetime(lock) {} }
        var all = true
        for slot in slots(in: folder) {
            unlink(slot.starting + "/" + paneID)
            if isFree(slot) { putLinks(to: slot, home: w.home) } else { all = false }
        }
        return all
    }

    /// The same for every workspace, as after a crash. Brings the copies of a login
    /// that's kept in a file up to date too, and deletes the folders without
    /// conversations of workspaces that are gone from disk and unused for `age`.
    public static func refresh(home: String, unusedFor age: TimeInterval = 24 * 60 * 60) {
        let folders = SandboxFolders.all(home: home, with: part), home = Sandbox.realPath(home)
        guard !folders.isEmpty, let lock = takeLock(SandboxFolders.base(home: home)) else { return }
        defer { withExtendedLifetime(lock) {} }
        // Not the keychain's: asking for that each minute could ask the person too.
        let file = fileLogin(home: home)
        for folder in folders {
            guard let w = SandboxFolders.workspace(of: folder) else { continue }
            let gone = SandboxFolders.isGone(w, folder, unusedFor: age)
            var empty = true
            for slot in slots(in: folder) {
                if let file, let data = SandboxSessions.openFolder(slot.data) { sync(.saved(file), into: slot, data) }
                if !gone, isLinked(slot, home: home) { continue }
                let idle = isFree(slot)
                if idle { putLinks(to: slot, home: home) }
                // Conversations are only here, so a folder with any is kept.
                if gone, idle, conversations(in: slot).isEmpty { try? FileManager.default.removeItem(atPath: slot.path) } else { empty = false }
            }
            if gone, empty {
                rmdir(folder + "/" + part)
                SandboxFolders.removeIfUnused(folder)
            }
        }
    }

    private static func takeLock(_ base: String) -> Descriptor? { SandboxFolders.lock(base + "/agy.lock") }

    static func slots(in folder: String) -> [Slot] {
        Sandbox.contents(of: folder + "/" + part).filter(\.value).keys.compactMap(Int.init).filter { $0 > 0 }.sorted()
            .map { Slot(path: "\(folder)/\(part)/\($0)") }.filter { SandboxSessions.openFolder($0.data) != nil }
    }

    private static func isID(_ name: String) -> Bool {
        name.range(of: "^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$", options: .regularExpression) != nil
    }

    static func conversations(in slot: Slot) -> [String] {
        Sandbox.contents(of: slot.data + "/conversations").compactMap { name, isFolder in
            let id = String(name.dropLast(3))
            return !isFolder && name.hasSuffix(".db") && isID(id) ? id : nil
        }.sorted()
    }

    /// The two folders the links are in, which may themselves be links.
    private static func linkFolders(_ home: String, create: Bool = false) -> [(folder: Descriptor, inside: String, suffix: String)] {
        guard Sandbox.isFolder(home + real) else { return [] }
        return [("/conversations", ".db"), ("/brain", "")].compactMap { name, suffix in
            if create { SandboxSessions.makeFolder(home + real + name) }
            return SandboxSessions.openFolder(Sandbox.realPath(home + real + name)).map { ($0, name + "/", suffix) }
        }
    }

    /// Removes every link into the slot, whatever it's called, and names the
    /// conversations they were of.
    @discardableResult
    private static func removeLinks(to slot: Slot, home: String) -> Set<String> { links(to: slot, home: home, remove: true) }

    /// Names the conversations that have links into the slot, and with `remove`
    /// takes those links away.
    private static func links(to slot: Slot, home: String, remove: Bool = false) -> Set<String> {
        var ids: Set<String> = []
        for (folder, _, suffix) in linkFolders(home) {
            for name in SandboxSessions.entries(folder) where SandboxFolders.linkTarget(name, in: folder)?.hasPrefix(slot.path + "/") == true {
                if remove { unlinkat(folder.fd, name, 0) }
                ids.insert(name.hasSuffix(".db") ? String(name.dropLast(suffix.isEmpty ? 0 : 3)) : name)
            }
        }
        return ids
    }

    /// Links a slot's conversations into ~/.gemini/antigravity-cli, but for those that
    /// aren't safe, or whose name is taken there. Only while the slot is free.
    private static func putLinks(to slot: Slot, home: String) {
        let ids = conversations(in: slot)
        guard !ids.isEmpty else { return }
        let outside = linkFolders(home, create: true)
        guard outside.count == 2 else { return }
        for id in ids where isSafe(slot, id) {
            let links = outside.map { (folder: $0.folder, name: id + $0.suffix, target: slot.data + $0.inside + id + $0.suffix) }
            // Both or neither: half of each would mix two conversations.
            guard links.allSatisfy({ SandboxSessions.info($0.name, in: $0.folder) == nil || SandboxFolders.linkTarget($0.name, in: $0.folder) == $0.target })
            else { continue }
            // The database last, as that's what makes it a conversation.
            for link in links.reversed() where SandboxSessions.exists(link.target) { symlinkat(link.target, link.folder.fd, link.name) }
        }
    }

    private static func isLinked(_ slot: Slot, home: String) -> Bool {
        conversations(in: slot).allSatisfy { SandboxSessions.isLink("\(home)\(real)/conversations/\($0).db") }
    }

    /// Whether agy outside can be let into a conversation. Only while the slot is
    /// free: anything can change in it otherwise.
    private static func isSafe(_ slot: Slot, _ id: String) -> Bool {
        guard let data = SandboxSessions.openFolder(slot.data), let databases = SandboxSessions.openFolder("conversations", in: data) else { return false }
        for suffix in [".db", ".db-wal", ".db-shm", ".db-journal"] {
            guard let there = SandboxSessions.info(id + suffix, in: databases) else {
                if suffix == ".db" { return false }
                continue
            }
            guard there.st_mode & S_IFMT == S_IFREG, there.st_nlink == 1 else { return false }
        }
        guard SandboxSessions.info("brain", in: data) != nil else { return true }
        guard let brain = SandboxSessions.openFolder("brain", in: data) else { return false }
        guard let there = SandboxSessions.info(id, in: brain) else { return true }
        return there.st_mode & S_IFMT == S_IFDIR && isPlain(id, in: brain)
    }

    /// Whether everything under a name is a plain file with no other name, or a
    /// folder of those.
    private static func isPlain(_ name: String, in at: Descriptor, depth: Int = 0) -> Bool {
        guard let there = SandboxSessions.info(name, in: at) else { return false }
        if there.st_mode & S_IFMT == S_IFREG { return there.st_nlink == 1 }
        guard there.st_mode & S_IFMT == S_IFDIR, depth <= 64, let folder = SandboxSessions.openFolder(name, in: at) else { return false }
        return SandboxSessions.entries(folder).allSatisfy { isPlain($0, in: folder, depth: depth + 1) }
    }

    /// Brings the conversations of `from` into `to`, by name: nothing is copied, and
    /// no agy has them open. One that `to` has already stays.
    private static func merge(_ from: Slot, into to: Slot) {
        guard let source = SandboxSessions.openFolder(from.data), let target = SandboxSessions.openFolder(to.data),
              let databases = SandboxSessions.openFolder("conversations", in: source) else { return }
        for name in ["conversations", "brain"] { mkdirat(target.fd, name, 0o700) }
        guard let newDatabases = SandboxSessions.openFolder("conversations", in: target),
              let newBrain = SandboxSessions.openFolder("brain", in: target) else { return }
        let brain = SandboxSessions.openFolder("brain", in: source)
        for id in conversations(in: from) where SandboxSessions.info(id + ".db", in: newDatabases) == nil {
            // The database last: until it's there, the conversation counts as here and
            // what's left is moved the next time.
            if let brain { renameatx_np(brain.fd, id, newBrain.fd, id, UInt32(RENAME_EXCL)) }
            for suffix in [".db-journal", ".db-shm", ".db-wal", ".db"] {
                renameatx_np(databases.fd, id + suffix, newDatabases.fd, id + suffix, UInt32(RENAME_EXCL))
            }
        }
    }

    // MARK: - Who uses a slot

    /// No sandbox has the slot, nor is one about to: waits a moment for one that is
    /// just ending. Only with the lock held, so that none is prepared meanwhile.
    private static func isFree(_ slot: Slot) -> Bool {
        let recent = Date().timeIntervalSince1970 - startingSeconds
        for name in Sandbox.contents(of: slot.starting).keys {
            var info = stat()
            if lstat(slot.starting + "/" + name, &info) == 0, Double(info.st_mtimespec.tv_sec) > recent { return false }
        }
        for _ in 0..<4 {
            if !isInSandbox(slot) { return true }
            usleep(25_000)
        }
        return false
    }

    /// Whether any process runs in a sandbox that has the slot. Asks about each one
    /// there is, and again about those that came meanwhile: one could have been
    /// started by a process that has ended since.
    private static func isInSandbox(_ slot: Slot) -> Bool {
        var asked: Set<pid_t> = [getpid()]
        // Far more rounds than a Mac that isn't a fork bomb needs.
        for _ in 0..<100 {
            let new = processes().filter { asked.insert($0).inserted }
            if new.isEmpty { return false }
            for pid in new where SandboxCaller.isSandboxed(pid: pid) {
                // Another program's sandbox may allow everything, the base too, which
                // no pane's does.
                if cortland_sandbox_may_write(pid, slot.gemini) != 0, cortland_sandbox_may_write(pid, slot.path) == 0 { return true }
            }
        }
        return true
    }

    /// This user's.
    private static func processes() -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 8192)
        let size = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return pids.prefix(max(0, Int(size) / MemoryLayout<pid_t>.stride)).filter { $0 > 0 }
    }

    /// Whether agy outside has one of the slot's conversations open: it holds the
    /// database, and a lock named for the conversation.
    private static func isOpenOutside(_ slot: Slot, home: String, _ linked: Set<String>) -> Bool {
        guard !conversations(in: slot).isEmpty else { return false }
        for id in linked where isID(id) {
            guard let held = Descriptor(open("\(home)\(real)/presence/\(id).lock", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)) else { continue }
            if flock(held.fd, LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK { return true }
        }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: 1024)
        for pid in processes() where pid != getpid() {
            var size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0 else { continue }
            let needed = Int(size) / MemoryLayout<proc_fdinfo>.stride + 32
            if needed > files.count { files = [proc_fdinfo](repeating: proc_fdinfo(), count: needed) }
            size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * MemoryLayout<proc_fdinfo>.stride))
            for file in files.prefix(max(0, Int(size) / MemoryLayout<proc_fdinfo>.stride)) where file.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var info = vnode_fdinfowithpath()
                guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout.size(ofValue: info))) > 0 else { continue }
                let path = withUnsafeBytes(of: &info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                if path.hasPrefix(slot.data + "/") { return true }
            }
        }
        return false
    }

    // MARK: - Login

    enum Login: Equatable {
        /// Kept in a file, as agy does where there's no keychain.
        case saved(Data)
        case keychain(Data)
        case none
        /// It's there or may be, but can't be read.
        case refused(String)
    }

    private static func fileLogin(home: String) -> Data? {
        SandboxFolders.read(home + real + "/" + login).data.flatMap { isLogin($0) ? $0 : nil }
    }

    /// What a slot has.
    private static func signIn(in data: Descriptor?) -> Data? {
        data.flatMap { SandboxFolders.read(login, in: $0).data }.flatMap { isLogin($0) ? $0 : nil }
    }

    private static func savedLogin(home: String, keychain: (String) -> Login) -> Login {
        fileLogin(home: home).map { .saved($0) } ?? keychain(home)
    }

    static func isLogin(_ saved: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: saved) as? [String: Any], let token = object["token"] as? [String: Any] else { return false }
        return ["access_token", "refresh_token"].contains { (token[$0] as? String)?.isEmpty == false }
    }

    /// agy's login in the keychain of whoever's home this is, read as agy itself does:
    /// with macOS's `security`, which agy has made its item readable by. Never in a
    /// sandbox, and what it says is never shown or logged.
    static func keychainLogin(home: String) -> Login {
        // Without a keychain, macOS could offer the person to make one.
        guard Sandbox.contents(of: home + "/Library/Keychains").keys.contains(where: { $0.hasPrefix("login.keychain") }) else { return .none }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "gemini", "-a", "antigravity", "-w"]
        process.environment = ["HOME": home, "PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        guard (try? process.run()) != nil else { return .refused("macOS's security tool didn't start") }
        // It waits while macOS asks the person, for a locked keychain say.
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 20)
        timer.setEventHandler { process.terminate() }
        timer.resume()
        let printed = output.fileHandleForReading.readDataToEndOfFile()
        ended.wait()
        timer.cancel()
        if process.terminationReason == .uncaughtSignal { return .refused("macOS didn't answer in time") }
        guard process.terminationStatus == 0 else {
            return process.terminationStatus == 44 ? .none : .refused("macOS said no")  // errSecItemNotFound
        }
        var text = String(decoding: printed, as: UTF8.self).trimmingCharacters(in: .newlines)
        let encoded = "go-keyring-base64:"
        if text.hasPrefix(encoded) { text = Data(base64Encoded: String(text.dropFirst(encoded.count))).map { String(decoding: $0, as: UTF8.self) } ?? "" }
        let login = Data(text.utf8)
        return isLogin(login) ? .keychain(login) : .refused("it isn't in a form Cortland knows")
    }

    /// Only ever copied in. agy inside renews its own copy, each hour, so that is
    /// replaced only when the person's has changed (`Slot.note`). When theirs is gone
    /// the copy goes too, but not a sign-in made in here.
    private static func sync(_ saved: Login, into slot: Slot, _ data: Descriptor) {
        switch saved {
        case .refused: return
        case .none:
            guard SandboxSessions.exists(slot.note) else { return }
            unlinkat(data.fd, login, 0)
            unlink(slot.note)
        case .saved(let content), .keychain(let content):
            let digest = Data(SandboxFolders.digest(content).utf8)
            if SandboxFolders.read(slot.note).data == digest, signIn(in: data) != nil { return }
            if SandboxFolders.save(login, content, in: data, staging: slot.path) { _ = SandboxFolders.save(slot.note, digest) }
        }
    }

    // MARK: - Session Recall

    /// Each workspace's folders like ~/.gemini/antigravity-cli.
    public static func folders(home: String) -> [String] {
        SandboxFolders.all(home: home, with: part).flatMap { slots(in: $0).map(\.data) }
    }

    /// The workspace whose sandboxes have the file at `path`; nil when it's in none
    /// of their folders, "" for those of panes without a workspace.
    public static func workspace(of path: String) -> String? {
        guard let base = path.range(of: SandboxFolders.inHome + "/"),
              let name = path[base.upperBound...].split(separator: "/").first else { return nil }
        return SandboxFolders.workspace(of: String(path[..<base.upperBound]) + String(name))?.root
    }

    /// What a sandbox wrote is read only where it is: not through a link in it, nor
    /// from anything but a plain file, which could keep a reader waiting.
    public static func isPlainFile(_ path: String) -> Bool {
        guard let base = path.range(of: SandboxFolders.inHome + "/"),
              Sandbox.realPath(path) == Sandbox.realPath(String(path[..<base.upperBound])) + "/" + String(path[base.upperBound...]) else { return false }
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// Whether a conversation can be resumed outside a sandbox now, having put its
    /// links back if they can be. Nil when it can; else why not, and what to do.
    public static func whyNotOutside(_ id: String, home: String) -> String? {
        let home = Sandbox.realPath(home)
        for folder in SandboxFolders.all(home: home, with: part) {
            for slot in slots(in: folder) where conversations(in: slot).contains(id) {
                guard let w = SandboxFolders.workspace(of: folder) else { return nil }
                let lock = takeLock(SandboxFolders.base(home: home)), idle = lock != nil && isFree(slot)
                defer { withExtendedLifetime(lock) {} }
                if idle { putLinks(to: slot, home: home) }
                if SandboxSessions.isLink("\(home)\(real)/conversations/\(id).db") { return nil }
                let place = w.root.isEmpty ? "without a project folder" : "of \((w.root as NSString).abbreviatingWithTildeInPath)"
                guard idle else {
                    return "This agy conversation belongs to the sandboxed panes \(place), and one is still open. "
                        + "Close them, then resume it, or resume it in a sandboxed pane there."
                }
                return "This agy conversation can only be resumed in a sandboxed pane \(place): its files there aren't all plain "
                    + "files, or one of its name exists outside."
            }
        }
        return nil
    }

    /// The same for a sandboxed pane that starts in `directory`: it sees only the
    /// conversations begun in its workspace's sandboxed panes, or with `usesReal`
    /// (the person opened ~/.gemini/antigravity-cli to it) only those begun outside.
    public static func whyNotInSandbox(_ id: String, directory: String, home: String, usesReal: Bool) -> String? {
        let home = Sandbox.realPath(home)
        if usesReal {
            guard folders(home: home).contains(where: { SandboxSessions.exists("\($0)/conversations/\(id).db") }) else { return nil }
            return "This agy conversation was begun in a sandboxed pane with a folder of its project's own. Your extra_rw setting has sandboxed "
                + "panes use ~/.gemini/antigravity-cli instead, and they can't read that folder. " + SandboxFolders.turnOff
        }
        let root = ApprovalPolicy.projectRoot(from: directory, home: home).map { Sandbox.realPath($0) } ?? ""
        let own = SandboxFolders.folder(.init(home: home, root: root))
        if let slot = slots(in: own).first(where: { conversations(in: $0).contains(id) }) {
            // A slot that agy outside has open is left to it (`prepare`), unless a
            // sandbox has it already.
            let lock = takeLock(SandboxFolders.base(home: home))
            defer { withExtendedLifetime(lock) {} }
            guard lock != nil, isFree(slot), isOpenOutside(slot, home: home, links(to: slot, home: home)) else { return nil }
            return "agy outside a sandbox has a conversation of this project open, and this one is kept with it, so a new sandboxed "
                + "pane can't have it. Close that agy, then resume this one."
        }
        for folder in SandboxFolders.all(home: home, with: part) where slots(in: folder).contains(where: { conversations(in: $0).contains(id) }) {
            let there = SandboxFolders.workspace(of: folder)?.root ?? ""
            return "This agy conversation belongs to the sandboxed panes "
                + (there.isEmpty ? "without a project folder" : "of \((there as NSString).abbreviatingWithTildeInPath)") + ". Resume it in one there."
        }
        return "This agy conversation was begun outside a sandbox, and a sandboxed pane sees only those begun in its project's sandboxed "
            + "panes. " + SandboxFolders.turnOff
    }
}
