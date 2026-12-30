import Darwin
import Foundation

enum TailscaleFailure: Error, Equatable {
    case notInstalled, timedOut, failed

    var text: String {
        switch self {
        case .notInstalled: "Tailscale isn't installed"
        case .timedOut: "Tailscale didn't answer"
        case .failed: "Tailscale isn't running"
        }
    }
}

/// Runs the `tailscale` command.
struct TailscaleCLI: Sendable {
    /// launchd's PATH has none of these. The last is the app itself, which is
    /// the command too.
    static let places = [
        "/usr/local/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]
    private static let maxOutput = 64 * 1024 * 1024

    var places = Self.places
    var timeout: TimeInterval = 5

    /// What `tailscale <arguments>` prints. Blocks for up to `timeout`.
    func run(_ arguments: [String]) -> Result<Data, TailscaleFailure> {
        guard let program = places.first(where: FileManager.default.isExecutableFile) else { return .failure(.notInstalled) }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1e9)
        func remaining() -> Int32 {
            let now = DispatchTime.now().uptimeNanoseconds
            return now >= deadline ? 0 : Int32((deadline - now) / 1_000_000) + 1
        }

        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return .failure(.failed) }
        defer { close(ends[0]) }
        _ = fcntl(ends[0], F_SETFD, FD_CLOEXEC)

        var files: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&files)
        defer { posix_spawn_file_actions_destroy(&files) }
        posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&files, ends[1], 1)
        posix_spawn_file_actions_addopen(&files, 2, "/dev/null", O_WRONLY, 0)
        // A group of its own: /usr/local/bin/tailscale is a script that starts
        // the app's command, and both have to go when the time is up.
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)

        // Only these variables: some others change which Tailscale it asks.
        let environment = ["HOME=\(NSHomeDirectory())", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "TAILSCALE_BE_CLI=1"]
        var argv = ([program] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let started = posix_spawn(&pid, program, &files, &attributes, &argv, &envp) == 0
        close(ends[1])
        guard started else { return .failure(.failed) }

        var output = Data()
        var ended = false
        var buffer = [UInt8](repeating: 0, count: 65536)
        while !ended {
            var wait = pollfd(fd: ends[0], events: Int16(POLLIN), revents: 0)
            let ready = poll(&wait, 1, remaining())
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { break }
            let n = read(ends[0], &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            if n > 0 { output.append(contentsOf: buffer[..<n]) }
            if n <= 0 { ended = true }
            if output.count > Self.maxOutput { break }
        }
        var status: Int32 = 0
        // Its output has ended, so it's about to.
        while ended {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { return status == 0 ? .success(output) : .failure(.failed) }
            if result < 0, errno != EINTR { return .failure(.failed) }
            if remaining() == 0 { break }
            usleep(2000)
        }
        kill(-pid, SIGKILL)
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        return .failure(output.count > Self.maxOutput ? .failed : .timedOut)
    }
}

private func object(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

/// A login as it's compared: trimmed and lowercased.
func normalizedLogin(_ login: String?) -> String? {
    let login = (login ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return login.isEmpty ? nil : login
}

/// What `tailscale status --json` says about this Mac.
struct TailscaleStatus: Equatable {
    /// Its Tailscale IPv4 address, while Tailscale is connected.
    var address: String?
    /// Its full Tailscale name, `mac.tailnet.ts.net`, if it has one.
    var name: String?
    /// Who it's signed in as.
    var owner: String?

    init(address: String? = nil, name: String? = nil, owner: String? = nil) {
        self.address = address
        self.name = name
        self.owner = owner
    }

    init(json: Data) {
        guard let root = object(json), let me = root["Self"] as? [String: Any] else { return }
        if root["BackendState"] as? String == "Running" {
            address = (me["TailscaleIPs"] as? [Any])?.lazy.compactMap { $0 as? String }.first(where: Self.isTailscaleIPv4)
        }
        let dnsName = (me["DNSName"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        name = dnsName.isEmpty ? nil : dnsName
        let id = (me["UserID"] as? NSNumber)?.stringValue ?? me["UserID"] as? String ?? ""
        let user = (root["User"] as? [String: Any])?[id] as? [String: Any]
        owner = normalizedLogin(user?["LoginName"] as? String) ?? normalizedLogin(me["LoginName"] as? String)
    }

    /// In 100.64.0.0/10, where all of Tailscale's are: whatever the reply says,
    /// it's never loopback, the LAN's or 0.0.0.0.
    static func isTailscaleIPv4(_ text: String) -> Bool {
        var address = in_addr()
        guard inet_pton(AF_INET, text, &address) == 1 else { return false }
        return UInt32(bigEndian: address.s_addr) & 0xFFC0_0000 == 0x6440_0000
    }
}

/// Who `tailscale whois --json` says a caller is.
enum Caller: Equatable {
    case person(login: String)
    case tagged
    case unreadable

    init(json: Data) {
        guard let root = object(json), let node = root["Node"] as? [String: Any],
              let login = normalizedLogin((root["UserProfile"] as? [String: Any])?["LoginName"] as? String) else {
            self = .unreadable
            return
        }
        switch node["Tags"] {
        case nil, is NSNull: self = .person(login: login)
        case let tags as [Any]: self = tags.isEmpty ? .person(login: login) : .tagged
        default: self = .unreadable
        }
    }
}

struct Peer: Equatable, Sendable {
    var address: String
    var port: UInt16

    var isLoopback: Bool { address.hasPrefix("127.") }
}

/// The IPv4 addresses of this Mac's interfaces. Nil if they can't be read.
func interfaceAddresses() -> [String]? {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return nil }
    defer { freeifaddrs(first) }
    return sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap { entry in
        guard let address = entry?.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
        return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { dottedAddress($0.pointee.sin_addr) }
    }
}

func dottedAddress(_ address: in_addr) -> String {
    var address = address
    var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &address, &text, socklen_t(text.count))
    return String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}
