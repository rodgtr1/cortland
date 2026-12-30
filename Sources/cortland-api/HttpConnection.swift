import Foundation

/// One HTTP connection: one request, then its answer or an event stream.
@MainActor final class HttpConnection {
    /// The most a stream's client may be behind.
    private static let maxStreamBacklog = 4 * 1024 * 1024
    /// How long the client has to take in the end of the answer. Closing while
    /// its bytes are still arriving would make TCP throw the answer away.
    private static let lingerTimeout: TimeInterval = 1

    private let channel: Channel
    private var parser = HttpParser()
    private let deadline = Delay()
    private var hasAnswered = false
    private var isStreaming = false

    /// Who's calling, once that's known.
    var login = ""
    var onClose: (() -> Void)?

    var isClosed: Bool { channel.isClosed }

    init(_ fd: Int32) {
        channel = Channel(fd)
        channel.onEnd = { [weak self] in self?.close() }
    }

    /// Reads the request. A connection that hasn't sent all of it in time is closed.
    func readRequest(timeout: TimeInterval, _ handle: @escaping (HttpRequest) -> Void) {
        deadline.set(timeout) { [weak self] in self?.close() }
        channel.onData = { [weak self] bytes in
            guard let self else { return }
            do throws(HttpFailure) {
                guard let request = try parser.feed(bytes) else { return }
                // Not read again until there's an answer, so that a client
                // that sends nothing more and says so still gets it.
                channel.read(false)
                deadline.cancel()
                handle(request)
            } catch {
                answer(error.status, error: error.message)
            }
        }
        channel.read(true)
    }

    func answer(_ status: Int, error: String, headers: HttpHeaders = []) {
        answer(status, json: Self.errorBody(error), headers: headers)
    }

    /// Sends the whole answer, then closes.
    func answer(_ status: Int, json: Data?, headers: HttpHeaders = []) {
        guard !isClosed, !hasAnswered else { return }
        hasAnswered = true
        deadline.cancel()
        channel.read(false)
        channel.onSent = { [weak self] in self?.linger() }
        let type: HttpHeaders = json == nil ? [] : [("Content-Type", "application/json")]
        let body = json ?? Data()
        channel.send(Self.head(status, type + [("Content-Length", "\(body.count)"), ("Connection", "close")] + headers) + body)
    }

    private func linger() {
        channel.finishSending()
        channel.onData = { _ in }
        channel.read(true)
        deadline.set(Self.lingerTimeout) { [weak self] in self?.close() }
    }

    func startStream(headers: HttpHeaders) {
        guard !isClosed, !hasAnswered else { return }
        isStreaming = true
        // Reads only to notice the client leaving.
        channel.onData = { _ in }
        channel.read(true)
        channel.send(Self.head(200, [("Content-Type", "text/event-stream"), ("Cache-Control", "no-cache"),
                                     ("X-Accel-Buffering", "no"), ("Connection", "close")] + headers))
    }

    func stream(_ data: Data) {
        guard isStreaming, !isClosed else { return }
        if channel.unsent + data.count > Self.maxStreamBacklog { return close() }
        channel.send(data)
    }

    func close() {
        guard !isClosed else { return }
        deadline.cancel()
        channel.close()
        onClose?()
        onClose = nil
    }

    static func errorBody(_ message: String) -> Data {
        let text = (try? JSONSerialization.data(withJSONObject: message, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("\"\"".utf8)
        return Data(#"{"ok":false,"error":"#.utf8) + text + Data("}".utf8)
    }

    private static func head(_ status: Int, _ headers: HttpHeaders) -> Data {
        let lines = ["HTTP/1.1 \(status) \(reason(status))"] + headers.map { "\($0.name): \($0.value)" }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 413: "Payload Too Large"
        case 415: "Unsupported Media Type"
        case 502: "Bad Gateway"
        case 503: "Service Unavailable"
        case 504: "Gateway Timeout"
        default: "Error"
        }
    }
}
