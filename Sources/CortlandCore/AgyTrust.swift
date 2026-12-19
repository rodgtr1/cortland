import Foundation

/// agy (Antigravity's CLI) asks "Do you trust the contents of this project?"
/// in any folder not listed, by exact path, in `trustedWorkspaces` of
/// `~/.gemini/antigravity-cli/settings.json`; a trusted parent doesn't count.
/// So each worktree Cortland makes would stop an agy worker, reviewer, or
/// drafter at that prompt.
///
/// `cortlandd`'s queue adds an item's worktree there right before an agy
/// session starts in it, **only when the repository's main checkout is already
/// listed** (the same repository: no new trust), and removes only the entries
/// Cortland added (tracked in `agy-trusted.json`) once their folder is gone.
public enum AgyTrust {
    public enum Added: Equatable, Sendable {
        case added
        case alreadyThere
        case mainNotTrusted
        case noList
        case badPath
    }

    private static let listKey = "trustedWorkspaces"
    private static let fileLock = NSLock()
    private static let homeLock = NSLock()
    nonisolated(unsafe) private static var testHomeOverride = ""

    public static func setHomeForTesting(_ home: String) {
        homeLock.lock()
        testHomeOverride = home
        homeLock.unlock()
    }

    public static func homeForTesting() -> String {
        homeLock.lock()
        let h = testHomeOverride
        homeLock.unlock()
        return h
    }

    private static func resolvedHome(_ explicit: String? = nil) -> String {
        if let explicit, !explicit.isEmpty { return explicit }
        let override = homeForTesting()
        if !override.isEmpty { return override }
        return NSHomeDirectory()
    }

    public static func settingsPath(home: String? = nil) -> String {
        (resolvedHome(home) as NSString).appendingPathComponent(".gemini/antigravity-cli/settings.json")
    }

    public static func ledgerPath(home: String? = nil) -> String {
        (resolvedHome(home) as NSString).appendingPathComponent("Library/Application Support/Cortland/agy-trusted.json")
    }

    /// Whether `argv` starts `agy` (by its program's basename).
    public static func isAgyCommand(_ argv: [String]) -> Bool {
        guard let first = argv.first, !first.isEmpty else { return false }
        let name = (first as NSString).lastPathComponent
        return name == "agy" || name == "antigravity"
    }

    private static func clean(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    private static func canonical(_ path: String) -> String {
        guard path.hasPrefix("/") else { return "" }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private static func samePath(_ a: String, _ b: String) -> Bool {
        if clean(a) == clean(b) { return true }
        guard a.hasPrefix("/"), b.hasPrefix("/") else { return false }
        let ca = canonical(a), cb = canonical(b)
        return !ca.isEmpty && ca == cb
    }

    private static func stringList(_ settings: [String: Any]) -> [String]? {
        guard let raw = settings[listKey] as? [Any] else { return nil }
        var out: [String] = []
        out.reserveCapacity(raw.count)
        for item in raw {
            guard let s = item as? String else { return nil }
            out.append(s)
        }
        return out
    }

    /// Appends `worktree` to `trustedWorkspaces` if `mainCheckout` is already
    /// in it and `worktree` isn't.
    public static func addTrusted(
        _ settings: inout [String: Any],
        mainCheckout: String,
        worktree: String
    ) -> Added {
        guard !mainCheckout.isEmpty, !worktree.isEmpty,
              mainCheckout.hasPrefix("/"), worktree.hasPrefix("/") else {
            return .badPath
        }
        guard var list = stringList(settings) else { return .noList }
        var mainTrusted = false
        for entry in list {
            if samePath(entry, worktree) { return .alreadyThere }
            if samePath(entry, mainCheckout) { mainTrusted = true }
        }
        guard mainTrusted else { return .mainNotTrusted }
        list.append(clean(worktree))
        settings[listKey] = list
        return .added
    }

    /// Removes each of `paths` from `trustedWorkspaces`, keeping all other
    /// entries and their order. Returns how many entries were removed.
    @discardableResult
    public static func removeTrusted(_ settings: inout [String: Any], paths: [String]) -> Int {
        guard let list = stringList(settings), !paths.isEmpty else { return 0 }
        let cleaned = Set(paths.map(clean))
        var kept: [String] = []
        var removed = 0
        for entry in list {
            if cleaned.contains(clean(entry)) {
                removed += 1
            } else {
                kept.append(entry)
            }
        }
        if removed > 0 { settings[listKey] = kept }
        return removed
    }

    // MARK: - File-level operations (thread-safe)

    private static func appendLog(_ log: inout String, _ line: String) {
        if !log.isEmpty { log += "\n" }
        log += line
    }

    private static func loadJSONObject(at path: String) -> (obj: [String: Any]?, error: String) {
        guard FileManager.default.fileExists(atPath: path) else {
            return (nil, "\(path) doesn't exist")
        }
        guard let data = FileManager.default.contents(atPath: path) else {
            return (nil, "can't read \(path)")
        }
        guard let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, "\(path) isn't a JSON object; left alone")
        }
        return (parsed, "")
    }

    /// Writes `data` atomically to `path` (following a symlink to its target so
    /// dotfile symlinks stay intact).
    private static func saveAtomic(_ data: Data, to path: String) -> String {
        let fm = FileManager.default
        let target: String
        if let attrs = try? fm.attributesOfItem(atPath: path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard !resolved.isEmpty else { return "can't write \(path): it's a link to nothing" }
            target = resolved
        } else {
            target = path
        }
        let dir = (target as NSString).deletingLastPathComponent
        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let tmp = URL(fileURLWithPath: dir).appendingPathComponent(".\((target as NSString).lastPathComponent).tmp.\(UUID().uuidString.prefix(8))")
            try data.write(to: tmp, options: .atomic)
            _ = try fm.replaceItemAt(URL(fileURLWithPath: target), withItemAt: tmp)
            return ""
        } catch {
            // If target doesn't exist yet, replaceItemAt fails; fall back to direct atomic write.
            do {
                try data.write(to: URL(fileURLWithPath: target), options: .atomic)
                return ""
            } catch {
                return "can't write \(path): \(error.localizedDescription)"
            }
        }
    }

    private static func encodeJSON(_ obj: [String: Any]) -> Data? {
        guard var data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        data.append(0x0A)
        return data
    }

    private static func loadLedger(path: String) -> [[String: Any]] {
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = obj["entries"] as? [[String: Any]] else {
            return []
        }
        return entries
    }

    private static func saveLedger(_ entries: [[String: Any]], path: String) -> String {
        if entries.isEmpty && !FileManager.default.fileExists(atPath: path) { return "" }
        guard let data = encodeJSON(["entries": entries]) else { return "can't encode ledger" }
        return saveAtomic(data, to: path)
    }

    /// Trusts `worktree` for agy if `mainCheckout` is already trusted, recording
    /// it in Cortland's ledger once `settings.json` is saved. Returns true if
    /// `worktree` is now trusted.
    @discardableResult
    public static func trustWorktree(
        mainCheckout: String,
        worktree: String,
        log: inout String
    ) -> Bool {
        guard !mainCheckout.isEmpty, !worktree.isEmpty, !samePath(mainCheckout, worktree) else {
            return false
        }
        fileLock.lock()
        defer { fileLock.unlock() }

        let sPath = settingsPath()
        let lPath = ledgerPath()
        var ledger = loadLedger(path: lPath)
        let loaded = loadJSONObject(at: sPath)
        guard var obj = loaded.obj else {
            appendLog(&log, "agy trust: \(loaded.error)")
            return false
        }
        let wt = clean(worktree)
        switch addTrusted(&obj, mainCheckout: mainCheckout, worktree: wt) {
        case .alreadyThere:
            return true
        case .noList:
            appendLog(&log, "agy trust: \(sPath) has no trustedWorkspaces list; left alone")
            return false
        case .mainNotTrusted:
            appendLog(&log, "agy trust: \(mainCheckout) isn't trusted, so its worktree \(wt) isn't either")
            return false
        case .badPath:
            appendLog(&log, "agy trust: \(mainCheckout) or \(wt) isn't an absolute path; left alone")
            return false
        case .added:
            break
        }
        guard let bytes = encodeJSON(obj) else {
            appendLog(&log, "agy trust: couldn't encode \(sPath)")
            return false
        }
        let saveErr = saveAtomic(bytes, to: sPath)
        if !saveErr.isEmpty {
            appendLog(&log, "agy trust: \(saveErr)")
            return false
        }
        // Record only after settings.json succeeded.
        ledger.append(["path": wt, "added": Int64(Date().timeIntervalSince1970 * 1000)])
        let ledgerErr = saveLedger(ledger, path: lPath)
        if !ledgerErr.isEmpty {
            appendLog(&log, "agy trust: trusted \(wt) but couldn't record it as Cortland's (\(ledgerErr)); it stays trusted")
            return true
        }
        appendLog(&log, "agy trust: trusted \(wt) (its main checkout is)")
        return true
    }

    /// Untrusts entries Cortland added whose worktree folder no longer exists.
    /// Never touches entries added by the user.
    public static func forgetGone(log: inout String) {
        fileLock.lock()
        defer { fileLock.unlock() }

        let lPath = ledgerPath()
        let ledger = loadLedger(path: lPath)
        guard !ledger.isEmpty else { return }

        var kept: [[String: Any]] = []
        var gone: [String] = []
        for entry in ledger {
            guard let p = entry["path"] as? String, !p.isEmpty else { continue }
            if FileManager.default.fileExists(atPath: p) {
                kept.append(entry)
            } else {
                gone.append(p)
            }
        }
        guard !gone.isEmpty else { return }

        let sPath = settingsPath()
        let loaded = loadJSONObject(at: sPath)
        if var obj = loaded.obj {
            if removeTrusted(&obj, paths: gone) > 0, let bytes = encodeJSON(obj) {
                let err = saveAtomic(bytes, to: sPath)
                if !err.isEmpty {
                    appendLog(&log, "agy trust: \(err)")
                    return // keep in ledger to retry next time
                }
            }
        } else if FileManager.default.fileExists(atPath: sPath) {
            appendLog(&log, "agy trust: \(loaded.error)")
            return
        }
        let ledgerErr = saveLedger(kept, path: lPath)
        if !ledgerErr.isEmpty {
            appendLog(&log, "agy trust: \(ledgerErr)")
            return
        }
        appendLog(&log, "agy trust: untrusted \(gone.joined(separator: ", ")) (removed)")
    }
}
