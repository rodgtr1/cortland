import CortlandCore
import CortlandTelemetryCore
import Foundation

/// The log of one conversation, found by its id ("claude:<id>") and held open:
/// what's read is the file that was checked, whatever becomes of its path.
///
/// The id may come from a queue file, which can come with a repository. So no
/// path is ever taken from it, and no link is followed out of the agents' own
/// folders.
public final class ConversationLog {
    public let agent: SessionAgent
    private let path: String
    private let fd: Int32

    private init(agent: SessionAgent, path: String, fd: Int32) {
        self.agent = agent
        self.path = path
        self.fd = fd
    }

    deinit { close(fd) }

    /// - Parameter home: the person's home folder, with the agents' folders.
    public static func find(_ conversation: String, home: String) -> ConversationLog? {
        guard conversation.range(of: #"^(claude|codex|agy):[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z"#, options: .regularExpression) != nil,
              let colon = conversation.firstIndex(of: ":"),
              let agent = SessionAgent(rawValue: String(conversation[..<colon])) else { return nil }
        let id = conversation[conversation.index(after: colon)...]
        // A folder that is itself a link (dotfiles) is fine: its real place.
        func root(_ inHome: String) -> URL { URL(fileURLWithPath: Sandbox.realPath(home + "/" + inHome)) }
        let claude = root(".claude/projects"), codex = root(".codex/sessions"), agy = root(".gemini/antigravity-cli")
        let sandboxes = agent == .agy ? SandboxAgy.folders(home: home).map { URL(fileURLWithPath: Sandbox.realPath($0)) } : []
        let under = switch agent {
        case .claude: [claude]
        case .codex: [codex]
        default: [agy] + sandboxes
        }
        for log in SessionLogScanner.discoverLogs(claudeProjectsRoot: claude, codexSessionsRoot: codex,
                                                  agyRoot: agent == .agy ? agy : nil, agySandboxes: sandboxes)
        where log.agent == agent {
            let named = switch agent {
            case .claude: log.url.lastPathComponent == id + ".jsonl"
            case .codex: log.url.lastPathComponent.hasSuffix("-" + id + ".jsonl")
            default: log.url.pathComponents.suffix(4).first.map { $0 == id } ?? false
            }
            guard named else { continue }
            let fd = open(log.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { continue }
            let held = ConversationLog(agent: agent, path: log.url.path, fd: fd)
            // Where what was opened really is: a link on the way leads elsewhere.
            var real = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            var info = stat()
            guard fcntl(fd, F_GETPATH, &real) == 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            let at = shortened(log.url.path)
            if shortened(String(decoding: real.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)) == at, under.contains(where: { at.hasPrefix(shortened($0.path) + "/") }) { return held }
        }
        return nil
    }

    /// Foundation leaves /private out of some paths and not of others.
    private static func shortened(_ path: String) -> String {
        ["/private/var/", "/private/tmp/", "/private/etc/"].contains { path.hasPrefix($0) } ? String(path.dropFirst(8)) : path
    }

    /// The file, from its start.
    private var held: URL {
        lseek(fd, 0, SEEK_SET)
        return URL(fileURLWithPath: "/dev/fd/\(fd)")
    }

    /// What was said in it, as a new lead reads it.
    public var text: String { SessionTranscript.discussionText(SessionTranscript.discussion(at: held), agent: agent) }

    /// The folder it was held in, or nil when nothing says.
    public var folder: String? {
        if agent == .agy { return SandboxAgy.workspace(of: path).flatMap { $0.isEmpty ? nil : $0 } }
        var folder: String?
        var lines = 0
        TranscriptLineReader.forEachLine(inFileAt: held.path, maxLineBytes: 4 << 20) { line, _, _ in
            let record = SessionLogScanner.jsonObject(from: line)
            folder = record?["cwd"] as? String ?? (record?["payload"] as? [String: Any])?["cwd"] as? String
            lines += 1
            return (folder ?? "").isEmpty && lines < 2000
        }
        return folder.flatMap { $0.isEmpty ? nil : $0 }
    }
}
