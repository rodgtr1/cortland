import Darwin
import dnssd

/// An IPv4 or IPv6 address.
struct EgressAddress: Hashable, CustomStringConvertible {
    /// 4 or 16 of them.
    let bytes: [UInt8]

    init?(_ text: String) {
        var bytes = [UInt8](repeating: 0, count: 16)
        if inet_pton(AF_INET, text, &bytes) == 1 {
            self.bytes = Array(bytes.prefix(4))
        } else if inet_pton(AF_INET6, text, &bytes) == 1 {
            self.bytes = bytes
        } else {
            return nil
        }
    }

    init?(_ address: UnsafePointer<sockaddr>) {
        let raw = UnsafeRawPointer(address)
        switch Int32(address.pointee.sa_family) {
        case AF_INET: bytes = withUnsafeBytes(of: raw.loadUnaligned(as: sockaddr_in.self).sin_addr) { Array($0) }
        case AF_INET6: bytes = withUnsafeBytes(of: raw.loadUnaligned(as: sockaddr_in6.self).sin6_addr) { Array($0) }
        default: return nil
        }
    }

    var isIPv4: Bool { bytes.count == 4 }

    var description: String {
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(isIPv4 ? AF_INET : AF_INET6, bytes, &text, socklen_t(text.count))
        return text.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    /// Whether it's on the public internet. Everything else is refused: loopback,
    /// private, shared (100.64.0.0/10), link-local, multicast, unspecified,
    /// reserved and documentation ranges, and any IPv6 form that carries an IPv4
    /// address (mapped, NAT64, 6to4, Teredo), even a public one.
    var isPublic: Bool {
        if isIPv4 { return !Self.notPublicIPv4.contains(where: isWithin) }
        // Only 2000::/3 is given out for public use: that leaves out loopback,
        // fc00::/7, fe80::/10, multicast, ::ffff:0:0/96 and 64:ff9b::/96.
        return isWithin(Self.publicIPv6) && !Self.notPublicIPv6.contains(where: isWithin)
    }

    private typealias Range = (start: EgressAddress, bits: Int)

    private static let notPublicIPv4 = [
        "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
        "192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24", "192.168.0.0/16", "198.18.0.0/15",
        "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
    ].map(range)
    private static let publicIPv6 = range("2000::/3")
    /// Teredo (in 2001::/23), documentation and 6to4.
    private static let notPublicIPv6 = ["2001::/23", "2001:db8::/32", "2002::/16", "3fff::/20"].map(range)

    private static func range(_ text: String) -> Range {
        let parts = text.split(separator: "/")
        return (EgressAddress(String(parts[0]))!, Int(parts[1])!)
    }

    private func isWithin(_ range: Range) -> Bool {
        guard bytes.count == range.start.bytes.count else { return false }
        return zip(bytes, range.start.bytes).enumerated().allSatisfy { index, pair in
            let bits = min(max(range.bits - index * 8, 0), 8)
            return (pair.0 ^ pair.1) >> (8 - bits) == 0 || bits == 0
        }
    }

    /// A non-blocking socket, connected to it or connecting; the error otherwise.
    func connect(port: UInt16) -> Result<Int32, EgressError> {
        let fd = socket(isIPv4 ? AF_INET : AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(EgressError(code: errno)) }
        prepareEgressSocket(fd)
        let result: Int32
        if isIPv4 {
            var to = sockaddr_in()
            to.sin_len = UInt8(MemoryLayout.size(ofValue: to))
            to.sin_family = sa_family_t(AF_INET)
            to.sin_port = port.bigEndian
            withUnsafeMutableBytes(of: &to.sin_addr) { $0.copyBytes(from: bytes) }
            result = Self.connect(fd, &to)
        } else {
            var to = sockaddr_in6()
            to.sin6_len = UInt8(MemoryLayout.size(ofValue: to))
            to.sin6_family = sa_family_t(AF_INET6)
            to.sin6_port = port.bigEndian
            withUnsafeMutableBytes(of: &to.sin6_addr) { $0.copyBytes(from: bytes) }
            result = Self.connect(fd, &to)
        }
        guard result != 0, errno != EINPROGRESS else { return .success(fd) }
        let error = EgressError(code: errno)
        close(fd)
        return .failure(error)
    }

    private static func connect<Address>(_ fd: Int32, _ address: inout Address) -> Int32 {
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<Address>.size))
            }
        }
    }
}

struct EgressError: Error { let code: Int32 }

/// As every socket here is: not blocking, not inherited, and no SIGPIPE.
func prepareEgressSocket(_ fd: Int32) {
    var on: Int32 = 1
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
}

/// A name's addresses, asked of macOS (mDNSResponder) with no thread, which
/// getaddrinfo would need. Releasing it gives up.
final class EgressLookup {
    private let loop: EgressLoop
    private var service: DNSServiceRef?
    private var done: (([EgressAddress]) -> Void)?
    private var found: [EgressAddress] = []
    /// The families answered for, with addresses or none.
    private var answered: Set<Int32> = []
    private var moreComing = false
    private var timer: UInt?

    /// `done` isn't called before this returns, nor once it's released.
    init(_ host: String, on loop: EgressLoop, done: @escaping ([EgressAddress]) -> Void) {
        self.loop = loop
        self.done = done
        // Also when a name has no address in one family, which it doesn't say otherwise.
        let flags = DNSServiceFlags(kDNSServiceFlagsReturnIntermediates)
        let families = DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6)
        // The final dot keeps this machine's search domains from being added to
        // the name, which would make it another than the one listed.
        let error = DNSServiceGetAddrInfo(&service, flags, 0, families, host + ".", { _, flags, _, error, _, address, _, context in
            Unmanaged<EgressLookup>.fromOpaque(context!).takeUnretainedValue()
                .answer(address, error: error, moreComing: flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) != 0)
        }, Unmanaged.passUnretained(self).toOpaque())
        guard error == kDNSServiceErr_NoError, let service else {
            self.service = nil
            timer = loop.after(0) { [weak self] in self?.finish() }
            return
        }
        loop.onReadable(DNSServiceRefSockFD(service)) { [weak self] in self?.read() }
    }

    deinit { stop() }

    private func answer(_ address: UnsafePointer<sockaddr>?, error: DNSServiceErrorType, moreComing: Bool) {
        self.moreComing = moreComing
        guard let address else { return }
        answered.insert(Int32(address.pointee.sa_family))
        if error == kDNSServiceErr_NoError, let found = EgressAddress(address), !self.found.contains(found) {
            self.found.append(found)
        }
    }

    private func read() {
        guard let service else { return }
        guard DNSServiceProcessResult(service) == kDNSServiceErr_NoError else { return finish() }
        if moreComing { return }
        if answered.count == 2 { return finish() }
        // Some DNS servers never answer for IPv6.
        if !found.isEmpty, timer == nil { timer = loop.after(1000) { [weak self] in self?.finish() } }
    }

    private func finish() {
        stop()
        // IPv4 first: without a route for one, connecting fails at once, while
        // IPv6 that's set up but goes nowhere takes until the time limit.
        let addresses = found.filter(\.isIPv4) + found.filter { !$0.isIPv4 }
        let done = done
        self.done = nil
        done?(addresses)
    }

    private func stop() {
        loop.cancel(timer)
        if let service {
            loop.onReadable(DNSServiceRefSockFD(service), nil)
            DNSServiceRefDeallocate(service)
        }
        service = nil
    }
}
