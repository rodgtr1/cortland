import Darwin
import Foundation

/// A pane's scratch folder for building proof, outside every repository. Its
/// agent finds it in `$CORTLAND_PROOF_DIR`, and edits there are never asked
/// about (ApprovalPolicy.decide).
public enum ProofFolder {
    public static let environmentKey = "CORTLAND_PROOF_DIR"

    /// How to send proof without leaving a file behind, for every text that
    /// asks an agent for it.
    public static let instruction =
        "Pipe the JSON straight to cortland-ctl proof on stdin; if you need a file, put it in $\(environmentKey) when "
        + "it's set, or a temporary folder otherwise, never in the checkout."

    /// The person's own temporary folder, with no slash at the end. From the
    /// system and not `$TMPDIR`, so the window, cortlandd and every pane agree.
    public static let temporaryFolder: String = {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard length > 1, length <= buffer.count else { return "/tmp" }
        let path = String(decoding: buffer.prefix(length - 1).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }()

    /// The folder's place under `temporaryFolder`. Nil unless `paneID` is a
    /// UUID, as every pane's is: a caller names its own pane, and `..` there
    /// mustn't lead elsewhere. Cut short so that a Unix socket's path fits.
    public static func relativePath(paneID: String) -> String? {
        guard let id = UUID(uuidString: paneID) else { return nil }
        return "cortland-proof/" + id.uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
    }

    public static func path(paneID: String) -> String? {
        relativePath(paneID: paneID).map { temporaryFolder + "/" + $0 }
    }

    /// What `cortland-ctl proof` adds when its JSON came from a file in a
    /// checkout (`proof < proof.json`), or nil.
    public static func leftoverNote(input: Int32) -> String? {
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(input, F_GETPATH, &buffer) == 0 else { return nil }
        let file = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        // A shell's here-document is a file that's already deleted.
        guard FileManager.default.fileExists(atPath: file), isInCheckout(file) else { return nil }
        return "Delete \(file): it's in the checkout. Next time pipe the JSON in, or put the file in $\(environmentKey)."
    }

    /// Whether a folder above `file` has a `.git`. The home folder and those
    /// above it don't count, as in ApprovalPolicy.projectRoot.
    static func isInCheckout(_ file: String, home: String = NSHomeDirectory()) -> Bool {
        let home = realpath(home, nil).map { resolved in
            defer { free(resolved) }
            return String(cString: resolved)
        } ?? home
        var folder = (file as NSString).deletingLastPathComponent
        while folder != "/", !folder.isEmpty, !(home + "/").hasPrefix(folder + "/") {
            if FileManager.default.fileExists(atPath: folder + "/.git") { return true }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return false
    }
}
