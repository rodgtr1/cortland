import Foundation

// cortlandd wire framing, byte-for-byte compatible with
// cortland-linux/src/daemonprotocol.h (encodeFrame / decodeFrame):
//
//   +-------------------+---------------+----------------------+
//   | length (uint32 BE)| type (uint8)  | payload (length - 1) |
//   +-------------------+---------------+----------------------+
//
// `length` counts the type byte plus the payload and must lie in
// 1...kMaxFrameSize.

public enum DaemonProtocol {
    /// `kMinProtocolVersion` in daemonprotocol.h.
    public static let minProtocolVersion: UInt32 = 1
    /// `kProtocolVersion` in daemonprotocol.h.
    public static let protocolVersion: UInt32 = 2
    /// `kMaxFrameSize`: the largest allowed `length` field (type byte + payload).
    public static let maxFrameSize: UInt32 = 16 * 1024 * 1024
    /// `kReplayChunkSize`: the daemon streams replay as Output frames of at most this size.
    public static let replayChunkSize = 64 * 1024
}

/// The cortlandd frame types, with the codes from `enum class FrameType` in
/// daemonprotocol.h. Handoff (0x11...0x18) and Milestone 3+ frames are not
/// modelled; they decode as `DaemonMessage.unknown`.
public enum FrameType: UInt8, Sendable, CaseIterable {
    case hello = 0x01
    case helloAck = 0x02
    case spawn = 0x03
    case spawned = 0x04
    case attach = 0x05
    case attached = 0x06
    case input = 0x07
    case output = 0x08
    case resize = 0x09
    case kill = 0x0A
    case exited = 0x0B
    case replayDone = 0x0C
    case killAll = 0x0D
    case ack = 0x0E
    case list = 0x0F
    case sessionList = 0x10
    // Milestone 2 (Step 2a): window control channel (protocol v2 additive frames).
    case windowAttach = 0x20
    case windowAttachAck = 0x21
    case stateEvent = 0x22
    case windowUpdate = 0x23
    case forwardRequest = 0x24
    case forwardResponse = 0x25
    case error = 0x7F
}

/// One raw frame. `type` stays a raw byte so frames of types this module does
/// not know still decode (daemonprotocol.h's decodeFrame does not reject them).
public struct DaemonFrame: Equatable, Sendable {
    public var type: UInt8
    public var payload: Data

    public init(type: UInt8, payload: Data = Data()) {
        self.type = type
        self.payload = payload
    }

    public init(_ type: FrameType, payload: Data = Data()) {
        self.init(type: type.rawValue, payload: payload)
    }

    public var frameType: FrameType? { FrameType(rawValue: type) }

    /// The bytes on the wire: uint32 BE (1 + payload.count), the type byte, the payload.
    public func encoded() throws -> Data {
        guard payload.count <= Int(DaemonProtocol.maxFrameSize) - 1 else {
            throw DaemonProtocolError.payloadTooLarge(payload.count)
        }
        var out = Data(capacity: 5 + payload.count)
        appendUInt32BE(UInt32(1 + payload.count), to: &out)
        out.append(type)
        out.append(payload)
        return out
    }
}

public enum DaemonProtocolError: Error, Equatable, Sendable {
    /// A length prefix of 0 (no type byte). decodeFrame returns Invalid.
    case emptyFrame
    /// A length prefix above `maxFrameSize`. decodeFrame returns Invalid.
    case frameTooLarge(UInt32)
    /// An outgoing payload that would exceed `maxFrameSize`.
    case payloadTooLarge(Int)
    /// A known frame type whose payload does not parse.
    case malformedPayload(FrameType, String)
}

/// Incremental decoder for a byte stream of frames. Feed it whatever each read
/// returned (partial frames, several frames at once) and pull frames out with
/// `next()`.
///
/// After `next()` throws, the stream is out of sync and the connection should be
/// dropped; the decoder keeps throwing the same error.
public struct DaemonFrameDecoder: Sendable {
    private var buffer = Data()
    private var offset = 0
    private var failure: DaemonProtocolError?

    public init() {}

    /// Bytes received but not yet returned as a frame.
    public var bufferedByteCount: Int { buffer.count - offset }

    public mutating func append(_ bytes: Data) {
        buffer.append(bytes)
    }

    /// The next complete frame, or nil when more bytes are needed.
    public mutating func next() throws -> DaemonFrame? {
        if let failure { throw failure }
        guard buffer.count - offset >= 4 else { return nil }
        let base = buffer.startIndex + offset
        let bodyLen = readUInt32BE(buffer, at: base)
        if bodyLen < 1 {
            failure = .emptyFrame
            throw DaemonProtocolError.emptyFrame
        }
        if bodyLen > DaemonProtocol.maxFrameSize {
            failure = .frameTooLarge(bodyLen)
            throw DaemonProtocolError.frameTooLarge(bodyLen)
        }
        let total = 4 + Int(bodyLen)
        guard buffer.count - offset >= total else { return nil }
        let type = buffer[base + 4]
        let payload = Data(buffer[(base + 5)..<(base + total)])
        offset += total
        compact()
        return DaemonFrame(type: type, payload: payload)
    }

    /// Every complete frame currently buffered.
    public mutating func drain() throws -> [DaemonFrame] {
        var frames: [DaemonFrame] = []
        while let frame = try next() { frames.append(frame) }
        return frames
    }

    private mutating func compact() {
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        } else if offset >= 64 * 1024 && offset * 2 >= buffer.count {
            buffer = Data(buffer[(buffer.startIndex + offset)...])
            offset = 0
        }
    }
}

// MARK: - Big-endian helpers

func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    data.append(UInt8(truncatingIfNeeded: value >> 24))
    data.append(UInt8(truncatingIfNeeded: value >> 16))
    data.append(UInt8(truncatingIfNeeded: value >> 8))
    data.append(UInt8(truncatingIfNeeded: value))
}

func appendUInt16BE(_ value: UInt16, to data: inout Data) {
    data.append(UInt8(truncatingIfNeeded: value >> 8))
    data.append(UInt8(truncatingIfNeeded: value))
}

/// `index` is an absolute index into `data` (slices keep their parent's indices).
func readUInt32BE(_ data: Data, at index: Data.Index) -> UInt32 {
    UInt32(data[index]) << 24 | UInt32(data[index + 1]) << 16 | UInt32(data[index + 2]) << 8 | UInt32(data[index + 3])
}

func readUInt16BE(_ data: Data, at index: Data.Index) -> UInt16 {
    UInt16(data[index]) << 8 | UInt16(data[index + 1])
}
