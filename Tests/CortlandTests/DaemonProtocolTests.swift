import XCTest
import CortlandDaemonProtocol

/// Wire compatibility with cortlandd, pinned to cortland-linux's
/// src/daemonprotocol.h and docs/cortlandd.md ("Wire Protocol", "Protocol
/// Version Handshake", "Session & I/O Frames").
///
/// Every golden below is written out byte by byte from the header:
///   - frame header: encodeFrame (daemonprotocol.h:126-134), uint32 BE
///     `1 + len`, then the type byte, then the payload;
///   - type codes: `enum class FrameType` (daemonprotocol.h:74-113);
///   - binary payloads: encodeHello (156-160), encodeHelloAck (168-177),
///     encodeResize (351-359), encodeExited (371-375);
///   - JSON payloads: encodeJsonFrame (140-142), QJsonDocument::Compact of a
///     QJsonObject, which has no whitespace and keys in sorted order.
final class DaemonProtocolGoldenTests: XCTestCase {

    private func bytes(_ hex: String) -> Data {
        let digits = hex.filter { !$0.isWhitespace }
        var out = Data()
        var i = digits.startIndex
        while i < digits.endIndex {
            let j = digits.index(i, offsetBy: 2)
            out.append(UInt8(digits[i..<j], radix: 16)!)
            i = j
        }
        return out
    }

    /// The 5-byte frame header followed by a UTF-8 body.
    private func frame(_ header: String, _ body: String) -> Data {
        bytes(header) + Data(body.utf8)
    }

    /// Encoding `message` gives `golden` exactly, and decoding `golden` gives `message` back.
    private func assertGolden(_ message: DaemonMessage, _ golden: Data, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try message.encoded(), golden, file: file, line: line)
        var decoder = DaemonFrameDecoder()
        decoder.append(golden)
        let frame = try XCTUnwrap(try decoder.next(), file: file, line: line)
        XCTAssertEqual(try DaemonMessage(frame: frame), message, file: file, line: line)
        XCTAssertNil(try decoder.next(), file: file, line: line)
        XCTAssertEqual(decoder.bufferedByteCount, 0, file: file, line: line)
    }

    func testConstantsMatchHeader() {
        // daemonprotocol.h:25-27, 32
        XCTAssertEqual(DaemonProtocol.minProtocolVersion, 1)
        XCTAssertEqual(DaemonProtocol.protocolVersion, 2)
        XCTAssertEqual(DaemonProtocol.maxFrameSize, 16_777_216)
        XCTAssertEqual(DaemonProtocol.replayChunkSize, 65_536)
    }

    func testFrameTypeCodesMatchHeader() {
        // daemonprotocol.h:75-90, 112
        let expected: [FrameType: UInt8] = [
            .hello: 0x01, .helloAck: 0x02, .spawn: 0x03, .spawned: 0x04, .attach: 0x05, .attached: 0x06,
            .input: 0x07, .output: 0x08, .resize: 0x09, .kill: 0x0A, .exited: 0x0B, .replayDone: 0x0C,
            .killAll: 0x0D, .ack: 0x0E, .list: 0x0F, .sessionList: 0x10,
            .windowAttach: 0x20, .windowAttachAck: 0x21, .stateEvent: 0x22,
            .windowUpdate: 0x23, .forwardRequest: 0x24, .forwardResponse: 0x25,
            .error: 0x7F,
        ]
        XCTAssertEqual(expected.count, FrameType.allCases.count)
        for type in FrameType.allCases {
            XCTAssertEqual(type.rawValue, expected[type], "\(type)")
        }
    }

    func testHello() throws {
        // encodeHello(kProtocolVersion): payload uint32 BE 2; length 5.
        try assertGolden(.hello(version: 2), bytes("00000005 01 00000002"))
        try assertGolden(.hello(version: 1), bytes("00000005 01 00000001"))
    }

    func testHelloAckOk() throws {
        // encodeHelloAck(2, true, {}, "0.1.0-dev"): version, ok=1, buildId; length 1+5+9.
        let golden = frame("0000000F 02 00000002 01", "0.1.0-dev")
        let ack = HelloAck(serverVersion: 2, ok: true, text: "0.1.0-dev")
        try assertGolden(.helloAck(ack), golden)
        XCTAssertEqual(ack.buildId, "0.1.0-dev")
        XCTAssertNil(ack.error)
    }

    func testHelloAckRejected() throws {
        // encodeHelloAck(2, false, "unsupported"): ok=0, error text; length 1+5+11.
        let ack = HelloAck(serverVersion: 2, ok: false, text: "unsupported")
        try assertGolden(.helloAck(ack), frame("00000011 02 00000002 00", "unsupported"))
        XCTAssertEqual(ack.error, "unsupported")
        XCTAssertNil(ack.buildId)
    }

    func testHelloAckWithEmptyTail() throws {
        // A v1 daemon or an empty buildId: just version + ok, length 6.
        try assertGolden(.helloAck(HelloAck(serverVersion: 1, ok: true)), bytes("00000006 02 00000001 01"))
    }

    func testHelloAckAnyNonZeroOkByteIsTrue() throws {
        // decodeHelloAck: ok = payload[4] != 0.
        let frame = DaemonFrame(type: 0x02, payload: bytes("00000002 07"))
        XCTAssertEqual(try DaemonMessage(frame: frame), .helloAck(HelloAck(serverVersion: 2, ok: true)))
    }

    func testSpawn() throws {
        let spawn = SpawnRequest(
            program: "/bin/zsh", args: ["-l"], cwd: "/Users/me/src",
            env: ["TERM=xterm-256color", "LANG=en_US.UTF-8"], replaceEnv: true,
            cols: 80, rows: 24, pixelWidth: 640, pixelHeight: 384, scopedToSelf: false,
            meta: ["paneId": .string("p1"), "sandbox": .bool(false)]
        )
        let json = #"{"args":["-l"],"cols":80,"cwd":"/Users/me/src","env":["TERM=xterm-256color","LANG=en_US.UTF-8"],"meta":{"paneId":"p1","sandbox":false},"pixelHeight":384,"pixelWidth":640,"program":"/bin/zsh","replaceEnv":true,"rows":24,"scopedToSelf":false}"#
        try assertGolden(.spawn(spawn), frame("000000F1 03", json))
    }

    func testSpawnWithArgv0() throws {
        let spawn = SpawnRequest(program: "/bin/zsh", cwd: "/", cols: 80, rows: 24, argv0: "-zsh")
        let json = #"{"args":[],"argv0":"-zsh","cols":80,"cwd":"/","env":[],"pixelHeight":0,"pixelWidth":0,"program":"/bin/zsh","rows":24,"scopedToSelf":false}"#
        XCTAssertEqual(try DaemonMessage.spawn(spawn).frame.payload, Data(json.utf8))
        XCTAssertEqual(try DaemonMessage(frame: DaemonFrame(.spawn, payload: Data(json.utf8))), .spawn(spawn))
    }

    func testSpawnWithSessionIdAndReplayCapacity() throws {
        let spawn = SpawnRequest(
            sessionId: "s-1", program: "/bin/sh", args: [], cwd: "/tmp", env: [],
            cols: 100, rows: 30, scopedToSelf: true, replayCapacity: 1_048_576
        )
        let json = #"{"args":[],"cols":100,"cwd":"/tmp","env":[],"pixelHeight":0,"pixelWidth":0,"program":"/bin/sh","replayCapacity":1048576,"rows":30,"scopedToSelf":true,"sessionId":"s-1"}"#
        try assertGolden(.spawn(spawn), frame("000000A9 03", json))
    }

    func testSpawned() throws {
        try assertGolden(.spawned(SpawnedReply(ok: true, sessionId: "abc123", pid: 4242)),
                         frame("0000002C 04", #"{"ok":true,"pid":4242,"sessionId":"abc123"}"#))
        try assertGolden(.spawned(SpawnedReply(ok: false, error: "failed to start PTY")),
                         frame("0000002B 04", #"{"error":"failed to start PTY","ok":false}"#))
    }

    func testAttach() throws {
        let attach = AttachRequest(sessionId: "abc123", cols: 120, rows: 40, pixelWidth: 960, pixelHeight: 800, replay: false)
        try assertGolden(.attach(attach),
                         frame("0000005E 05", #"{"cols":120,"pixelHeight":800,"pixelWidth":960,"replay":false,"rows":40,"sessionId":"abc123"}"#))
    }

    func testAttached() throws {
        let reply = AttachedReply(ok: true, sessionId: "abc123", pid: 4242, exited: false, exitCode: 0, replayBytes: 1024)
        try assertGolden(.attached(reply),
                         frame("0000005B 06", #"{"exitCode":0,"exited":false,"ok":true,"pid":4242,"replayBytes":1024,"sessionId":"abc123"}"#))
        try assertGolden(.attached(AttachedReply(ok: true, sessionId: "s", cols: 100, rows: 30)),
                         frame("00000031 06", #"{"cols":100,"ok":true,"rows":30,"sessionId":"s"}"#))
        try assertGolden(.attached(AttachedReply(ok: false, error: "session not found")),
                         frame("00000029 06", #"{"error":"session not found","ok":false}"#))
    }

    func testInputAndOutputAreRawBytes() throws {
        try assertGolden(.input(Data("ls\r".utf8)), bytes("00000004 07 6C730D"))
        // Arbitrary binary (ESC, NUL, 0xFF, a lone continuation byte) passes through untouched.
        try assertGolden(.output(bytes("1B 00 FF 80 41")), bytes("00000006 08 1B00FF8041"))
        try assertGolden(.output(Data()), bytes("00000001 08"))
    }

    func testResize() throws {
        // encodeResize(120, 40, 960, 800): 4 x uint16 BE; length 9.
        try assertGolden(.resize(TerminalSize(cols: 120, rows: 40, pixelWidth: 960, pixelHeight: 800)),
                         bytes("00000009 09 0078 0028 03C0 0320"))
    }

    func testResizeClampsLikeEncodeResize() throws {
        // std::clamp(v, 0, 65535) on each field.
        let encoded = try DaemonMessage.resize(TerminalSize(cols: -5, rows: 70_000, pixelWidth: 65_535, pixelHeight: 0)).encoded()
        XCTAssertEqual(encoded, bytes("00000009 09 0000 FFFF FFFF 0000"))
    }

    func testKill() throws {
        // Empty payload = the session attached on this connection.
        try assertGolden(.kill(sessionId: nil), bytes("00000001 0A"))
        try assertGolden(.kill(sessionId: "abc"), bytes("00000004 0A 616263"))
    }

    func testExited() throws {
        // encodeExited: int32 BE.
        try assertGolden(.exited(code: 0), bytes("00000005 0B 00000000"))
        try assertGolden(.exited(code: 1), bytes("00000005 0B 00000001"))
        // Adopted children after a handoff report -1.
        try assertGolden(.exited(code: -1), bytes("00000005 0B FFFFFFFF"))
    }

    func testEmptyFrames() throws {
        try assertGolden(.replayDone, bytes("00000001 0C"))
        try assertGolden(.killAll, bytes("00000001 0D"))
        try assertGolden(.list, bytes("00000001 0F"))
    }

    func testAck() throws {
        try assertGolden(.ack(AckReply(ok: true, killed: 3)), frame("00000017 0E", #"{"killed":3,"ok":true}"#))
    }

    func testSessionList() throws {
        let info = SessionInfo(sessionId: "abc123", pid: 4242, attached: false, exited: true, exitCode: 1,
                               replayBytes: 77, busy: false, cwd: "/Users/me", meta: ["paneId": .string("p1")])
        let json = #"{"sessions":[{"attached":false,"busy":false,"cwd":"/Users/me","exitCode":1,"exited":true,"meta":{"paneId":"p1"},"pid":4242,"replayBytes":77,"sessionId":"abc123"}]}"#
        try assertGolden(.sessionList(SessionList(sessions: [info])), frame("000000A4 10", json))
    }

    func testError() throws {
        // daemonserver sends this for a frame type it does not handle.
        try assertGolden(.error("unknown frame type"), frame("00000013 7F", "unknown frame type"))
    }
}

final class DaemonProtocolDecodingTests: XCTestCase {

    private func encode(_ messages: [DaemonMessage]) throws -> Data {
        try messages.reduce(into: Data()) { $0.append(try $1.encoded()) }
    }

    private func decodeAll(_ decoder: inout DaemonFrameDecoder) throws -> [DaemonMessage] {
        try decoder.drain().map { try DaemonMessage(frame: $0) }
    }

    private let sample: [DaemonMessage] = [
        .hello(version: 2),
        .helloAck(HelloAck(serverVersion: 2, ok: true, text: "build-é")),
        .spawn(SpawnRequest(program: "/bin/zsh", args: ["-c", "echo ☃"], cwd: "/tmp", env: ["A=1"],
                            cols: 80, rows: 24, meta: ["n": .number(3), "f": .number(1.5), "x": .null,
                                                       "l": .array([.bool(true), .string("s")]),
                                                       "o": .object(["k": .string("v")])])),
        .spawned(SpawnedReply(ok: true, sessionId: "s", pid: 1)),
        .attach(AttachRequest(sessionId: "s", cols: 80, rows: 24, keepHeadless: true)),
        .attached(AttachedReply(ok: true, sessionId: "s", pid: 1, exited: false, exitCode: 0, replayBytes: 5)),
        .output(Data([0x18, 0x41, 0x42, 0x43, 0x44])),
        .replayDone,
        .input(Data([0x03])),
        .resize(TerminalSize(cols: 1, rows: 2, pixelWidth: 3, pixelHeight: 4)),
        .kill(sessionId: "s"),
        .kill(sessionId: nil),
        .exited(code: -9),
        .killAll,
        .ack(AckReply(ok: false, error: "nope")),
        .list,
        .sessionList(SessionList(sessions: [])),
        .error("bad"),
        .unknown(type: 0x34, payload: Data("{}".utf8)),
    ]

    func testALargeFramesMemoryIsLetGo() throws {
        func inUse() -> Int {
            var statistics = malloc_statistics_t()
            malloc_zone_statistics(nil, &statistics)
            return Int(statistics.size_in_use)
        }
        let size = 15 * 1024 * 1024
        var decoder = DaemonFrameDecoder()
        let before = inUse()
        try autoreleasepool {
            // In pieces, as read, so that the decoder's buffer is its own.
            let bytes = try DaemonFrame(.output, payload: Data(count: size)).encoded()
            for start in stride(from: 0, to: bytes.count, by: 64 * 1024) {
                decoder.append(Data(bytes[start..<min(start + 64 * 1024, bytes.count)]))
            }
            XCTAssertEqual(try decoder.next()?.payload.count, size)
        }
        XCTAssertLessThan(inUse() - before, size / 2)
        decoder.append(try DaemonFrame(.ack).encoded())  // still in use
        XCTAssertEqual(try decoder.next()?.frameType, .ack)
    }

    func testRoundTripEveryMessage() throws {
        for message in sample {
            let frame = try message.frame
            XCTAssertEqual(try DaemonMessage(frame: frame), message)
            var decoder = DaemonFrameDecoder()
            decoder.append(try message.encoded())
            XCTAssertEqual(try decodeAll(&decoder), [message])
        }
    }

    func testCoalescedFramesInOneRead() throws {
        var decoder = DaemonFrameDecoder()
        decoder.append(try encode(sample))
        XCTAssertEqual(try decodeAll(&decoder), sample)
        XCTAssertEqual(decoder.bufferedByteCount, 0)
    }

    func testOneByteAtATime() throws {
        let stream = try encode(sample)
        var decoder = DaemonFrameDecoder()
        var out: [DaemonMessage] = []
        for byte in stream {
            decoder.append(Data([byte]))
            out += try decodeAll(&decoder)
        }
        XCTAssertEqual(out, sample)
        XCTAssertEqual(decoder.bufferedByteCount, 0)
    }

    func testIrregularChunksSplittingHeadersAndPayloads() throws {
        let stream = try encode(sample)
        let sizes = [1, 3, 2, 7, 4, 13, 5, 64, 1, 2]
        var decoder = DaemonFrameDecoder()
        var out: [DaemonMessage] = []
        var i = 0, k = 0
        while i < stream.count {
            let n = min(sizes[k % sizes.count], stream.count - i)
            // A slice with non-zero startIndex, as a read buffer would give.
            decoder.append(stream[stream.startIndex + i ..< stream.startIndex + i + n])
            out += try decodeAll(&decoder)
            i += n
            k += 1
        }
        XCTAssertEqual(out, sample)
    }

    func testPartialFrameWaitsForMore() throws {
        let wire = try DaemonMessage.hello(version: 2).encoded()
        var decoder = DaemonFrameDecoder()
        decoder.append(wire.prefix(3))
        XCTAssertNil(try decoder.next())
        decoder.append(wire.dropFirst(3).prefix(3))
        XCTAssertNil(try decoder.next())
        XCTAssertEqual(decoder.bufferedByteCount, 6)
        decoder.append(wire.dropFirst(6))
        XCTAssertEqual(try decoder.next(), DaemonFrame(.hello, payload: Data([0, 0, 0, 2])))
    }

    func testLargeReplayStreamInChunks() throws {
        // A 4 MiB replay split into 64 KiB Output frames, as handleAttach sends it.
        let replay = Data((0..<(4 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var stream = try DaemonMessage.attached(AttachedReply(ok: true, sessionId: "s", replayBytes: replay.count)).encoded()
        var off = 0
        while off < replay.count {
            let end = min(off + DaemonProtocol.replayChunkSize, replay.count)
            stream.append(try DaemonMessage.output(replay[off..<end]).encoded())
            off = end
        }
        stream.append(try DaemonMessage.replayDone.encoded())

        var decoder = DaemonFrameDecoder()
        var got = Data()
        var sawDone = false
        var i = 0
        while i < stream.count {
            let n = min(10_000, stream.count - i)
            decoder.append(stream[i..<(i + n)])
            i += n
            for message in try decodeAll(&decoder) {
                switch message {
                case .output(let bytes): got.append(bytes)
                case .replayDone: sawDone = true
                case .attached(let reply): XCTAssertEqual(reply.replayBytes, replay.count)
                default: XCTFail("unexpected \(message)")
                }
            }
        }
        XCTAssertTrue(sawDone)
        XCTAssertEqual(got, replay)
    }

    // MARK: - Oversize and malformed

    func testLengthAtTheBoundIsAccepted() throws {
        // bodyLen == kMaxFrameSize is valid (decodeFrame rejects only > kMaxFrameSize).
        var decoder = DaemonFrameDecoder()
        decoder.append(Data([0x01, 0x00, 0x00, 0x00, 0x08]))
        XCTAssertNil(try decoder.next())
        decoder.append(Data(count: Int(DaemonProtocol.maxFrameSize) - 1))
        let frame = try XCTUnwrap(try decoder.next())
        XCTAssertEqual(frame.frameType, .output)
        XCTAssertEqual(frame.payload.count, Int(DaemonProtocol.maxFrameSize) - 1)
    }

    func testOversizeLengthIsRejectedFromTheHeaderAlone() {
        // 0x01000001 = kMaxFrameSize + 1. Rejected without waiting for the body.
        var decoder = DaemonFrameDecoder()
        decoder.append(Data([0x01, 0x00, 0x00, 0x01]))
        XCTAssertThrowsError(try decoder.next()) {
            XCTAssertEqual($0 as? DaemonProtocolError, .frameTooLarge(16_777_217))
        }
        // The stream is unusable afterwards; the decoder keeps failing.
        decoder.append(try! DaemonMessage.list.encoded())
        XCTAssertThrowsError(try decoder.next())
    }

    func testMaxUInt32LengthIsRejected() {
        var decoder = DaemonFrameDecoder()
        decoder.append(Data([0xFF, 0xFF, 0xFF, 0xFF]))
        XCTAssertThrowsError(try decoder.next()) {
            XCTAssertEqual($0 as? DaemonProtocolError, .frameTooLarge(.max))
        }
    }

    func testZeroLengthIsRejected() {
        // bodyLen < 1: no room for the type byte.
        var decoder = DaemonFrameDecoder()
        decoder.append(Data([0, 0, 0, 0]))
        XCTAssertThrowsError(try decoder.next()) {
            XCTAssertEqual($0 as? DaemonProtocolError, .emptyFrame)
        }
    }

    func testFramesBeforeAnOversizeHeaderStillDecode() throws {
        var decoder = DaemonFrameDecoder()
        decoder.append(try DaemonMessage.replayDone.encoded() + Data([0x7F, 0xFF, 0xFF, 0xFF]))
        XCTAssertEqual(try decoder.next(), DaemonFrame(.replayDone))
        XCTAssertThrowsError(try decoder.next())
    }

    func testOversizePayloadIsRefusedOnEncode() {
        let tooBig = Data(count: Int(DaemonProtocol.maxFrameSize))
        XCTAssertThrowsError(try DaemonMessage.input(tooBig).encoded()) {
            XCTAssertEqual($0 as? DaemonProtocolError, .payloadTooLarge(tooBig.count))
        }
        XCTAssertNoThrow(try DaemonMessage.input(tooBig.dropLast()).encoded())
    }

    func testWrongSizedBinaryPayloadsAreMalformed() {
        let cases: [(UInt8, Int)] = [(0x01, 3), (0x01, 5), (0x02, 4), (0x09, 7), (0x09, 9), (0x0B, 2)]
        for (type, count) in cases {
            XCTAssertThrowsError(try DaemonMessage(frame: DaemonFrame(type: type, payload: Data(count: count))), "type \(type) size \(count)") {
                guard case .malformedPayload = $0 as? DaemonProtocolError else { return XCTFail("\($0)") }
            }
        }
    }

    func testInvalidJSONIsMalformed() {
        XCTAssertThrowsError(try DaemonMessage(frame: DaemonFrame(.spawned, payload: Data("not json".utf8)))) {
            XCTAssertEqual(($0 as? DaemonProtocolError).map { if case .malformedPayload(.spawned, _) = $0 { true } else { false } }, true)
        }
    }

    // MARK: - Unknown types and fields

    func testUnknownFrameTypesDecodeAndPassThrough() throws {
        // Handoff, Milestone 3 and unassigned codes are not rejected by the
        // framing (decodeFrame takes any type byte); they surface as .unknown.
        for type: UInt8 in [0x00, 0x11, 0x18, 0x34, 0x7E, 0x80, 0xFF] {
            var decoder = DaemonFrameDecoder()
            decoder.append(Data([0, 0, 0, 3, type, 0xAB, 0xCD]) + (try DaemonMessage.list.encoded()))
            let first = try XCTUnwrap(try decoder.next())
            XCTAssertNil(first.frameType)
            XCTAssertEqual(try DaemonMessage(frame: first), .unknown(type: type, payload: Data([0xAB, 0xCD])))
            XCTAssertEqual(try decoder.next().map { try DaemonMessage(frame: $0) }, .list)
        }
    }

    func testUnknownJSONFieldsAreIgnored() throws {
        // What a current daemon actually sends: Attached with agentState
        // (protocol v2, docs "Optional Fields on Existing Frames"), SessionList
        // with attachedCount/agentState entries, Spawned with displaced.
        let attached = #"{"agentState":{"state":"working","changedAtMs":1796234400000},"exitCode":0,"exited":false,"ok":true,"pid":7,"replayBytes":0,"sessionId":"s"}"#
        XCTAssertEqual(try DaemonMessage(frame: DaemonFrame(.attached, payload: Data(attached.utf8))),
                       .attached(AttachedReply(ok: true, sessionId: "s", pid: 7, exited: false, exitCode: 0, replayBytes: 0,
                                               agentState: AgentStateSnapshot(state: "working", changedAtMs: 1_796_234_400_000, hookAuthoritative: false))))

        let list = #"{"sessions":[{"agentState":{},"attached":true,"attachedCount":2,"exitCode":0,"exited":false,"pid":9,"replayBytes":3,"sessionId":"a"}],"tabLayouts":[]}"#
        XCTAssertEqual(try DaemonMessage(frame: DaemonFrame(.sessionList, payload: Data(list.utf8))),
                       .sessionList(SessionList(sessions: [SessionInfo(sessionId: "a", pid: 9, attached: true, exited: false, exitCode: 0, replayBytes: 3,
                                                                       agentState: AgentStateSnapshot(state: "idle", changedAtMs: 0, hookAuthoritative: false))],
                                                tabLayouts: [])))

        let spawned = #"{"displaced":true,"error":"Window displaced by takeover","ok":false}"#
        var refused = SpawnedReply(ok: false, error: "Window displaced by takeover")
        refused.displaced = true
        XCTAssertEqual(try DaemonMessage(frame: DaemonFrame(.spawned, payload: Data(spawned.utf8))), .spawned(refused))
    }

    func testWindowTakeoverFieldsDecode() throws {
        // daemoncontrol.cpp handleWindowAttach: refused, then taken over.
        let json = #"{"already_attached":true,"attachedWindow":{"attachedAtMs":1796326000000,"label":"thinkpad (remote)","remote":true},"error":"Another window is already attached","ok":false,"supportsMultiAttach":true,"supportsTakeover":true}"#
        guard case .windowAttachAck(let refused) = try decode(.windowAttachAck, json) else { return XCTFail() }
        XCTAssertEqual([refused.alreadyAttached, refused.supportsTakeover, refused.supportsMultiAttach], [true, true, true])
        XCTAssertEqual(refused.attachedWindow, AttachedWindow(label: "thinkpad (remote)", remote: true, attachedAtMs: 1_796_326_000_000))

        let taken = #"{"displacedPrevious":true,"ok":true,"ownsControlSocket":true,"previousWindow":{"label":"thinkpad (remote)","remote":true},"windowToken":"w2"}"#
        guard case .windowAttachAck(let ack) = try decode(.windowAttachAck, taken) else { return XCTFail() }
        XCTAssertEqual(ack.displacedPrevious, true)
        XCTAssertEqual(ack.previousWindow, AttachedWindow(label: "thinkpad (remote)", remote: true))

        // daemonserver.cpp handleAttach.
        let attached = #"{"displaced":true,"error":"Window displaced by takeover","ok":false}"#
        guard case .attached(let reply) = try decode(.attached, attached) else { return XCTFail() }
        XCTAssertEqual(reply.displaced, true)

        var request = WindowAttachRequest()
        (request.takeover, request.windowLabel) = (true, "Mac (remote)")
        XCTAssertEqual(String(decoding: try DaemonMessage.windowAttach(request).frame.payload, as: UTF8.self),
                       #"{"takeover":true,"windowLabel":"Mac (remote)"}"#)
        (request.takeover, request.multiAttach) = (nil, true)
        XCTAssertEqual(String(decoding: try DaemonMessage.windowAttach(request).frame.payload, as: UTF8.self),
                       #"{"multiAttach":true,"windowLabel":"Mac (remote)"}"#)
    }

    // MARK: - Requests decode with the daemon's defaults

    private func decode(_ type: FrameType, _ json: String) throws -> DaemonMessage {
        try DaemonMessage(frame: DaemonFrame(type, payload: Data(json.utf8)))
    }

    func testMinimalSpawnTakesHandleSpawnDefaults() throws {
        // daemonserver.cpp handleSpawn: empty program/args/cwd/env, cols 80, rows 24, pixels 0, scopedToSelf false.
        XCTAssertEqual(try decode(.spawn, #"{"program":"/bin/sh"}"#),
                       .spawn(SpawnRequest(program: "/bin/sh", args: [], cwd: "", env: [], cols: 80, rows: 24,
                                           pixelWidth: 0, pixelHeight: 0, scopedToSelf: false)))
    }

    func testSpawnClampsSizesLikeHandleSpawn() throws {
        // std::max(1, cols/rows), std::max(0, pixel sizes).
        guard case .spawn(let s) = try decode(.spawn, #"{"cols":0,"rows":-3,"pixelWidth":-1,"pixelHeight":-2}"#) else { return XCTFail() }
        XCTAssertEqual([s.cols, s.rows, s.pixelWidth, s.pixelHeight], [1, 1, 0, 0])
    }

    func testRemoteModeSpawnWithoutProgramDecodes() throws {
        // daemonpty.cpp:1010-1031 serverPrepare branch: argv instead of program/args, no replaceEnv or scopedToSelf.
        let json = #"{"argv":["/bin/zsh","-l"],"cols":80,"cwd":"/home/u","env":["A=1"],"pixelHeight":384,"pixelWidth":640,"rows":24,"serverPrepare":true}"#
        var expected = SpawnRequest(program: "", args: [], cwd: "/home/u", env: ["A=1"], cols: 80, rows: 24,
                                    pixelWidth: 640, pixelHeight: 384)
        expected.serverPrepare = true
        expected.argv = ["/bin/zsh", "-l"]
        XCTAssertEqual(try decode(.spawn, json), .spawn(expected))
    }

    func testLocalDaemonPtySpawnDecodes() throws {
        // The exact object daemonpty.cpp:1022-1039 builds on the local branch
        // (program, args, cwd, env, replaceEnv, scopedToSelf, sizes, meta, windowToken),
        // as QJsonDocument::Compact writes it.
        let json = #"{"args":["-l"],"cols":80,"cwd":"/Users/me","env":["TERM=xterm-256color","HOME=/Users/me"],"meta":{"paneId":"p1"},"pixelHeight":384,"pixelWidth":640,"program":"/bin/zsh","replaceEnv":true,"rows":24,"scopedToSelf":false,"windowToken":"w1"}"#
        XCTAssertEqual(json.utf8.count, 237)
        var expected = SpawnRequest(program: "/bin/zsh", args: ["-l"], cwd: "/Users/me",
                                    env: ["TERM=xterm-256color", "HOME=/Users/me"], replaceEnv: true,
                                    cols: 80, rows: 24, pixelWidth: 640, pixelHeight: 384, scopedToSelf: false,
                                    meta: ["paneId": .string("p1")])
        expected.windowToken = "w1"
        XCTAssertEqual(try decode(.spawn, json), .spawn(expected))
    }

    func testMinimalAttachLeavesSizesToTheSession() throws {
        // daemonserver.cpp handleAttach: a missing size field means the session's last size.
        XCTAssertEqual(try decode(.attach, #"{"sessionId":"x"}"#),
                       .attach(AttachRequest(sessionId: "x", cols: nil, rows: nil, pixelWidth: nil, pixelHeight: nil)))
    }

    func testLocalDaemonPtyAttachDecodes() throws {
        // daemonpty.cpp:1078-1087: sessionId, sizes, windowToken, keepHeadless when set.
        let json = #"{"cols":120,"keepHeadless":true,"pixelHeight":800,"pixelWidth":960,"rows":40,"sessionId":"abc123","windowToken":"w1"}"#
        XCTAssertEqual(try decode(.attach, json),
                       .attach(AttachRequest(sessionId: "abc123", cols: 120, rows: 40, pixelWidth: 960, pixelHeight: 800, keepHeadless: true,
                                             windowToken: "w1")))
    }

    func testKillPayloadIsTrimmedLikeHandleKill() throws {
        XCTAssertEqual(try DaemonMessage(frame: DaemonFrame(.kill, payload: Data(" abc\n".utf8))), .kill(sessionId: "abc"))
    }
}
