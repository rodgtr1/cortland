import Foundation

typealias HttpHeaders = [(name: String, value: String)]

/// What the checks before any route say of a request whose caller is already
/// known (ApiServer.admit), in the order of cortland-linux's docs/protocol.md §13.5.
struct RequestCheck {
    /// What to answer instead of taking the request to its route.
    var refusal: (status: Int, error: String)?
    /// An allowed preflight: answered 204.
    var isPreflight = false
    /// For every answer.
    var headers: HttpHeaders = []

    init(_ request: HttpRequest, allowedOrigins: [String], token: String?) {
        if let origin = request.headers["origin"] {
            guard Self.isAllowed(origin, in: allowedOrigins) else {
                refusal = (403, "Origin not allowed")
                return
            }
            headers = [("Access-Control-Allow-Origin", origin), ("Vary", "Origin")]
        }
        if request.method == "OPTIONS" {
            if !headers.isEmpty {
                headers += [("Access-Control-Allow-Methods", "GET, POST"),
                            ("Access-Control-Allow-Headers", "Authorization, Content-Type")]
            }
            isPreflight = true
            return
        }
        // After the preflights: a browser sends no token with one.
        guard let token, !token.isEmpty, let given = Self.bearerToken(request.headers["authorization"]),
              ApiToken.matches(given, token) else {
            refusal = (401, "Unauthorized")
            headers.append(("WWW-Authenticate", "Bearer"))
            return
        }
        if request.method == "POST", !Self.isJSON(request.headers["content-type"]) {
            refusal = (415, "Content-Type must be application/json")
        }
    }

    /// `null` never is, listed or not. By bytes: Swift calls two spellings of
    /// an accented letter equal.
    private static func isAllowed(_ origin: String, in allowed: [String]) -> Bool {
        guard !origin.isEmpty, origin.lowercased() != "null" else { return false }
        return allowed.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(origin.utf8) }
    }

    /// What follows "Bearer ", in any case.
    private static func bearerToken(_ header: String?) -> String? {
        let parts = (header ?? "").split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return parts[1].trimmingCharacters(in: .whitespaces)
    }

    private static func isJSON(_ type: String?) -> Bool {
        let media = (type ?? "").prefix { $0 != ";" }
        return media.trimmingCharacters(in: .whitespaces).lowercased() == "application/json"
    }
}
