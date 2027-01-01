import CryptoKit
import Foundation

/// Puts the pinned cortlandd in ~/.local/share/cortland/remote/ on a host, over
/// ssh, once the person has said so (`RemoteInstaller` in cortland-linux), and
/// removes it again. Nothing else on the host is written.
public struct RemoteInstaller: Sendable {
    /// What the person is asked about.
    public struct Offer: Equatable, Sendable {
        public let host: RemoteHost
        public let version: String
        public let buildId: String
        public let file: RemotePackage.File
        public let url: URL
        /// The older version there, when this is an update.
        public let from: String?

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
    /// A line for each install, update and removal.
    public var log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Cortland/remote-install.log")
    /// Where the host lists its processes.
    var processes = "/proc"

    public init() {}

    /// What can be installed on `host`, which has no cortlandd and whose
    /// `uname -sm` is `system`. Nil when there's nothing for it, and for a host
    /// with a `remote_bin`.
    public func offer(for host: RemoteHost, system: String) -> Offer? { offer(for: host, system: system, from: nil) }

    /// An update of the cortlandd that Cortland installed on `host`. Nil when
    /// it isn't older, or its version can't be read.
    public func update(of managed: RemoteProbe.Managed, on host: RemoteHost) -> Offer? {
        guard let version = managed.version, RemotePackage.isOlder(version, than: package.version) else { return nil }
        return offer(for: host, system: managed.system, from: version)
    }

    /// What to say of a cortlandd that Cortland didn't install there, when it's
    /// older. `host` has the `remoteBin` found.
    public func notice(ofPackage version: String?, on host: RemoteHost) -> String? {
        guard let version, !host.runsManaged, RemotePackage.isOlder(version, than: package.version) else { return nil }
        return "\(host.name)'s cortlandd is \(version) and comes from a package. Update it with that machine's package manager."
    }

    private func offer(for host: RemoteHost, system: String, from: String?) -> Offer? {
        let parts = system.split(separator: " ").map(String.init)
        guard host.transport == "ssh", !host.namesRemoteBin, parts.count == 2, parts[0] == "Linux",
              let file = package.files.first(where: { $0.arch == parts[1] }),
              RemotePackage.isValidVersion(package.version), RemotePackage.isValidVersion(package.buildId),
              RemotePackage.isValidFileName(file.name),
              RemotePackage.isValidSHA256(file.sha256),
              let url = URL(string: "https://github.com/rodgtr1/cortland-linux/releases/download/v\(package.version)/\(file.name)")
        else { return nil }
        return Offer(host: host, version: package.version, buildId: package.buildId, file: file, url: url, from: from)
    }

    /// Installs it, and returns the host with the `remoteBin` to run. An update
    /// hands over the sessions too, or leaves the older version in use. Blocks.
    /// Throws a `Failure`.
    public func install(_ offer: Offer, stop: ProcessStop = ProcessStop(),
                        onStep: @Sendable (Step) -> Void = { _ in }) throws -> RemoteHost {
        do {
            let tarball = try fetchChecked(offer, stop, onStep)
            onStep(.copying)
            var host = offer.host
            host.remoteBin = try upload(tarball, offer, stop)
            record(offer, failure: nil)
            return host
        } catch {
            var failure = error as? Failure ?? Failure(error.localizedDescription)
            if stop.isStopped { failure = Failure("The window was closed before it was done.") }
            record(offer, failure: failure)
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
        let input = try FileHandle(forReadingFrom: tarball)
        defer { try? input.close() }
        let result = try run(Self.script(for: offer), on: offer.host, input: input, timeout: 600, stop: stop)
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

    private func run(_ script: String, on host: RemoteHost, input: FileHandle, timeout: TimeInterval, stop: ProcessStop) throws -> ProcessResult {
        do {
            try host.checkSSH()
        } catch {
            throw Failure("\(error)")
        }
        return try runner.run(
            executableURL: URL(fileURLWithPath: RemoteHost.ssh),
            arguments: ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15",
                        "-o", "ServerAliveCountMax=3", "--", host.host, RemoteProbe.forAnyShell(script)],
            currentDirectoryURL: nil, environment: nil, timeout: timeout, input: input, stop: stop
        )
    }

    /// cortland-linux's install script (`installOrUpdate`), but for the cleanup,
    /// which here also sees to `OLD`: back in its place when nothing took it,
    /// else deleted. It's empty from before the trap, so that one in the host's
    /// environment is never used. The tarball is the script's stdin.
    ///
    /// An update goes on in the same command, so that `current` is put back even
    /// when the connection is lost before the sessions are handed over.
    static func script(for offer: Offer) -> String {
        let (version, sha256, isUpdate) = (offer.version, offer.file.sha256, offer.from != nil)
        return #"""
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
        \#(isUpdate ? beforeUpdate(to: version) : "")
        cleanup() {
          \#(isUpdate ? "put_back" : "")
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
        \#(isUpdate ? handOver(to: version, buildId: offer.buildId) : "")
        printf 'INSTALLED_BIN=%s\n' "$BASE/current/cortlandd"

        """#
    }

    /// Defines `put_back`, for when the sessions aren't handed over: `current`
    /// is the older version again, unless something else has moved it since.
    private static func beforeUpdate(to version: String) -> String {
        #"""
        HANDED_OVER=""
        PREVIOUS="$(readlink "$BASE/current" || true)"
        put_back() {
          if [ -z "$HANDED_OVER" ] && [ -n "$PREVIOUS" ] && [ "$(readlink "$BASE/current")" = '\#(version)' ]; then
            rm -rf -- "$TMP_LINK"
            ln -s -- "$PREVIOUS" "$TMP_LINK" && mv -Tf -- "$TMP_LINK" "$BASE/current" || true
          fi
        }
        """#
    }

    /// Linux's takeover, but it deletes nothing until the pinned build has
    /// answered, and then only versions older than it. Each failure cleans up
    /// before it writes: a write to a lost connection can end the script.
    private static func handOver(to version: String, buildId: String) -> String {
        #"""
        SAID="$("$BASE/current/cortlandd" --takeover-detached --remote-managed </dev/null)" || {
          cleanup
          echo "The new cortlandd couldn't take over the sessions, so the older one goes on." >&2
          exit 15
        }
        BUILD="$(printf '%s\n' "$SAID" | sed -n 's/^BUILD_ID=//p' | tail -n 1)"
        if [ "$BUILD" != '\#(buildId)' ]; then
          cleanup
          echo "cortlandd answered with build ${BUILD:-unknown} after the update, not \#(buildId)." >&2
          exit 16
        fi
        HANDED_OVER=1
        is_older() {
          awk -v a="$1" -v b="$2" 'BEGIN {
            n = split(a, x, "."); m = split(b, y, ".")
            for (i = 1; i <= n || i <= m; i++) if (x[i] + 0 != y[i] + 0) exit !(x[i] + 0 < y[i] + 0)
            exit 1
          }'
        }
        for entry in "$BASE"/[0-9]*; do
          name="${entry##*/}"
          case "$name" in *[!0-9.]*) continue ;; esac
          if [ "$name" != "$(readlink "$BASE/current")" ] && is_older "$name" '\#(version)'; then
            rm -rf -- "$entry" || true
          fi
        done
        """#
    }

    // MARK: - Removing it

    /// Stops the cortlandd that Cortland installed on `host`, with every session
    /// in it, and deletes its folder. Blocks. Throws a `Failure`.
    public func remove(_ managed: RemoteProbe.Managed, from host: RemoteHost, stop: ProcessStop = ProcessStop()) throws {
        var failure: Failure?
        do {
            let result = try run(removalScript, on: host, input: .nullDevice, timeout: 60, stop: stop)
            if !result.succeeded {
                let said = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                failure = Failure(said.isEmpty ? "\(host.name) stopped answering over SSH." : said)
            }
        } catch {
            failure = error as? Failure ?? Failure(error.localizedDescription)
        }
        if failure != nil, stop.isStopped { failure = Failure("The window was closed before it was done.") }
        var entry: [String: Any] = ["action": "uninstall", "host": host.name, "remotePath": "~/.local/share/cortland/remote"]
        if let version = managed.version { entry["version"] = version }
        record(entry, failure: failure)
        if let failure { throw failure }
    }

    /// cortland-linux's (`uninstall`), but it deletes nothing while cortlandd
    /// runs. `--stop` exits with 0 even when it couldn't stop it, so the host's
    /// processes are what counts. A window's `--bridge` isn't the daemon, and
    /// ends by itself.
    private var removalScript: String {
        #"""
        set -eu
        [ -n "${HOME:-}" ] && [ "$HOME" != "/" ] || { echo 'Refusing to run with empty or root HOME' >&2; exit 11; }
        BASE="$HOME/.local/share/cortland/remote"
        REAL="$(cd "$BASE" && pwd -P)"
        is_running() {
          for exe in '\#(processes)'/[0-9]*/exe; do
            case "$(readlink "$exe" 2>/dev/null || true)" in
              "$REAL"/*/cortlandd*) ;;
              *) continue ;;
            esac
            case "$(tr '\0' ' ' 2>/dev/null <"${exe%exe}cmdline" || true)" in
              *' --bridge '*) ;;
              *) return 0 ;;
            esac
          done
          return 1
        }
        if [ -x "$BASE/current/cortlandd" ]; then
          "$BASE/current/cortlandd" --stop </dev/null || true
        fi
        tries=0
        while is_running; do
          tries=$((tries + 1))
          if [ "$tries" -gt 5 ]; then
            echo "cortlandd didn't stop, so nothing was deleted." >&2
            exit 17
          fi
          sleep 1
        done
        rm -rf -- "$BASE"
        rmdir -- "$HOME/.local/share/cortland" 2>/dev/null || true

        """#
    }

    // MARK: - The log

    private func record(_ offer: Offer, failure: Failure?) {
        var entry: [String: Any] = [
            "action": offer.from == nil ? "install" : "update", "host": offer.host.name, "version": offer.version,
            "buildId": offer.buildId, "sha256": offer.file.sha256, "source": offer.url.absoluteString, "remotePath": offer.folder,
        ]
        if let from = offer.from { entry["fromVersion"] = from }
        record(entry, failure: failure)
    }

    /// With Linux's fields.
    private func record(_ entry: [String: Any], failure: Failure?) {
        var entry = entry
        entry["ts"] = Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        entry["ok"] = failure == nil
        if let failure { entry["error"] = [failure.description, failure.cause].compactMap(\.self).joined(separator: " ") }
        guard var line = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        line.append(0x0A)
        try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(log.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        try? FileHandle(fileDescriptor: fd, closeOnDealloc: true).write(contentsOf: line)
    }
}
