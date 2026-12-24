import CortlandDaemonProtocol
import Darwin
import Foundation

// What Cortland runs for a proof (cortland-linux src/proofsite.{h,cpp} and
// VerifyModel::runProofCommands): a "command" part's `run`, and a
// "screenshot" part's steps in a headless browser.
//
// cortlandd's loop is single-threaded, so it runs none of this itself: it
// starts its own binary as a helper (`cortlandd --proof-run SPEC`), which runs
// the commands or takes the screenshots here, plainly, one thing after
// another, and prints the results as JSON. The helper's children each run in
// a process group of their own, killed whole when they end, when the helper
// is told to stop (SIGTERM), and when cortlandd goes away (the helper notices
// it has been orphaned).
//
// Screenshots: the repository's `[proof] serve` starts in the agent's
// checkout, Cortland waits until `[proof] url` answers (if something answers
// there already, nothing starts: screenshots of another checkout's site would
// prove nothing), then drives a headless Chromium-family browser (Chrome,
// Chromium, Brave or Edge) over the Chrome DevTools Protocol through a pipe
// (--remote-debugging-pipe: no port is opened), then stops the browser, the
// server and everything they started.
public enum ProofSite {
    // MARK: - The browser

    /// Where macOS keeps the browsers, in order (each also under ~/Applications).
    public static let browserApps = [
        "Google Chrome.app/Contents/MacOS/Google Chrome",
        "Chromium.app/Contents/MacOS/Chromium",
        "Brave Browser.app/Contents/MacOS/Brave Browser",
        "Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    ]

    /// Executables looked for on PATH after the apps.
    public static let browserNames = [
        "google-chrome-stable", "google-chrome", "chromium", "chromium-browser", "brave", "brave-browser",
        "brave-browser-stable", "microsoft-edge-stable", "microsoft-edge",
    ]

    private static func executable(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    private static func onPath(_ name: String, _ env: [String: String]) -> String {
        for dir in (env["PATH"] ?? "").split(separator: ":") {
            let p = (String(dir) as NSString).appendingPathComponent(name)
            if executable(p) { return p }
        }
        return ""
    }

    /// An installed Chromium-family browser: CORTLAND_PROOF_BROWSER in `env`
    /// when set (a path or a name on PATH; "none" for no browser), else the
    /// first app of `browserApps` in /Applications or ~/Applications, else the
    /// first of `browserNames` on PATH. Empty when there's none.
    public static func findBrowser(env: [String: String], applications: [String]? = nil) -> String {
        if let given = env["CORTLAND_PROOF_BROWSER"]?.trimmingCharacters(in: .whitespaces) {
            if given.isEmpty || given == "none" { return "" }
            if given.contains("/") { return executable(given) ? given : "" }
            return onPath(given, env)
        }
        let home = env["HOME"] ?? NSHomeDirectory()
        let folders = applications ?? ["/Applications", (home as NSString).appendingPathComponent("Applications")]
        for app in browserApps {
            for folder in folders {
                let p = (folder as NSString).appendingPathComponent(app)
                if executable(p) { return p }
            }
        }
        for name in browserNames {
            let p = onPath(name, env)
            if !p.isEmpty { return p }
        }
        return ""
    }

    // MARK: - Where a step goes

    /// `path` (an "open" step's) on the site at `base`; nil when it would
    /// leave the site (another scheme, host or port).
    public static func siteURL(base: URL, path: String) -> URL? {
        let rel = path.isEmpty ? "/" : path
        guard Proof.isSitePath(rel), let out = URL(string: rel, relativeTo: base)?.absoluteURL else { return nil }
        guard out.scheme == base.scheme, out.host == base.host, out.port == base.port else { return nil }
        return out
    }

    // MARK: - The page scripts

    private static func jsonArgument(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode([value])) ?? Data("[null]".utf8), as: UTF8.self)
    }

    private static let shownJS = #"""
  // Shown: a box, and neither it nor an ancestor hidden, undisplayed or
  // fully transparent (a toast inside an opacity:0 wrapper isn't shown).
  const shown = e => !!e.checkVisibility &&
    e.checkVisibility({opacityProperty: true, visibilityProperty: true, contentVisibilityAuto: true});
  function visible(e) {
    if (!e.getBoundingClientRect) return false;
    const r = e.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0) return false;
    return shown(e);
  }
  const norm = s => (s || '').replace(/\s+/g, ' ').trim();
  // An element's text without its hidden parts. A select shows only its
  // chosen options' labels, never the rest.
  function shownText(e) {
    if (e.tagName === 'SELECT')
      return Array.from(e.selectedOptions || []).map(o => o.label || o.text).join(', ');
    let out = '';
    for (const n of e.childNodes) {
      if (n.nodeType === Node.TEXT_NODE) out += n.data;
      else if (n.nodeType === Node.ELEMENT_NODE) {
        if (!shown(n)) continue;
        if (n.tagName === 'BR') { out += ' '; continue; }
        const inline = getComputedStyle(n).display.startsWith('inline');
        out += inline ? shownText(n) : ' ' + shownText(n) + ' ';
      }
    }
    return out;
  }
  function matching(sel) {
    if (sel.startsWith('text=')) {
      let t = norm(sel.slice(5));
      if (t.length > 1 && /^(".*"|'.*')$/.test(t)) t = norm(t.slice(1, -1));
      if (!t) return {error: 'an empty "text=", with no text to find'};
      const textOf = e => norm(e.tagName === 'INPUT' && /^(button|submit|reset)$/i.test(e.type) ? e.value : shownText(e));
      const all = Array.from(document.querySelectorAll('body, body *'))
        .filter(e => visible(e) && !(e.parentElement && e.parentElement.closest('select')));
      let c = all.filter(e => textOf(e) === t);
      if (!c.length) c = all.filter(e => textOf(e).includes(t));
      return {found: c.filter(e => !c.some(o => o !== e && e.contains(o)))};
    }
    let list;
    try { list = document.querySelectorAll(sel); } catch (err) { return {error: 'not a valid CSS selector'}; }
    return {found: Array.from(list).filter(visible)};
  }
"""#

    /// Finds the first visible match of a selector ("text=…" or CSS). `mode`:
    /// 0 just finds, 1 scrolls it into view, 2 also focuses it. Returns
    /// {found, x, y} (its centre) or {error}.
    public static func findScript(_ selector: String, mode: Int) -> String {
        "(function(sel, mode) {\n" + shownJS + #"""
  const m = matching(sel);
  if (m.error) return {error: m.error};
  const el = m.found[0] || null;
  if (!el) return {found: false};
  if (mode > 0) el.scrollIntoView({block: 'center', inline: 'center'});
  if (mode > 1) el.focus();
  const r = el.getBoundingClientRect();
  return {found: true, x: r.left + r.width / 2, y: r.top + r.height / 2};
"""# + "})(\(jsonArgument(.string(selector)))[0], \(mode))"
    }

    /// What an "expect" or "gone" step finds: {ok, seen} or {error}.
    public static func checkScript(_ step: Proof.Step) -> String {
        var want: JSONObject = ["sel": .string(step.value), "gone": .bool(step.action == "gone")]
        if let t = step.text { want["text"] = .string(t) }
        if let f = step.field { want["value"] = .string(f) }
        return "(function(w) {\n" + shownJS + #"""
  const m = matching(w.sel);
  if (m.error) return {error: m.error};
  const found = m.found;
  if (w.gone) return {ok: found.length === 0, seen: String(found.length)};
  if (!found.length) return {ok: false, none: true};
  const valueOf = e => {
    if (e.tagName === 'TEXTAREA' || e.tagName === 'SELECT') return String(e.value);
    if (e.tagName === 'INPUT' && !/^(button|submit|reset|image)$/i.test(e.type)) return String(e.value);
    return null;
  };
  const shownOf = e => {
    if (e.tagName === 'SELECT')
      return Array.from(e.selectedOptions || []).map(o => o.label || o.text).join(', ');
    if (e.tagName === 'TEXTAREA' || e.tagName === 'INPUT') {
      // A password shows dots, not what was typed; these others show no text.
      if (/^(password|checkbox|radio|hidden|file|color|range)$/i.test(e.type || '')) return '';
      return String(e.value);
    }
    return shownText(e);
  };
  if ('value' in w) {
    const v = found.map(valueOf);
    // Not a field now won't be one later: say so at once, not after polling.
    if (v.every(x => x === null))
      return {error: 'not a form field (an input, textarea or select), so it has no value; "text" checks what it shows'};
    return {ok: v.some(x => x === w.value), seen: v.find(x => x !== null)};
  }
  if ('text' in w) {
    const t = found.map(e => norm(shownOf(e)));
    if (!norm(w.text)) return {error: 'expected to show blank text, which anything shows'};
    return {ok: t.some(x => x.includes(norm(w.text))), seen: t[0]};
  }
  return {ok: true};
"""# + "})(\(jsonArgument(.object(want)))[0])"
    }

    static func clipped(_ s: String) -> String {
        let one = s.simplifiedText
        return one.count > 120 ? String(one.prefix(119)) + "…" : one
    }

    // MARK: - CDP messages

    /// One message to the browser: compact JSON and a NUL.
    public static func encodeMessage(id: Int, method: String, params: JSONObject, session: String) -> Data {
        var msg: JSONObject = ["id": .number(Double(id)), "method": .string(method), "params": .object(params)]
        if !session.isEmpty { msg["sessionId"] = .string(session) }
        var data = (try? JSONEncoder().encode(JSONValue.object(msg))) ?? Data()
        data.append(0)
        return data
    }

    /// The whole messages in `buffer` (each ended by a NUL), taken out of it.
    public static func takeMessages(_ buffer: inout Data) -> [JSONObject] {
        var out: [JSONObject] = []
        while let end = buffer.firstIndex(of: 0) {
            let message = buffer[buffer.startIndex..<end]
            buffer = Data(buffer[(end + 1)...])
            if case .object(let o)? = try? JSONDecoder().decode(JSONValue.self, from: Data(message)) { out.append(o) }
        }
        return out
    }
}

// MARK: - Processes

extension ProofSite {
    /// The process groups this process has running, killed when it's told to
    /// stop or is orphaned.
    final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private let lock = NSLock()
        private var groups: Set<pid_t> = []
        func add(_ g: pid_t) { lock.lock(); groups.insert(g); lock.unlock() }
        func remove(_ g: pid_t) { lock.lock(); groups.remove(g); lock.unlock() }
        func killAll() {
            lock.lock()
            let all = groups
            groups = []
            lock.unlock()
            for g in all { killpg(g, SIGKILL) }
        }
    }

    /// A program in its own process group: stop() kills the whole group.
    final class Group: @unchecked Sendable {
        private(set) var pid: pid_t = 0
        private let lock = NSLock()
        private var output = Data()
        private var exitStatus: Int32?
        private let exited = DispatchSemaphore(value: 0)
        private var stopped = false

        /// Starts it; nil when it couldn't (with why in `error`). `extraFd`,
        /// when given, becomes the child's fds 3 and 4.
        static func start(program: String, args: [String], workDir: String, env: [String: String],
                          extraFd: Int32 = -1, error: inout String) -> Group? {
            var outFds: [Int32] = [-1, -1]
            guard pipe(&outFds) == 0 else {
                error = String(cString: strerror(errno))
                return nil
            }
            _ = fcntl(outFds[0], F_SETFD, FD_CLOEXEC)
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&actions, outFds[1], 1)
            posix_spawn_file_actions_adddup2(&actions, outFds[1], 2)
            if extraFd >= 0 {
                posix_spawn_file_actions_adddup2(&actions, extraFd, 3)
                posix_spawn_file_actions_adddup2(&actions, extraFd, 4)
            }
            if !workDir.isEmpty { posix_spawn_file_actions_addchdir_np(&actions, workDir) }
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            posix_spawnattr_setpgroup(&attributes, 0)
            var noSignals = sigset_t()
            sigemptyset(&noSignals)
            posix_spawnattr_setsigmask(&attributes, &noSignals)
            var allSignals = sigset_t()
            sigfillset(&allSignals)
            posix_spawnattr_setsigdefault(&attributes, &allSignals)
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                            | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
            let argv = [program] + args
            let envp = env.map { "\($0.key)=\($0.value)" }
            var child: pid_t = 0
            let status = withCStrings(argv) { a in withCStrings(envp) { e in posix_spawn(&child, program, &actions, &attributes, a, e) } }
            close(outFds[1])
            guard status == 0 else {
                close(outFds[0])
                error = String(cString: strerror(status))
                return nil
            }
            let g = Group()
            let pid = child
            g.pid = pid
            Registry.shared.add(pid)
            let fd = outFds[0]
            let drained = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let n = read(fd, &buffer, buffer.count)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                    g.lock.lock()
                    g.output.append(contentsOf: buffer[0..<n])
                    if g.output.count > 64 * 1024 { g.output = Data(g.output.suffix(64 * 1024)) }
                    g.lock.unlock()
                }
                close(fd)
                drained.signal()
            }
            Thread.detachNewThread {
                var st: Int32 = 0
                while waitpid(pid, &st, 0) < 0 && errno == EINTR {}
                // Whatever it left behind in its group goes with it.
                killpg(pid, SIGKILL)
                Registry.shared.remove(pid)
                _ = drained.wait(timeout: .now() + 1)
                g.lock.lock()
                g.exitStatus = st
                g.lock.unlock()
                g.exited.signal()
                g.exited.signal()
            }
            return g
        }

        /// Its exit code once it has ended: -1 when killed; nil while it runs.
        var exitCode: Int? {
            lock.lock()
            defer { lock.unlock() }
            guard let st = exitStatus else { return nil }
            return st & 0x7f == 0 ? Int((st >> 8) & 0xff) : -1
        }

        var running: Bool { exitCode == nil }

        /// Waits up to `seconds` for it to end; whether it has.
        @discardableResult
        func wait(seconds: Double) -> Bool {
            if !running { return true }
            if exited.wait(timeout: .now() + seconds) == .success {
                exited.signal()
                return true
            }
            return false
        }

        /// SIGTERM to the group, SIGKILL a moment later.
        func stop(grace: Double = 1.5) {
            lock.lock()
            let first = !stopped
            stopped = true
            lock.unlock()
            guard first, pid > 0 else { return }
            killpg(pid, SIGTERM)
            if !wait(seconds: grace) { killpg(pid, SIGKILL) }
            wait(seconds: 2)
        }

        /// The last lines it printed, for an error.
        func outputTail(_ lines: Int = 12) -> String {
            lock.lock()
            let text = String(decoding: output, as: UTF8.self)
            lock.unlock()
            var all = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            while let last = all.last, last.trimmedText.isEmpty { all.removeLast() }
            return all.suffix(lines).joined(separator: "\n").trimmedText
        }

        private static func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
            var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
            pointers.append(nil)
            defer { for p in pointers { free(p) } }
            return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
        }
    }

    // MARK: - Waiting for the site

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            // A dev server's own certificate: any answer means it's up.
            if let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        }
    }

    /// Asks `url` once: its HTTP status (any answer counts: the server is up),
    /// or nil with what went wrong. Proxies are never used.
    public static func ask(_ url: URL, timeout: Double = 3) -> (status: Int?, error: String) {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        final class Box: @unchecked Sendable { var status: Int?; var error = "" }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let task = session.dataTask(with: request) { _, response, error in
            if let http = response as? HTTPURLResponse { box.status = http.statusCode }
            else { box.error = error?.localizedDescription ?? "no answer" }
            done.signal()
        }
        task.resume()
        if done.wait(timeout: .now() + timeout + 1) == .timedOut {
            task.cancel()
            return (nil, "no answer within \(Int(timeout)) s")
        }
        return (box.status, box.error)
    }

    /// Asks `url` until it answers, every `interval`, for at most `timeout`
    /// seconds (0: once), or until `giveUp` says to: its status, or nil with
    /// the last error.
    public static func waitFor(_ url: URL, timeout: Double, interval: Double = 0.25,
                               giveUp: () -> Bool = { false }) -> (status: Int?, error: String) {
        let start = Date()
        var last = ""
        while true {
            let left = timeout - Date().timeIntervalSince(start)
            let got = ask(url, timeout: min(3, max(1, left)))
            if let s = got.status { return (s, "") }
            last = got.error
            if Date().timeIntervalSince(start) + interval >= timeout || giveUp() { return (nil, last) }
            Thread.sleep(forTimeInterval: interval)
        }
    }

    // MARK: - The server

    public struct ServeOptions: Sendable {
        public var command = ""
        public var workDir = ""
        public var env: [String: String] = [:]
        public var url = ""
        public var readyTimeoutSeconds = Proof.defaultServeTimeout
        public init(command: String = "", workDir: String = "", env: [String: String] = [:], url: String = "",
                    readyTimeoutSeconds: Int = Proof.defaultServeTimeout) {
            self.command = command
            self.workDir = workDir
            self.env = env
            self.url = url
            self.readyTimeoutSeconds = readyTimeoutSeconds
        }
    }

    /// Starts the site and waits until it answers: the server's group, or why not.
    static func startServer(_ o: ServeOptions) -> (Group?, String) {
        guard let url = URL(string: o.url) else { return (nil, "\(o.url) isn't a URL") }
        if ask(url, timeout: 1).status != nil {
            return (nil, "something already answers at \(o.url), so Cortland didn't start this checkout's site there. Stop it, or set another [proof] url.")
        }
        var error = ""
        guard let g = Group.start(program: "/bin/sh", args: ["-c", o.command], workDir: o.workDir, env: o.env,
                                  error: &error) else {
            return (nil, "its command couldn't start: \(error)")
        }
        let got = waitFor(url, timeout: Double(o.readyTimeoutSeconds), giveUp: { !g.running })
        if got.status != nil, g.running { return (g, "") }
        var why: String
        if let code = g.exitCode {
            why = code >= 0 ? "its command ended (exit \(code))" : "its command was killed"
        } else {
            why = "\(o.url) didn't answer within \(o.readyTimeoutSeconds) s"
            if !got.error.isEmpty { why += " (\(got.error))" }
        }
        let tail = g.outputTail()
        if !tail.isEmpty { why += ":\n" + tail }
        g.stop()
        return (nil, why)
    }
}

// MARK: - The browser, over the DevTools protocol

extension ProofSite {
    /// A headless browser with one page, driven over --remote-debugging-pipe.
    final class Browser: @unchecked Sendable {
        private var group: Group?
        private var fd: Int32 = -1
        private let lock = NSLock()
        private var nextId = 1
        private var waiting: [Int: (JSONObject?, String) -> Void] = [:]
        private var failure: String?
        private(set) var session = ""
        private var pageErrors: [String] = []
        let name: String

        init(path: String) { name = (path as NSString).lastPathComponent }

        /// Why it stopped, once it has.
        var failed: String? {
            lock.lock()
            defer { lock.unlock() }
            return failure
        }

        /// Starts `path` with a fresh profile in `profileDir` and opens a page;
        /// nil when it's ready, else why not.
        func start(path: String, profileDir: String, env: [String: String], width: Int = 1280,
                   height: Int = 800) -> String? {
            var sv: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else {
                return "no socket for it: \(String(cString: strerror(errno)))"
            }
            _ = fcntl(sv[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(sv[1], F_SETFD, FD_CLOEXEC)
            var one: Int32 = 1
            setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let args = [
                "--headless=new", "--remote-debugging-pipe", "--user-data-dir=" + profileDir, "--no-first-run",
                "--no-default-browser-check", "--disable-extensions", "--disable-background-networking",
                "--disable-component-update", "--disable-default-apps", "--disable-sync",
                "--disable-features=Translate,MediaRouter,OptimizationHints", "--password-store=basic",
                "--use-mock-keychain", "--mute-audio", "--hide-scrollbars", "--window-size=\(width),\(height)",
                "about:blank",
            ]
            var error = ""
            let g = Group.start(program: path, args: args, workDir: profileDir, env: env, extraFd: sv[1], error: &error)
            close(sv[1])
            guard let g else {
                close(sv[0])
                return error
            }
            group = g
            fd = sv[0]
            let readFd = fd
            Thread.detachNewThread { [self] in readLoop(readFd) }
            Thread.detachNewThread { [self] in
                g.wait(seconds: 365 * 24 * 3600)
                let tail = g.outputTail(6)
                var why = "it exited (\(g.exitCode ?? -1))"
                if !tail.isEmpty { why += ":\n" + tail }
                fail(why)
            }
            let deadline = 30.0
            switch call("Target.createTarget", ["url": .string("about:blank")], session: "", timeout: deadline) {
            case .failure(let e): return e.message
            case .success(let r):
                let target = r["targetId"]?.stringValue ?? ""
                switch call("Target.attachToTarget", ["targetId": .string(target), "flatten": .bool(true)], session: "",
                            timeout: deadline) {
                case .failure(let e): return e.message
                case .success(let r): session = r["sessionId"]?.stringValue ?? ""
                }
            }
            _ = call("Page.enable", [:], timeout: deadline)
            _ = call("Runtime.enable", [:], timeout: deadline)
            if case .failure(let e) = call("Emulation.setDeviceMetricsOverride",
                                           ["width": .number(Double(width)), "height": .number(Double(height)),
                                            "deviceScaleFactor": .number(1), "mobile": .bool(false)], timeout: deadline) {
                return e.message
            }
            return nil
        }

        struct Failure: Error { let message: String }

        /// A command to the page (or to the browser with `session` ""),
        /// waited for up to `timeout` seconds.
        func call(_ method: String, _ params: JSONObject, session explicit: String? = nil,
                  timeout: Double) -> Result<JSONObject, Failure> {
            let done = DispatchSemaphore(value: 0)
            final class Box: @unchecked Sendable { var result: JSONObject?; var error = "" }
            let box = Box()
            lock.lock()
            if let failure {
                lock.unlock()
                return .failure(Failure(message: failure))
            }
            let id = nextId
            nextId += 1
            waiting[id] = { r, e in
                box.result = r
                box.error = e
                done.signal()
            }
            let writeFd = fd
            lock.unlock()
            let data = ProofSite.encodeMessage(id: id, method: method, params: params, session: explicit ?? session)
            if !writeAll(writeFd, data) {
                fail("its pipe closed")
            }
            if done.wait(timeout: .now() + timeout) == .timedOut {
                lock.lock()
                waiting[id] = nil
                lock.unlock()
                return .failure(Failure(message: "it took longer than \(Int(timeout)) s"))
            }
            if let r = box.result { return .success(r) }
            return .failure(Failure(message: box.error))
        }

        /// Runtime.evaluate of `expression`: its value back, or the exception.
        func evaluate(_ expression: String, timeout: Double) -> Result<JSONValue, Failure> {
            switch call("Runtime.evaluate", ["expression": .string(expression), "returnByValue": .bool(true),
                                             "awaitPromise": .bool(true)], timeout: timeout) {
            case .failure(let e): return .failure(e)
            case .success(let r):
                if let ex = r["exceptionDetails"]?.objectValue, !ex.isEmpty {
                    var text = ex["exception"]?.objectValue?["description"]?.stringValue ?? ""
                    if text.isEmpty { text = ex["text"]?.stringValue ?? "" }
                    return .failure(Failure(message: String(text.split(separator: "\n").first ?? "")))
                }
                return .success(r["result"]?.objectValue?["value"] ?? .null)
            }
        }

        /// The page's errors since the last call.
        func takePageErrors() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            let out = pageErrors
            pageErrors = []
            return out
        }

        private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
            guard fd >= 0 else { return false }
            return data.withUnsafeBytes { raw -> Bool in
                var sent = 0
                while sent < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress! + sent, raw.count - sent)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { return false }
                    sent += n
                }
                return true
            }
        }

        private func readLoop(_ fd: Int32) {
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = read(fd, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                buffer.append(contentsOf: chunk[0..<n])
                for o in ProofSite.takeMessages(&buffer) { received(o) }
            }
            fail("it closed its pipe")
        }

        private func received(_ o: JSONObject) {
            if let id = o["id"]?.intValue {
                lock.lock()
                let reply = waiting.removeValue(forKey: id)
                lock.unlock()
                if let error = o["error"]?.objectValue {
                    reply?(nil, error["message"]?.stringValue ?? "error")
                } else {
                    reply?(o["result"]?.objectValue ?? [:], "")
                }
                return
            }
            let method = o["method"]?.stringValue ?? ""
            let params = o["params"]?.objectValue ?? [:]
            lock.lock()
            let mine = session
            lock.unlock()
            if method == "Target.detachedFromTarget", !mine.isEmpty, params["sessionId"]?.stringValue == mine {
                return fail("its page closed")
            }
            if method == "Inspector.targetCrashed" { return fail("its page crashed") }
            if method == "Runtime.exceptionThrown", o["sessionId"]?.stringValue == mine {
                let ex = params["exceptionDetails"]?.objectValue ?? [:]
                var text = ex["exception"]?.objectValue?["description"]?.stringValue ?? ""
                if text.isEmpty { text = ex["text"]?.stringValue ?? "" }
                text = String(text.split(separator: "\n").first ?? "").trimmedText
                lock.lock()
                if !text.isEmpty && pageErrors.count < 10 { pageErrors.append(text) }
                lock.unlock()
            }
        }

        private func fail(_ why: String) {
            lock.lock()
            if failure != nil {
                lock.unlock()
                return
            }
            failure = why
            let pending = waiting
            waiting = [:]
            lock.unlock()
            for (_, reply) in pending { reply(nil, why) }
        }

        func stop() {
            lock.lock()
            if failure == nil { failure = "the browser has stopped" }
            let pending = waiting
            waiting = [:]
            let f = fd
            fd = -1
            lock.unlock()
            for (_, reply) in pending { reply(nil, "the browser has stopped") }
            group?.stop()
            if f >= 0 { close(f) }
        }
    }
}

// MARK: - Running the steps

extension ProofSite {
    public static let shotTimeoutMs = 15_000

    /// Runs each part's steps on an open browser, saving screenshots under
    /// `outDir`: one Ran per part, "passed" with its shots, or "failed" at the
    /// first step that didn't work (failedStep, note) with a screenshot of the
    /// page as it was then.
    final class Capture {
        let browser: Browser
        let base: URL
        let outDir: String
        var stepTimeoutMs = Proof.stepTimeoutMs
        var shotTimeoutMs = ProofSite.shotTimeoutMs
        private var results: [Proof.Ran] = []
        private var shotCount = 0
        private var stepStart = Date()
        private var pageErrors: [String] = []
        /// The run ended early (the browser went, a screenshot hung): why.
        private var aborted: String?

        init(browser: Browser, base: URL, outDir: String) {
            self.browser = browser
            self.base = base
            self.outDir = outDir
        }

        private var stepSeconds: Double { Double(stepTimeoutMs) / 1000 }
        private var callSeconds: Double { Double(stepTimeoutMs + 3000) / 1000 }
        private var stepElapsedMs: Int { Int(Date().timeIntervalSince(stepStart) * 1000) }

        private func browserGone() -> Bool { browser.failed != nil }

        func run(_ parts: [[Proof.Step]]) -> [Proof.Ran] {
            try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
            for (index, steps) in parts.enumerated() {
                if let why = aborted {
                    results.append(Proof.Ran(state: "error", note: "it didn't run: \(why)"))
                    continue
                }
                runPart(index, steps)
            }
            return results
        }

        private func gone(_ why: String) -> String {
            "the browser (\(browser.name)) stopped: \(why)"
        }

        private func runPart(_ index: Int, _ steps: [Proof.Step]) {
            let started = Date()
            shotCount = 0
            pageErrors = []
            _ = browser.takePageErrors()
            var ran = Proof.Ran(state: "running")
            results.append(ran)
            func finish() {
                ran.durationMs = Int(Date().timeIntervalSince(started) * 1000)
                pageErrors += browser.takePageErrors()
                if !pageErrors.isEmpty { ran.output = "Errors on the page:\n" + pageErrors.prefix(10).joined(separator: "\n") }
                if !ran.output.isEmpty {
                    let file = (outDir as NSString).appendingPathComponent("page-errors-\(index + 1).txt")
                    if FileManager.default.createFile(atPath: file, contents: Data(ran.output.utf8)) { ran.outputFile = file }
                }
                results[results.count - 1] = ran
            }
            func failed(at step: Int, _ error: String) {
                ran.state = "failed"
                ran.failedStep = step
                ran.note = step < 0 ? "couldn't open the site: \(error)" : error
                if let why = aborted {
                    ran.note = step < 0 ? "couldn't open the site: \(why)" : why
                    return finish()
                }
                // The page as it was when it failed.
                let caption = step < 0 ? "When the site didn't open" : "When step \(step + 1) failed"
                _ = shot(caption, failure: true, into: &ran, part: index)
                if let why = aborted, ran.note.isEmpty { ran.note = why }
                finish()
            }
            // Each part starts on the site: at its own first "open", else at its root.
            if steps.first?.action != "open" {
                stepStart = Date()
                if let error = open(Proof.Step(action: "open", value: "/")) { return failed(at: -1, error) }
            }
            for (i, step) in steps.enumerated() {
                stepStart = Date()
                let error: String?
                switch step.action {
                case "open": error = open(step)
                case "click": error = click(step)
                case "type": error = type(step)
                case "wait": error = wait(step)
                case "reload": error = reload()
                case "expect", "gone": error = check(step)
                case "shot": error = shot(step.value, failure: false, into: &ran, part: index)
                default: error = "\"\(step.action)\" isn't a step"
                }
                if let why = aborted { return failed(at: i, error ?? why) }
                if let error {
                    if browserGone() { aborted = gone(browser.failed ?? "") }
                    return failed(at: i, aborted ?? error)
                }
            }
            // No "shot" step: the page as the steps left it.
            if !ran.shots.contains(where: { !$0.failure }) {
                stepStart = Date()
                if let error = shot("After the last step", failure: false, into: &ran, part: index) {
                    ran.state = "failed"
                    ran.note = aborted ?? "couldn't take a screenshot: \(error)"
                    return finish()
                }
            }
            if ran.state == "running" { ran.state = "passed" }
            finish()
        }

        private func open(_ step: Proof.Step) -> String? {
            guard let url = ProofSite.siteURL(base: base, path: step.value) else {
                return "\"\(step.value)\" isn't a path on the site"
            }
            switch browser.call("Page.navigate", ["url": .string(url.absoluteString)], timeout: callSeconds) {
            case .failure(let e): return e.message
            case .success(let r):
                if let failed = r["errorText"]?.stringValue, !failed.isEmpty {
                    return "couldn't open \(url.absoluteString): \(failed)"
                }
            }
            if let e = settle() { return e }
            return checkStatus()
        }

        /// After "open" or "reload": an HTTP error page is a failure.
        private func checkStatus() -> String? {
            let got = browser.evaluate(
                "(() => { const n = performance.getEntriesByType('navigation')[0]; return {status: n && n.responseStatus || 0, url: location.href}; })()",
                timeout: callSeconds)
            switch got {
            case .failure(let e): return browserGone() ? e.message : nil
            case .success(let v):
                let o = v.objectValue ?? [:]
                let status = o["status"]?.intValue ?? 0
                if status >= 400 { return "\(o["url"]?.stringValue ?? "") answered HTTP \(status)" }
                return nil
            }
        }

        private func settle() -> String? {
            while true {
                let got = browser.evaluate("document.readyState", timeout: callSeconds)
                var error = ""
                switch got {
                case .failure(let e):
                    if browserGone() { return e.message }
                    error = e.message
                case .success(let v):
                    if v.stringValue == "complete" {
                        // A moment for scripts to draw what they draw on load.
                        Thread.sleep(forTimeInterval: 0.2)
                        return nil
                    }
                }
                if stepElapsedMs > stepTimeoutMs {
                    var why = "the page didn't finish loading within \(stepTimeoutMs / 1000) s"
                    if !error.isEmpty { why += " (\(error))" }
                    return why
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }

        /// Polls for a visible match of `selector` until the step's time is up.
        private func locate(_ selector: String, focus: Bool) -> (x: Double, y: Double, error: String?) {
            while true {
                let got = browser.evaluate(ProofSite.findScript(selector, mode: focus ? 2 : 1), timeout: callSeconds)
                var error = ""
                switch got {
                case .failure(let e):
                    if browserGone() { return (0, 0, e.message) }
                    error = e.message
                case .success(let v):
                    let o = v.objectValue ?? [:]
                    if let e = o["error"]?.stringValue { return (0, 0, "\(selector) is \(e)") }
                    if o["found"]?.boolValue == true {
                        return (o["x"]?.doubleValue ?? 0, o["y"]?.doubleValue ?? 0, nil)
                    }
                }
                if stepElapsedMs > stepTimeoutMs {
                    var why = "nothing on the page matches \(selector) (waited \(stepTimeoutMs / 1000) s)"
                    if !error.isEmpty { why += " (\(error))" }
                    return (0, 0, why)
                }
                Thread.sleep(forTimeInterval: 0.15)
            }
        }

        private func click(_ step: Proof.Step) -> String? {
            let at = locate(step.value, focus: false)
            if let e = at.error { return e }
            func mouse(_ type: String) -> JSONObject {
                ["type": .string(type), "x": .number(at.x), "y": .number(at.y), "button": .string("left"),
                 "clickCount": .number(1)]
            }
            _ = browser.call("Input.dispatchMouseEvent", mouse("mouseMoved"), timeout: callSeconds)
            _ = browser.call("Input.dispatchMouseEvent", mouse("mousePressed"), timeout: callSeconds)
            if case .failure(let e) = browser.call("Input.dispatchMouseEvent", mouse("mouseReleased"), timeout: callSeconds) {
                return e.message
            }
            // What the click started (a navigation, a request) gets a moment.
            Thread.sleep(forTimeInterval: 0.25)
            return settle()
        }

        private func type(_ step: Proof.Step) -> String? {
            if !step.into.isEmpty, let e = locate(step.into, focus: true).error { return e }
            if case .failure(let e) = browser.call("Input.insertText", ["text": .string(step.value)], timeout: callSeconds) {
                return e.message
            }
            return nil
        }

        private func wait(_ step: Proof.Step) -> String? {
            if step.ms >= 0 {
                Thread.sleep(forTimeInterval: Double(step.ms) / 1000)
                return browserGone() ? browser.failed : nil
            }
            return locate(step.value, focus: false).error
        }

        private func reload() -> String? {
            // A mark on the old page: the new one has loaded once it's gone.
            if case .failure(let e) = browser.evaluate("window.__cortlandReload = 1", timeout: callSeconds), browserGone() {
                return e.message
            }
            if case .failure(let e) = browser.call("Page.reload", [:], timeout: callSeconds) { return e.message }
            while true {
                switch browser.evaluate("!window.__cortlandReload && document.readyState === 'complete'", timeout: callSeconds) {
                case .failure(let e):
                    if browserGone() { return e.message }
                case .success(let v):
                    if v.boolValue == true {
                        Thread.sleep(forTimeInterval: 0.2)
                        return checkStatus()
                    }
                }
                if stepElapsedMs > stepTimeoutMs {
                    return "the page didn't load again within \(stepTimeoutMs / 1000) s"
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }

        private func check(_ step: Proof.Step) -> String? {
            while true {
                let got = browser.evaluate(ProofSite.checkScript(step), timeout: callSeconds)
                var o: JSONObject = [:]
                var error = ""
                switch got {
                case .failure(let e):
                    if browserGone() { return e.message }
                    error = e.message
                case .success(let v):
                    o = v.objectValue ?? [:]
                    if let e = o["error"]?.stringValue { return "\(step.value) is \(e)" }
                    if o["ok"]?.boolValue == true { return nil }
                }
                if stepElapsedMs > stepTimeoutMs {
                    let seen = ProofSite.clipped(o["seen"]?.stringValue ?? "")
                    let waited = stepTimeoutMs / 1000
                    var why: String
                    if step.action == "gone" {
                        why = "\(step.value) is still on the page (waited \(waited) s)"
                    } else if o["none"]?.boolValue == true || !error.isEmpty {
                        why = "nothing on the page matches \(step.value) (waited \(waited) s)"
                    } else if let f = step.field {
                        why = "expected \(step.value) to have the value \"\(f)\"; it has \"\(seen)\""
                    } else {
                        why = "expected \(step.value) to show \"\(step.text ?? "")\"; it shows \"\(seen)\""
                    }
                    if !error.isEmpty { why += " (\(error))" }
                    return why
                }
                Thread.sleep(forTimeInterval: 0.15)
            }
        }

        /// A screenshot, saved and added to `ran`. A page that doesn't give one
        /// in time ends the run.
        private func shot(_ label: String, failure: Bool, into ran: inout Proof.Ran, part: Int) -> String? {
            let got = browser.call("Page.captureScreenshot", ["format": .string("png")],
                                   timeout: Double(shotTimeoutMs) / 1000)
            switch got {
            case .failure(let e):
                if browserGone() {
                    aborted = gone(browser.failed ?? e.message)
                } else if e.message.hasPrefix("it took longer") {
                    aborted = "the screenshot timed out"
                }
                return aborted ?? e.message
            case .success(let r):
                let png = Data(base64Encoded: r["data"]?.stringValue ?? "") ?? Data()
                shotCount += 1
                let path = (outDir as NSString).appendingPathComponent("\(part + 1)-\(shotCount).png")
                guard !png.isEmpty, (try? png.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil else {
                    return "couldn't save it to \(path)"
                }
                let trimmed = label.trimmedText
                ran.shots.append(Proof.Shot(label: trimmed.isEmpty ? "Screenshot \(ran.shots.count + 1)" : trimmed,
                                            path: path, failure: failure))
                return nil
            }
        }
    }

    public struct ShootOptions: Sendable {
        public var serve = ServeOptions()
        /// findBrowser(); empty: none, and nothing starts.
        public var browser = ""
        /// Where the screenshots go (made if needed).
        public var outDir = ""
        public var stepTimeoutMs = Proof.stepTimeoutMs
        public var shotTimeoutMs = ProofSite.shotTimeoutMs
        public init() {}
    }

    /// Starts the server, then the browser, runs the parts' steps, stops both,
    /// and gives one Ran per part.
    public static func shoot(_ o: ShootOptions, _ parts: [[Proof.Step]]) -> [Proof.Ran] {
        if parts.isEmpty { return [] }
        func failAll(_ why: String) -> [Proof.Ran] { parts.map { _ in Proof.Ran(state: "error", note: why) } }
        if o.browser.isEmpty {
            return failAll("no Chromium-family browser is installed (Chrome, Chromium, Brave or Edge), so Cortland can't take screenshots")
        }
        guard let base = URL(string: o.serve.url) else { return failAll("the site didn't start: \(o.serve.url) isn't a URL") }
        let (server, why) = startServer(o.serve)
        guard let server else { return failAll("the site didn't start: \(why)") }
        defer { server.stop() }
        // Its own folder (0700, a name no one can guess), gone with it.
        var template = Array((NSTemporaryDirectory() as NSString)
            .appendingPathComponent("cortland-browser-\(getpid())-XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else {
            return failAll("Cortland couldn't make a folder for the browser's profile: \(String(cString: strerror(errno)))")
        }
        let profile = String(cString: made)
        defer { try? FileManager.default.removeItem(atPath: profile) }
        let browser = Browser(path: o.browser)
        if let why = browser.start(path: o.browser, profileDir: profile, env: o.serve.env) {
            browser.stop()
            return failAll("the browser (\(browser.name)) didn't start: \(why)")
        }
        defer { browser.stop() }
        let capture = Capture(browser: browser, base: base, outDir: o.outDir)
        capture.stepTimeoutMs = o.stepTimeoutMs
        capture.shotTimeoutMs = o.shotTimeoutMs
        return capture.run(parts)
    }

    /// Removes screenshot folders under `dir` older than `days`.
    public static func pruneShots(_ dir: String, days: Int = 14) {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
            let path = (dir as NSString).appendingPathComponent(name)
            if let m = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date, m < cutoff {
                try? fm.removeItem(atPath: path)
            }
        }
    }
}

// MARK: - Commands

extension ProofSite {
    /// The most of one command's output kept in its file: one that prints
    /// without end mustn't fill the disk before its time is up.
    static let maxSavedOutput = 64 * 1024 * 1024

    /// Runs one command for a proof: `sh -c` in `root`, with `env` (which has
    /// CORTLAND_PROOF=1), in its own process group, killed whole after
    /// `timeoutSeconds`. Its output is kept as capOutput keeps it, and all of
    /// it, untidied, in `outputFile` when that's given and it printed something.
    public static func runCommand(_ command: String, root: String, env: [String: String], timeoutSeconds: Int,
                                  outputFile: String = "", tidy: (Data) -> String) -> Proof.Ran {
        var ran = Proof.Ran(timeoutSeconds: timeoutSeconds)
        var outFds: [Int32] = [-1, -1]
        guard pipe(&outFds) == 0 else {
            ran.state = "error"
            ran.note = String(cString: strerror(errno))
            return ran
        }
        _ = fcntl(outFds[0], F_SETFD, FD_CLOEXEC)
        // The pipe is the only way out: a Group, with the output read here
        // rather than kept as a tail.
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outFds[1], 1)
        posix_spawn_file_actions_adddup2(&actions, outFds[1], 2)
        posix_spawn_file_actions_addchdir_np(&actions, root)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setpgroup(&attributes, 0)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                        | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        let argv = ["/bin/sh", "-c", command]
        let envp = env.map { "\($0.key)=\($0.value)" }
        var child: pid_t = 0
        func cStrings(_ s: [String]) -> [UnsafeMutablePointer<CChar>?] { s.map { strdup($0) } + [nil] }
        var a = cStrings(argv), e = cStrings(envp)
        defer { (a + e).forEach { free($0) } }
        let started = Date()
        let status = posix_spawn(&child, "/bin/sh", &actions, &attributes, &a, &e)
        close(outFds[1])
        guard status == 0 else {
            close(outFds[0])
            ran.state = "error"
            ran.note = "couldn't start: \(String(cString: strerror(status)))"
            return ran
        }
        let pid = child
        Registry.shared.add(pid)
        let half = Proof.maxCommandOutput / 2
        final class Out: @unchecked Sendable {
            var head = Data(), tail = Data()
            var dropped = 0
            var file: FileHandle?
            var saved = 0
        }
        let out = Out()
        if !outputFile.isEmpty, FileManager.default.createFile(atPath: outputFile, contents: nil) {
            out.file = FileHandle(forWritingAtPath: outputFile)
        }
        let fd = outFds[0]
        let drained = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                var bytes = Data(buffer[0..<n])
                if let file = out.file {
                    let room = maxSavedOutput - out.saved
                    try? file.write(contentsOf: bytes.prefix(room))
                    out.saved += min(room, n)
                    if n > room {
                        try? file.write(contentsOf: Data("\n[Cortland stopped saving here: \(Proof.humanBytes(maxSavedOutput))]\n".utf8))
                        try? file.close()
                        out.file = nil
                    }
                }
                if out.head.count < half {
                    let take = min(half - out.head.count, bytes.count)
                    out.head.append(bytes.prefix(take))
                    bytes = Data(bytes.dropFirst(take))
                }
                out.tail.append(bytes)
                if out.tail.count > Proof.maxCommandOutput {
                    let extra = out.tail.count - Proof.maxCommandOutput
                    out.dropped += extra
                    out.tail = Data(out.tail.dropFirst(extra))
                }
            }
            close(fd)
            try? out.file?.close()
            drained.signal()
        }
        let exited = DispatchSemaphore(value: 0)
        final class Status: @unchecked Sendable { var value: Int32 = 0 }
        let st = Status()
        Thread.detachNewThread {
            var s: Int32 = 0
            while waitpid(pid, &s, 0) < 0 && errno == EINTR {}
            st.value = s
            exited.signal()
        }
        var timedOut = false
        if exited.wait(timeout: .now() + .seconds(max(1, timeoutSeconds))) == .timedOut {
            timedOut = true
            killpg(pid, SIGKILL)
            exited.wait()
        }
        // What it left behind in its group goes with it, so the pipe closes.
        killpg(pid, SIGKILL)
        Registry.shared.remove(pid)
        _ = drained.wait(timeout: .now() + 2)
        ran.durationMs = Int(Date().timeIntervalSince(started) * 1000)
        let s = st.value
        if timedOut {
            ran.state = "timedOut"
        } else if s & 0x7f == 0 {
            ran.exitCode = Int((s >> 8) & 0xff)
            ran.state = ran.exitCode == 0 ? "passed" : "failed"
        } else {
            ran.state = "failed"
            ran.note = "killed by signal \(s & 0x7f)"
        }
        // Capped first, so tidying never reads more than the card keeps.
        ran.output = tidy(Data(Proof.capOutput(head: out.head, tail: out.tail, dropped: out.dropped).utf8))
        ran.cut = Proof.outputCut(head: out.head, tail: out.tail, dropped: out.dropped)
        if ran.cut {
            ran.kept = Proof.keptOutput(head: out.head, tail: out.tail, dropped: out.dropped).map { tidy(Data($0.utf8)) }
        }
        if out.saved > 0 {
            ran.outputFile = outputFile
        } else if !outputFile.isEmpty {
            try? FileManager.default.removeItem(atPath: outputFile)
        }
        return ran
    }
}

// MARK: - The helper

extension ProofSite {
    /// What the helper is asked to do (`cortlandd --proof-run SPEC`, SPEC a
    /// JSON file it deletes once read).
    ///   {"kind": "commands", "root", "env": {…}, "commands": [...], "timeoutSeconds", "outDir"}
    ///   {"kind": "shots", "root", "env": {…}, "serve", "url", "serveTimeout",
    ///    "browser", "outDir", "parts": [[steps]], "stepTimeoutMs", "shotTimeoutMs"}
    /// It prints {"results": [Ran, …]} on stdout.
    public static func helperSpec(commands: [String], root: String, env: [String: String],
                                  timeoutSeconds: Int, outDir: String = "") -> JSONObject {
        ["kind": .string("commands"), "root": .string(root), "env": .object(env.mapValues { .string($0) }),
         "commands": .array(commands.map { .string($0) }), "timeoutSeconds": .number(Double(timeoutSeconds)),
         "outDir": .string(outDir)]
    }

    public static func helperSpec(shots o: ShootOptions, parts: [[Proof.Step]]) -> JSONObject {
        ["kind": .string("shots"), "root": .string(o.serve.workDir),
         "env": .object(o.serve.env.mapValues { .string($0) }), "serve": .string(o.serve.command),
         "url": .string(o.serve.url), "serveTimeout": .number(Double(o.serve.readyTimeoutSeconds)),
         "browser": .string(o.browser), "outDir": .string(o.outDir),
         "parts": .array(parts.map { .array(Proof.stepsToJSON($0)) }),
         "stepTimeoutMs": .number(Double(o.stepTimeoutMs)), "shotTimeoutMs": .number(Double(o.shotTimeoutMs))]
    }

    /// How long the helper may take for `spec`, at most, in milliseconds.
    public static func helperBudgetMs(_ spec: JSONObject) -> Int {
        if spec["kind"]?.stringValue == "commands" {
            let n = spec["commands"]?.arrayValue?.count ?? 0
            return (n * ((spec["timeoutSeconds"]?.intValue ?? Proof.defaultCommandTimeout) + 5) + 30) * 1000
        }
        let steps = (spec["parts"]?.arrayValue ?? []).reduce(0) { $0 + ($1.arrayValue?.count ?? 0) + 2 }
        let step = (spec["stepTimeoutMs"]?.intValue ?? Proof.stepTimeoutMs) + 4000
        return (spec["serveTimeout"]?.intValue ?? Proof.defaultServeTimeout) * 1000 + 60_000 + steps * step
    }

    /// Runs what `spec` asks for: the results, one Ran per command or part.
    public static func runSpec(_ spec: JSONObject, tidy: (Data) -> String) -> [Proof.Ran] {
        let env = (spec["env"]?.objectValue ?? [:]).compactMapValues(\.stringValue)
        let root = spec["root"]?.stringValue ?? ""
        if spec["kind"]?.stringValue == "commands" {
            let timeout = spec["timeoutSeconds"]?.intValue ?? Proof.defaultCommandTimeout
            let outDir = spec["outDir"]?.stringValue ?? ""
            if !outDir.isEmpty { try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true) }
            return (spec["commands"]?.arrayValue ?? []).compactMap(\.stringValue).enumerated().map { i, command in
                let file = outDir.isEmpty ? "" : (outDir as NSString).appendingPathComponent("command-\(i + 1).txt")
                return runCommand(command, root: root, env: env, timeoutSeconds: timeout, outputFile: file, tidy: tidy)
            }
        }
        var o = ShootOptions()
        o.serve = ServeOptions(command: spec["serve"]?.stringValue ?? "", workDir: root, env: env,
                               url: spec["url"]?.stringValue ?? "",
                               readyTimeoutSeconds: spec["serveTimeout"]?.intValue ?? Proof.defaultServeTimeout)
        o.browser = spec["browser"]?.stringValue ?? ""
        o.outDir = spec["outDir"]?.stringValue ?? ""
        o.stepTimeoutMs = spec["stepTimeoutMs"]?.intValue ?? Proof.stepTimeoutMs
        o.shotTimeoutMs = spec["shotTimeoutMs"]?.intValue ?? ProofSite.shotTimeoutMs
        let parts = (spec["parts"]?.arrayValue ?? []).map { (try? Proof.parseSteps($0)) ?? [] }
        return shoot(o, parts)
    }

    /// `--proof-run SPEC`: reads and deletes SPEC, runs it, and prints the
    /// results. Told to stop (SIGTERM, SIGINT, SIGHUP) or orphaned, it kills
    /// what it started and exits. Returns the exit status.
    public static func helperMain(specPath: String, tidy: @escaping (Data) -> String) -> Int32 {
        let data = FileManager.default.contents(atPath: specPath) ?? Data()
        try? FileManager.default.removeItem(atPath: specPath)
        guard case .object(let spec)? = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            FileHandle.standardError.write(Data("cortlandd --proof-run: can't read \(specPath)\n".utf8))
            return 2
        }
        watchForStop()
        let results = runSpec(spec, tidy: tidy)
        let out = JSONValue.object(["results": .array(results.map { .object(Proof.ranToJSON($0)) })])
        if let json = try? JSONEncoder().encode(out) {
            FileHandle.standardOutput.write(json)
            FileHandle.standardOutput.write(Data("\n".utf8))
        }
        return 0
    }

    /// `--proof-wait URL SECONDS`: exits 0 once URL answers, printing its
    /// status; 1 with the last error when it doesn't in time (SECONDS 0: asks once).
    public static func waitMain(url: String, seconds: Int) -> Int32 {
        guard let u = URL(string: url) else { return 2 }
        watchForStop()
        let got = waitFor(u, timeout: Double(max(0, seconds)))
        if let s = got.status {
            print(s)
            return 0
        }
        print(got.error)
        return 1
    }

    nonisolated(unsafe) private static var stopSources: [DispatchSourceSignal] = []

    private static func watchForStop() {
        let parent = getppid()
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler {
                Registry.shared.killAll()
                _exit(1)
            }
            source.resume()
            stopSources.append(source)
        }
        // cortlandd went away: nobody waits for the results.
        Thread.detachNewThread {
            while true {
                Thread.sleep(forTimeInterval: 1)
                if getppid() != parent {
                    Registry.shared.killAll()
                    _exit(1)
                }
            }
        }
    }
}
