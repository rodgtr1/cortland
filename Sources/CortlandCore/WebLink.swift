import Foundation

/// A link a program in a pane asks Cortland to open in the person's browser (`open_url`).
public enum WebLink {
    public static let maximumBytes = 8192

    public static let refusal = "Only web links can be opened: http or https with a host, no user name or password, no control "
        + "characters, and at most \(maximumBytes) bytes"

    public static let noWindow = "Couldn't open the link: Cortland has no window open."

    /// `text` as a link, nil when it isn't one Cortland opens. Open what this
    /// returns, never `text`: then the browser goes to the host that was checked.
    public static func parse(_ text: String) -> URL? {
        guard text.utf8.count <= maximumBytes,
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let separator = text.range(of: "://"),
              ["http", "https"].contains(text[..<separator.lowerBound].lowercased()) else { return nil }
        // Browsers read "\" as "/", and skip extra slashes to find a host.
        let authority = text[separator.upperBound...].prefix { !"/?#".contains($0) }
        guard !authority.isEmpty, !authority.contains(where: { $0 == "@" || $0 == "\\" }),
              let url = URL(string: text), url.user == nil, url.password == nil,
              url.host?.isEmpty == false, UInt16(exactly: url.port ?? 0) != nil else { return nil }
        return url
    }

    /// Where the browser connects for a link `parse` returned.
    static func destination(_ url: URL) -> (host: String, port: UInt16) {
        let usual: UInt16 = url.scheme?.lowercased() == "http" ? 80 : 443
        return (url.host ?? "", url.port.flatMap { UInt16(exactly: $0) } ?? usual)
    }
}

extension SandboxCaller {
    /// Why a sandboxed pane can't have `text` opened, nil when it can. A link
    /// can carry data out, so it goes only where the pane's own network does.
    public static func linkRefusal(_ text: String, from caller: PaneLaunch.SandboxState) -> Refusal? {
        guard caller.allowNetwork else { return Refusal("Not allowed from an offline pane: open_url") }
        guard let url = WebLink.parse(text) else { return Refusal(WebLink.refusal) }
        guard let hosts = caller.hosts else { return nil }
        let (host, port) = WebLink.destination(url)
        if AllowedHosts.parse(hosts).hosts.allows(host, port: port) { return nil }
        return Refusal("Not allowed from this pane: its sandbox reaches only the hosts in allow_hosts, and \(host):\(port) isn't one")
    }
}
