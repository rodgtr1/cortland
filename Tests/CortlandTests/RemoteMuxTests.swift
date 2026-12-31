import CortlandDaemonProtocol
import XCTest

/// The framing to a remote cortlandd, and its send queue (Linux
/// `remoteMuxFramingAndHostValidation` and the MuxSendQueue test beside it).
final class RemoteMuxTests: XCTestCase {
    func testTheBytesAreLinuxs() throws {
        XCTAssertEqual(try MuxFrame(.data, channel: 0x01020304, payload: Data("hi".utf8)).encoded(),
                       Data([0, 0, 0, 7, 1, 2, 3, 4, 3, 0x68, 0x69]))
        XCTAssertEqual(try MuxFrame(.open, channel: 7).encoded(), Data([0, 0, 0, 5, 0, 0, 0, 7, 1]))
        XCTAssertEqual(MuxOp.allCases.map(\.rawValue), [1, 2, 3, 4, 5, 6, 7])
        XCTAssertEqual(MuxFrame.openAck(channel: 1).payload, Data([1]))
        XCTAssertEqual(MuxFrame.openAck(channel: 1, error: "no").payload, Data([0, 0x6e, 0x6f]))
    }

    func testEveryOpBothWaysAndSplitAnywhere() throws {
        let frames = MuxOp.allCases.flatMap { op in
            [MuxFrame(op, channel: 7, payload: Data("hello\0world".utf8)), MuxFrame(op, channel: .max)]
        }
        let wire = try frames.reduce(Data()) { try $0 + $1.encoded() }

        var whole = MuxDecoder()
        whole.append(wire)
        XCTAssertEqual(try frames.map { _ in try whole.next() }, frames)
        XCTAssertNil(try whole.next())

        for size in [1, 5, 13] {
            var decoder = MuxDecoder(), decoded: [MuxFrame] = []
            for start in stride(from: 0, to: wire.count, by: size) {
                decoder.append(wire[start..<min(start + size, wire.count)])
                while let frame = try decoder.next() { decoded.append(frame) }
            }
            XCTAssertEqual(decoded, frames, "\(size) bytes at a time")
        }
    }

    func testAnOversizedOrMalformedFrameIsRefused() throws {
        let most = MuxFrame(.data, channel: 1, payload: Data(count: MuxFrame.maxPayload))
        var decoder = MuxDecoder()
        decoder.append(try most.encoded())
        XCTAssertEqual(try decoder.next(), most)
        XCTAssertThrowsError(try MuxFrame(.data, payload: Data(count: MuxFrame.maxPayload + 1)).encoded())

        // 16 MiB and one byte, refused before it arrives; and shorter than a header.
        for length: [UInt8] in [[1, 0, 0, 6], [0, 0, 0, 4], [0, 0, 0, 0], [255, 255, 255, 255]] {
            var decoder = MuxDecoder()
            decoder.append(Data(length))
            XCTAssertThrowsError(try decoder.next(), "\(length)")
        }
        // An op from a later version is skipped.
        var later = MuxDecoder()
        later.append(Data([0, 0, 0, 6, 0, 0, 0, 1, 99, 0]))
        later.append(try MuxFrame(.pong).encoded())
        XCTAssertEqual(try later.next(), MuxFrame(.pong))
    }

    func testOpenAckSaysWhyItDidnt() {
        XCTAssertNil(MuxFrame.openAck(channel: 8).openError)
        XCTAssertEqual(MuxFrame.openAck(channel: 8, error: "boom").openError, "boom")
        XCTAssertEqual(MuxFrame.openAck(channel: 8, error: "").openError, "failed to open remote channel")
        XCTAssertEqual(MuxFrame(.openAck, channel: 8).openError, "malformed OpenAck")
    }

    func testASmallFramePassesBulkOnAnotherChannelButNeverItsOwn() throws {
        let files: UInt32 = 1, terminal: UInt32 = 2
        var queue = MuxSendQueue(), wire = Data(), budget = 1000
        func write(_ bytes: UnsafeRawBufferPointer) -> Int {
            guard budget > 0 else {
                errno = EAGAIN
                return -1
            }
            let n = min(bytes.count, budget)
            wire.append(contentsOf: bytes[..<n])
            budget -= n
            return n
        }
        let bulk = (0..<40).map { MuxFrame(.data, channel: files, payload: Data([UInt8($0)]) + Data(count: 32 * 1024)) }
        for frame in bulk { try queue.push(frame) }
        // The link takes 1000 bytes: the first bulk frame is part written.
        XCTAssertTrue(queue.drain(write))
        XCTAssertEqual(wire.count, 1000)

        let key = MuxFrame(.data, channel: terminal, payload: Data("k".utf8))
        let ping = MuxFrame(.ping, payload: Data(count: 8))
        let tail = MuxFrame(.data, channel: files, payload: Data("tail".utf8))
        let mostSmall = MuxFrame(.data, channel: terminal, payload: Data(count: 4096))
        let notSmall = MuxFrame(.data, channel: terminal, payload: Data(count: 4097))
        let afterIt = MuxFrame(.data, channel: terminal, payload: Data("after".utf8))
        for frame in [key, ping, tail, mostSmall, notSmall, afterIt] { try queue.push(frame) }
        budget = .max
        XCTAssertTrue(queue.drain(write))
        XCTAssertEqual(queue.pending, 0)

        var decoder = MuxDecoder(), sent: [MuxFrame] = []
        decoder.append(wire)
        while let frame = try decoder.next() { sent.append(frame) }
        XCTAssertEqual(sent, [bulk[0], key, ping, mostSmall] + bulk[1...] + [tail, notSmall, afterIt])

        // Any other error is one.
        try queue.push(key)
        XCTAssertFalse(queue.drain { _ in
            errno = EPIPE
            return -1
        })
    }
}
