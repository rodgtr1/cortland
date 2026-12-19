import Foundation

/// Bounded FIFO of a session's most recent PTY output.
struct ReplayRing {
    let capacity: Int
    private var bytes: [UInt8] = []
    /// Index of the oldest byte; also where the next byte goes once the ring is full.
    private var head = 0
    private var dropped = false

    init(capacity: Int) {
        self.capacity = max(0, capacity)
    }

    /// A ring another cortlandd handed over (`--takeover`), as `contents()` and
    /// `hasDropped` gave it.
    init(capacity: Int, restoring contents: Data, dropped: Bool) {
        self.init(capacity: capacity)
        append(contents)
        self.dropped = self.dropped || dropped
    }

    var count: Int { bytes.count }
    /// Older output has been dropped, so a replay starts mid-stream.
    var hasDropped: Bool { dropped }

    mutating func append(_ data: Data) {
        guard capacity > 0, !data.isEmpty else { return }
        if data.count >= capacity {
            dropped = dropped || !bytes.isEmpty || data.count > capacity
            bytes = Array(data.suffix(capacity))
            head = 0
            return
        }
        let room = min(capacity - bytes.count, data.count)
        bytes.append(contentsOf: data.prefix(room))
        var rest = data.dropFirst(room)
        if !rest.isEmpty { dropped = true }
        while !rest.isEmpty {
            let n = min(rest.count, capacity - head)
            bytes.replaceSubrange(head..<(head + n), with: rest.prefix(n))
            head = (head + n) % capacity
            rest = rest.dropFirst(n)
        }
    }

    /// The bytes to send on attach. Once output has been dropped, the oldest byte
    /// can fall inside an escape sequence or a UTF-8 character, so the replay
    /// starts with CAN (0x18, which returns a VT parser to ground) and skips
    /// leading continuation bytes (cleanReplayStart in daemonprotocol.h).
    func replay() -> Data {
        let out = contents()
        guard dropped, !out.isEmpty else { return out }
        return Data([0x18]) + out.drop(while: { $0 & 0xC0 == 0x80 })
    }

    /// Keeps only the newest `limit` bytes and frees the rest, for a session
    /// that has exited and will take no more output.
    mutating func keepLast(_ limit: Int) {
        guard bytes.count > max(0, limit) else { return }
        bytes = Array(contents().suffix(max(0, limit)))
        head = 0
        dropped = true
    }

    /// The bytes held, oldest first, as the program wrote them.
    func contents() -> Data {
        var out = Data(bytes[head...])
        out.append(contentsOf: bytes[..<head])
        return out
    }
}
