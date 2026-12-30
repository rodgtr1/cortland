import Foundation

struct HttpRequest: Equatable {
    var method = ""
    var path = ""
    /// What follows the `?`, or empty.
    var query = ""
    /// By lowercased name.
    var headers: [String: String] = [:]
    var body = Data()
}

struct HttpFailure: Error, Equatable {
    var status: Int
    var message: String
}

/// Reads one HTTP/1.1 request, with a Content-Length or a chunked body, as its
/// bytes arrive.
struct HttpParser {
    static let maxHeaderBytes = 64 * 1024
    static let maxBodyBytes = 4 * 1024 * 1024

    private enum State { case headers, body(left: Int), chunkSize, chunkData(left: Int), chunkEnd, trailers, done }

    private var state = State.headers
    /// A slice, so that taking bytes off its front moves none of the rest.
    private var buffer: ArraySlice<UInt8> = []
    /// How much of `buffer` is known not to hold the end of the headers or
    /// trailers, so that no byte is looked at again for each one that comes.
    private var searched = 0
    private var request = HttpRequest()

    /// The request once it's whole; nil while there's more to come.
    mutating func feed(_ bytes: some Sequence<UInt8>) throws(HttpFailure) -> HttpRequest? {
        buffer += bytes
        while true {
            switch state {
            case .headers:
                guard let end = findBlankLine(), end <= Self.maxHeaderBytes else {
                    if buffer.count > Self.maxHeaderBytes { throw HttpFailure(status: 400, message: "Request headers too large") }
                    return nil
                }
                let head = Array(buffer.prefix(end))
                buffer.removeFirst(end + 4)
                state = try readHead(head)

            case .body(let left):
                let taken = take(left)
                state = taken == left ? .done : .body(left: left - taken)
                if taken < left { return nil }

            case .chunkSize:
                guard let end = find("\r\n") else {
                    if buffer.count > 1024 { throw HttpFailure(status: 400, message: "Malformed chunk size") }
                    return nil
                }
                let line = text(buffer.prefix(end).prefix { $0 != UInt8(ascii: ";") })
                buffer.removeFirst(end + 2)
                guard !line.isEmpty, line.utf8.allSatisfy({ isxdigit(Int32($0)) != 0 }), let size = Int(line, radix: 16) else {
                    throw HttpFailure(status: 400, message: "Invalid chunk size")
                }
                guard size <= Self.maxBodyBytes - request.body.count else { throw Self.tooLarge }
                state = size == 0 ? .trailers : .chunkData(left: size)

            case .chunkData(let left):
                let taken = take(left)
                state = taken == left ? .chunkEnd : .chunkData(left: left - taken)
                if taken < left { return nil }

            case .chunkEnd:
                guard buffer.count >= 2 else { return nil }
                guard buffer.starts(with: "\r\n".utf8) else { throw HttpFailure(status: 400, message: "Malformed chunk terminator") }
                buffer.removeFirst(2)
                state = .chunkSize

            case .trailers:
                if !buffer.starts(with: "\r\n".utf8), findBlankLine() == nil {
                    if buffer.count > Self.maxHeaderBytes { throw HttpFailure(status: 400, message: "Chunk trailers too large") }
                    return nil
                }
                state = .done

            case .done:
                return request
            }
        }
    }

    private static let tooLarge = HttpFailure(status: 413, message: "Request body too large")

    /// Moves up to `count` bytes to the body.
    private mutating func take(_ count: Int) -> Int {
        let taken = min(count, buffer.count)
        request.body.append(contentsOf: buffer.prefix(taken))
        buffer.removeFirst(taken)
        return taken
    }

    private mutating func findBlankLine() -> Int? {
        let end = find("\r\n\r\n", from: searched)
        // The last three may be the start of it.
        searched = end == nil ? max(0, buffer.count - 3) : 0
        return end
    }

    /// How many bytes come before `text`, looking from `start` on.
    private func find(_ text: StaticString, from start: Int = 0) -> Int? {
        let wanted = UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount)
        guard buffer.count >= start + wanted.count else { return nil }
        return (buffer.startIndex + start...(buffer.endIndex - wanted.count)).first { at in
            buffer[at] == wanted[0] && buffer[at..<(at + wanted.count)].elementsEqual(wanted)
        }.map { $0 - buffer.startIndex }
    }

    /// Without the spaces, tabs and returns around it.
    private func text(_ bytes: some BidirectionalCollection<UInt8>) -> String {
        let isBlank: (UInt8) -> Bool = { $0 == 0x20 || (0x09...0x0D).contains($0) }
        let start = bytes.drop(while: isBlank)
        guard let last = start.lastIndex(where: { !isBlank($0) }) else { return "" }
        return String(decoding: start[...last], as: UTF8.self)
    }

    private mutating func readHead(_ head: [UInt8]) throws(HttpFailure) -> State {
        // By bytes: Swift counts "\r\n" as one character.
        let lines = head.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        let first = text(lines[0]).split(separator: " ", omittingEmptySubsequences: false)
        guard first.count == 3, !first[0].isEmpty, !first[1].isEmpty, first[2].hasPrefix("HTTP/1.") else {
            throw HttpFailure(status: 400, message: "Malformed request line")
        }
        request.method = String(first[0])
        let target = first[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        request.path = String(target[0])
        request.query = target.count > 1 ? String(target[1]) : ""

        for line in lines.dropFirst() where !text(line).isEmpty {
            guard let colon = line.firstIndex(of: UInt8(ascii: ":")), colon > line.startIndex else {
                throw HttpFailure(status: 400, message: "Malformed header")
            }
            let name = text(line[..<colon]).lowercased(), value = text(line[(colon + 1)...])
            guard let earlier = request.headers[name] else {
                request.headers[name] = value
                continue
            }
            if name == "content-length" {
                guard earlier == value else { throw HttpFailure(status: 400, message: "Conflicting Content-Length headers") }
                continue
            }
            // Never merged or overwritten without a word: a check reads it.
            if name == "origin" { throw HttpFailure(status: 400, message: "Duplicate header") }
            request.headers[name] = earlier + ", " + value
        }

        if let encoding = request.headers["transfer-encoding"], !encoding.isEmpty {
            let last = encoding.lowercased().split(separator: ",", omittingEmptySubsequences: false).last ?? ""
            guard last.trimmingCharacters(in: .whitespaces) == "chunked" else {
                throw HttpFailure(status: 400, message: "Unsupported Transfer-Encoding")
            }
            return .chunkSize
        }
        guard let length = request.headers["content-length"] else { return .done }
        guard !length.isEmpty, length.utf8.allSatisfy({ isdigit(Int32($0)) != 0 }) else {
            throw HttpFailure(status: 400, message: "Invalid Content-Length")
        }
        guard let count = Int(length), count <= Self.maxBodyBytes else { throw Self.tooLarge }
        return .body(left: count)
    }
}
