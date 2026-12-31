import CryptoKit
import Foundation

/// Puts the pinned cortlandd in ~/.local/share/cortland/remote/ on a host, over
/// ssh, once the person has said so (`RemoteInstaller` in cortland-linux).
/// Nothing else on the host is written.
public struct RemoteInstaller: Sendable {
    /// What the person is asked about.
    public struct Offer: Equatable, Sendable {
        public let host: RemoteHost
        public let version: String
        public let buildId: String
        public let file: RemotePackage.File
        public let url: URL

        /// The folder it goes in, on the host.
        public var folder: String { "~/.local/share/cortland/remote/\(version)" }
        /// As Linux writes it: "10.5 MB".
        public var size: String { String(format: "%.1f MB", Double(file.downloadBytes) / 1_048_576) }
    }

    public enum Step: Equatable, Sendable { case downloading, checking, copying, starting }

    /// Why it wasn't installed, in words for the person. `cause` goes in the log.
    public struct Failure: Error, Equatable, CustomStringConvertible {
        public let description: String
        var cause: String?

        init(_ description: String, cause: String? = nil) { (self.description, self.cause) = (description, cause) }

        static let wrongFile = "The download isn't the file Cortland expected, so it wasn't installed."
        static let noDownload = "Couldn't download cortlandd. Check this Mac's internet connection."
    }

    public var package = RemotePackage.pinned
    /// Runs ssh, for the probe too.
    public var runner: any ProcessRunning = ProcessRunner.shared
    /// Puts what's at the URL in the file. Blocks.
    public var download: @Sendable (URL, URL, ProcessStop) throws -> Void = RemoteInstaller.fetch
    /// Where downloads are kept.
    public var cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Cortland/remote")
    /// A line for each install.
    public var log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Cortland/remote-install.log")

    public init() {}

    /// What can be installed on `host`, which has no cortlandd and whose
    /// `uname -sm` is `system`. Nil when there's nothing for it, and for a host
    /// with a `remote_bin`.
    public func offer(for host: RemoteHost, system: String) -> Offer? {
        let parts = system.split(separator: " ").map(String.init)
        guard host.transport == "ssh", !host.namesRemoteBin, parts.count == 2, parts[0] == "Linux",
              let file = package.files.first(where: { $0.arch == parts[1] }),
              RemotePackage.isValidVersion(package.version), RemotePackage.isValidFileName(file.name),
              RemotePackage.isValidSHA256(file.sha256),
              let url = URL(string: "https://github.com/rodgtr1/cortland-linux/releases/download/v\(package.version)/\(file.name)")
        else { return nil }
        return Offer(host: host, version: package.version, buildId: package.buildId, file: file, url: url)
    }

    /// Installs it, and returns the host with the `remoteBin` to run. Blocks.
    /// Throws a `Failure`.
    public func install(_ offer: Offer, stop: ProcessStop = ProcessStop(),
                        onStep: @Sendable (Step) -> Void = { _ in }) throws -> RemoteHost {
        do {
            let tarball = try fetchChecked(offer, stop, onStep)
            onStep(.copying)
            var host = offer.host
            host.remoteBin = try upload(tarball, offer, stop)
            record("install", offer, failure: nil)
            return host
        } catch {
            var failure = error as? Failure ?? Failure(error.localizedDescription)
            if stop.isStopped { failure = Failure("The window was closed before it was done.") }
            record("install", offer, failure: failure)
            throw failure
        }
    }

    // MARK: - On this Mac

    /// The file with the pinned hash: the one kept from before, or a new download.
    private func fetchChecked(_ offer: Offer, _ stop: ProcessStop, _ onStep: (Step) -> Void) throws -> URL {
        let files = FileManager.default
        let kept = cache.appendingPathComponent(offer.file.name)
        if files.fileExists(atPath: kept.path) {
            onStep(.checking)
            if try Self.sha256(of: kept) == offer.file.sha256 { return kept }
            try files.removeItem(at: kept)
        }
        onStep(.downloading)
        try files.createDirectory(at: cache, withIntermediateDirectories: true)
        let new = cache.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? files.removeItem(at: new) }
        do {
            try download(offer.url, new, stop)
        } catch let error as URLError {
            throw Failure(Failure.noDownload, cause: error.localizedDescription)
        }
        onStep(.checking)
        let hash = try Self.sha256(of: new)
        guard hash == offer.file.sha256 else { throw Failure(Failure.wrongFile, cause: "SHA-256 is \(hash)") }
        // Over one that another window has just kept, too.
        guard rename(new.path, kept.path) == 0 else {
            throw Failure("Couldn't keep the download in \(cache.path): \(String(cString: strerror(errno)))")
        }
        return kept
    }

    private static func sha256(of file: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
    }

    private final class Outcome: @unchecked Sendable { var error: (any Error)? }

    /// Throws a `URLError` when the download is what failed.
    @Sendable static func fetch(_ url: URL, to file: URL, stop: ProcessStop) throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let outcome = Outcome(), done = DispatchSemaphore(value: 0)
        let task = session.downloadTask(with: url) { downloaded, response, error in
            do {
                if let error { throw error }
                guard let downloaded, (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                try FileManager.default.moveItem(at: downloaded, to: file)
            } catch {
                outcome.error = error
            }
            done.signal()
        }
        task.resume()
        stop.onStop { task.cancel() }
        done.wait()
        stop.onStop(nil)
        if let error = outcome.error { throw error }
    }

    // MARK: - On the host

    /// Returns the path of the cortlandd there.
    private func upload(_ tarball: URL, _ offer: Offer, _ stop: ProcessStop) throws -> String {
        let name = offer.host.name
        do {
            try offer.host.checkSSH()
        } catch {
            throw Failure("\(error)")
        }
        let input = try FileHandle(forReadingFrom: tarball)
        defer { try? input.close() }
        let result = try runner.run(
            executableURL: URL(fileURLWithPath: RemoteHost.ssh),
            arguments: ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15",
                        "-o", "ServerAliveCountMax=3", "--", offer.host.host,
                        RemoteProbe.forAnyShell(Self.script(version: offer.version, sha256: offer.file.sha256))],
            currentDirectoryURL: nil, environment: nil, timeout: 600, input: input, stop: stop
        )
        let said = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        switch result.terminationStatus {
        case 0: break
        case 12:
            throw Failure("\(name) has neither sha256sum nor shasum, so the download can't be checked there. "
                + "Install one of them on \(name), then try again.", cause: said)
        case 13: throw Failure(Failure.wrongFile, cause: said)
        default: throw Failure(said.isEmpty ? "\(name) stopped answering over SSH." : said)
        }
        let marker = "INSTALLED_BIN="
        let answer = result.stdout.components(separatedBy: .newlines).last { $0.hasPrefix(marker) }
        guard let bin = answer?.dropFirst(marker.count), !bin.isEmpty else {
            throw Failure("\(name) didn't say where cortlandd is.")
        }
        return String(bin)
    }

    /// cortland-linux's install script (`installOrUpdate`), but for the cleanup,
    /// which here also sees to `OLD`: back in its place when nothing took it,
    /// else deleted. It's empty from before the trap, so that one in the host's
    /// environment is never used. The tarball is the script's stdin.
    static func script(version: String, sha256: String) -> String {
        #"""
        set -eu
        [ -n "${HOME:-}" ] && [ "$HOME" != "/" ] || { echo 'Refusing to run with empty or root HOME' >&2; exit 11; }
        if command -v sha256sum >/dev/null 2>&1; then
          HASH_CMD='sha256sum'
        elif command -v shasum >/dev/null 2>&1; then
          HASH_CMD='shasum -a 256'
        else
          echo 'Remote host has neither sha256sum nor shasum; refusing to unpack unverified tarball' >&2
          exit 12
        fi
        BASE="$HOME/.local/share/cortland/remote"
        mkdir -p -m 0700 "$BASE"
        TMP_TAR="$BASE/.upload.$$.tar.gz"
        TMP_DIR="$BASE/.extract.$$"
        TMP_LINK="$BASE/.current.$$"
        OLD=""
        cleanup() {
          rm -rf -- "$TMP_TAR" "$TMP_DIR" "$TMP_LINK"
          if [ -n "$OLD" ] && [ -e "$OLD" ]; then
            if [ -e "$DEST" ]; then rm -rf -- "$OLD"; else mv -- "$OLD" "$DEST"; fi
          fi
        }
        trap cleanup EXIT INT TERM
        cat > "$TMP_TAR"
        ACTUAL="$($HASH_CMD "$TMP_TAR" | awk '{print tolower($1)}')"
        if [ "$ACTUAL" != '\#(sha256)' ]; then
          echo "Remote SHA-256 mismatch: expected '\#(sha256)', got $ACTUAL" >&2
          exit 13
        fi
        mkdir -p -m 0700 "$TMP_DIR"
        tar -xzf "$TMP_TAR" -C "$TMP_DIR"
        if [ ! -f "$TMP_DIR/cortlandd" ]; then
          echo 'Tarball did not contain cortlandd binary' >&2
          exit 14
        fi
        for bin in cortlandd cortland-agent-status cortland-ctl cortland-telemetry cortland-sandbox-net; do
          [ -f "$TMP_DIR/$bin" ] && chmod 0755 "$TMP_DIR/$bin"
        done
        DEST="$BASE/"'\#(version)'
        OLD=""
        if [ -e "$DEST" ]; then
          OLD="$BASE/.old.$$"
          mv -- "$DEST" "$OLD"
        fi
        mv -- "$TMP_DIR" "$DEST"
        ln -s -- '\#(version)' "$TMP_LINK"
        mv -Tf -- "$TMP_LINK" "$BASE/current"
        if [ -n "$OLD" ]; then rm -rf -- "$OLD"; fi
        printf 'INSTALLED_BIN=%s\n' "$BASE/current/cortlandd"

        """#
    }

    // MARK: - The log

    /// With Linux's fields.
    private func record(_ action: String, _ offer: Offer, failure: Failure?) {
        var entry: [String: Any] = [
            "ts": Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
            "action": action, "host": offer.host.name, "ok": failure == nil, "version": offer.version,
            "buildId": offer.buildId, "sha256": offer.file.sha256, "source": offer.url.absoluteString, "remotePath": offer.folder,
        ]
        if let failure { entry["error"] = [failure.description, failure.cause].compactMap(\.self).joined(separator: " ") }
        guard var line = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        line.append(0x0A)
        try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(log.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        try? FileHandle(fileDescriptor: fd, closeOnDealloc: true).write(contentsOf: line)
    }
}
