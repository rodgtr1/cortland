import Darwin
import Foundation

// The framing that carries many cortlandd connections over one byte stream
// (ssh's stdin and stdout) to `cortlandd --bridge` on a remote host,
// byte-for-byte compatible with cortland-linux/src/remotemux.h:
//
//   +-------------------+------------------+------------+----------------------+
//   | length (uint32 BE)| channel (uint32) | op (uint8) | payload (length - 5) |
//   +-------------------+------------------+------------+----------------------+
//
// Channel 0 is the link itself. `open` carries no path: the bridge only ever
// connects to its own cortlandd.sock.

public enum MuxOp: UInt8, Sendable, CaseIterable {
    /// Window to host: connect a channel to cortlandd (no payload).
    case open = 1
    /// Host to window: 1 or 0, then the error as UTF-8.
    case openAck = 2
    /// Both ways: the channel's bytes.
    case data = 3
    /// Both ways: the channel is closed.
    case close = 4
    /// Both ways, channel 0: 8 bytes, which the pong repeats.
    case ping = 5
    case pong = 6
    /// Host to window, channel 0: a warning for the person, as UTF-8.
    case notice = 7
}

public struct MuxError: Error, Equatable, CustomStringConvertible, Sendable {
    public let description: String
}

public struct MuxFrame: Equatable, Sendable {
    /// `kMaxMuxPayload`.
    public static let maxPayload = 16 * 1024 * 1024
    static let headerSize = 9

    public var channel: UInt32
    public var op: MuxOp
    public var payload: Data

    public init(_ op: MuxOp, channel: UInt32 = 0, payload: Data = Data()) {
        self.channel = channel
        self.op = op
        self.payload = payload
    }

    public static func openAck(channel: UInt32, error: String? = nil) -> MuxFrame {
        MuxFrame(.openAck, channel: channel, payload: Data([error == nil ? 1 : 0]) + Data((error ?? "").utf8))
    }

    /// What an `openAck` says: nil when the channel is open, else why it isn't.
    public var openError: String? {
        guard let ok = payload.first else { return "malformed OpenAck" }
        guard ok == 0 else { return nil }
        let text = String(decoding: payload.dropFirst(), as: UTF8.self)
        return text.isEmpty ? "failed to open remote channel" : text
    }

    public func encoded() throws -> Data {
        guard payload.count <= Self.maxPayload else { throw MuxError(description: "mux payload too large: \(payload.count)") }
        var out = Data(capacity: Self.headerSize + payload.count)
        appendUInt32BE(UInt32(5 + payload.count), to: &out)
        appendUInt32BE(channel, to: &out)
        out.append(op.rawValue)
        out.append(payload)
        return out
    }
}

/// Splits a byte stream into frames.
public struct MuxDecoder {
    private var buffer = Data()
    private var offset = 0

    public init() {}

    public mutating func append(_ bytes: UnsafeRawBufferPointer) {
        if offset > 0 {
            buffer = Data(buffer[(buffer.startIndex + offset)...])
            offset = 0
        }
        buffer.append(contentsOf: bytes)
    }

    public mutating func append(_ data: Data) {
        data.withUnsafeBytes { append($0) }
    }

    /// The next whole frame, or nil until more bytes arrive. An op this version
    /// doesn't know is skipped, as on Linux. Throws on a length no frame has;
    /// the stream can't be read past that.
    public mutating func next() throws -> MuxFrame? {
        while buffer.count - offset >= 4 {
            let base = buffer.startIndex + offset
            let length = Int(readUInt32BE(buffer, at: base))
            guard length >= 5, length <= MuxFrame.maxPayload + 5 else {
                throw MuxError(description: "bad mux frame length: \(length)")
            }
            guard buffer.count - offset >= 4 + length else { return nil }
            offset += 4 + length
            guard let op = MuxOp(rawValue: buffer[base + 8]) else { continue }
            return MuxFrame(op, channel: readUInt32BE(buffer, at: base + 4),
                            payload: Data(buffer[(base + 9)..<(base + 4 + length)]))
        }
        return nil
    }
}

/// What's waiting to go out on the link. Frames are written whole and in
/// order, except that a small one goes ahead of queued bulk frames at the next
/// frame boundary, so a keystroke never waits behind megabytes of output.
/// Small is channel 0, or at most `smallPayload` for a channel with no bulk
/// frame waiting: one channel's frames never pass each other.
public struct MuxSendQueue {
    /// `kMuxSmallPayload`.
    public static let smallPayload = 4 * 1024
    /// Small frames are written together up to about this much.
    private static let smallBatch = 64 * 1024

    private var small = FIFO<Data>()
    private var bulk = FIFO<(channel: UInt32, bytes: Data)>()
    private var bulkPerChannel: [UInt32: Int] = [:]
    /// Being written, from `offset`.
    private var current = Data()
    private var offset = 0
    /// The bytes not yet written.
    public private(set) var pending = 0

    public init() {}

    public mutating func push(_ frame: MuxFrame) throws {
        let bytes = try frame.encoded()
        pending += bytes.count
        if frame.channel == 0 || (frame.payload.count <= Self.smallPayload && bulkPerChannel[frame.channel] == nil) {
            small.push(bytes)
        } else {
            bulk.push((frame.channel, bytes))
            bulkPerChannel[frame.channel, default: 0] += 1
        }
    }

    /// Writes until `write` (as `write(2)`) would block or all is sent. False
    /// on any other error.
    public mutating func drain(_ write: (UnsafeRawBufferPointer) -> Int) -> Bool {
        while offset < current.count || takeNext() {
            let n = current.withUnsafeBytes { write(UnsafeRawBufferPointer(rebasing: $0[offset...])) }
            if n > 0 {
                offset += n
                pending -= n
            } else if n < 0, errno == EINTR {
                continue
            } else {
                return n < 0 && errno == EAGAIN
            }
        }
        return true
    }

    /// Every small frame waiting (up to a batch), else one bulk frame.
    private mutating func takeNext() -> Bool {
        current = Data()
        offset = 0
        while current.count < Self.smallBatch, let bytes = small.pop() { current.append(bytes) }
        if !current.isEmpty { return true }
        guard let next = bulk.pop() else { return false }
        let left = bulkPerChannel[next.channel, default: 1] - 1
        bulkPerChannel[next.channel] = left > 0 ? left : nil
        current = next.bytes
        return true
    }
}

/// An array whose front comes off without moving the rest each time.
private struct FIFO<Element> {
    private var items: [Element?] = []
    private var head = 0

    mutating func push(_ item: Element) { items.append(item) }

    mutating func pop() -> Element? {
        guard head < items.count else { return nil }
        let item = items[head]
        items[head] = nil
        head += 1
        if head == items.count {
            items.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 256, head * 2 >= items.count {
            items.removeFirst(head)
            head = 0
        }
        return item
    }
}
