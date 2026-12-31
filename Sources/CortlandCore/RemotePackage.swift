import Foundation

/// The cortlandd that Cortland installs on a host: one release of
/// cortland-linux. The values are from its `manifest.json`; `docs/release.md`
/// says when to change them.
public struct RemotePackage: Equatable, Sendable {
    public struct File: Equatable, Sendable {
        /// As `uname -m` says it.
        public let arch: String
        public let name: String
        public let sha256: String
        public let downloadBytes: Int
        public let unpackedBytes: Int

        public init(arch: String, name: String, sha256: String, downloadBytes: Int, unpackedBytes: Int) {
            (self.arch, self.name, self.sha256) = (arch, name, sha256)
            (self.downloadBytes, self.unpackedBytes) = (downloadBytes, unpackedBytes)
        }
    }

    public let version: String
    public let buildId: String
    public let files: [File]

    public init(version: String, buildId: String, files: [File]) {
        (self.version, self.buildId, self.files) = (version, buildId, files)
    }

    public static let pinned = RemotePackage(
        version: "1.1.1",
        buildId: "1.1.1-9fd58ffe6e0a-820c1495a96a",
        files: [
            File(arch: "x86_64", name: "cortlandd-1.1.1-linux-x86_64.tar.gz",
                 sha256: "6602ba59e29dc1f0dde8bd0a9d9a5cfd4f78763aaa6390f494ea9bd4ef0954b5",
                 downloadBytes: 11_017_400, unpackedBytes: 27_142_512),
            File(arch: "aarch64", name: "cortlandd-1.1.1-linux-aarch64.tar.gz",
                 sha256: "2901cddd05f59b698daaa1b587e2900bfa903029539c80ba139d398e12f42b31",
                 downloadBytes: 10_522_516, unpackedBytes: 24_555_872),
        ]
    )

    /// By number, part by part: 1.9.0 is older than 1.10.0. False when either
    /// has anything but numbers.
    static func isOlder(_ version: String, than other: String) -> Bool {
        func numbers(_ text: String) -> [Int]? {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { $0.utf8.allSatisfy((48...57).contains) ? Int($0) : nil }
            return numbers.count == parts.count ? numbers : nil
        }
        guard var a = numbers(version), var b = numbers(other) else { return false }
        while a.count < b.count { a.append(0) }
        while b.count < a.count { b.append(0) }
        return a.lexicographicallyPrecedes(b)
    }

    // MARK: - What can go in a path, a URL or a script (Linux's checks)

    static func isValidVersion(_ text: String) -> Bool {
        text.wholeMatch(of: /[0-9A-Za-z_+][0-9A-Za-z._+\-]{0,63}/) != nil && !text.contains("..")
    }

    static func isValidFileName(_ text: String) -> Bool {
        text.wholeMatch(of: /cortlandd-[0-9A-Za-z.+_\-]+-linux-[a-z0-9_]+\.tar\.gz/) != nil
    }

    static func isValidSHA256(_ text: String) -> Bool {
        text.wholeMatch(of: /[0-9a-f]{64}/) != nil
    }
}
