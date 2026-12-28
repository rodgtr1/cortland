import CortlandCore
import CortlandDaemonProtocol
import Darwin

// The proxies of panes limited to listed hosts (`EgressProxy`), and of their
// checks, in cortlandd's event loop.

extension DaemonServer {
    /// Runs `loop` with cortlandd's own until what it returns is called.
    func runProxy(_ loop: EgressLoop) -> () -> Void {
        let fd = loop.descriptor
        proxyLoops[fd] = loop
        watch(fd, EVFILT_READ)
        return { [weak self] in
            guard let self, self.proxyLoops[fd] === loop else { return }
            self.unwatch(fd, EVFILT_READ)
            self.proxyLoops[fd] = nil
        }
    }

    /// Opens the proxy of a session `meta` limits to listed hosts, nil for any
    /// other: at the port its meta has, for one that already runs. Its hosts
    /// come from the meta alone, never from what config.toml says by now.
    func openProxy(_ meta: [String: JSONValue]) throws -> (proxy: PaneProxy, access: Sandbox.ProxyAccess)? {
        guard let hosts = PaneLaunch.SandboxState(meta: meta)?.hosts else { return nil }
        let proxy: EgressProxy, access: Sandbox.ProxyAccess
        do {
            guard let name = meta["sandboxProxyName"]?.stringValue else { throw DaemonError(description: "it has no name") }
            proxy = EgressProxy(hosts: AllowedHosts.parse(hosts).hosts, name: name)
            access = try proxy.start(port: UInt16(clamping: meta["sandboxProxyPort"]?.intValue ?? 0))
        } catch {
            throw DaemonError(description: "the proxy for its allow_hosts couldn't start: \(error)")
        }
        let release = runProxy(proxy.loop)
        return (PaneProxy {
            proxy.stop()
            release()
        }, access)
    }

    /// `PtySpawn.start`, with the proxy the pane needs, whose port `request` gets.
    /// Without it, the pane doesn't start.
    func startProgram(_ request: inout SpawnRequest) throws(DaemonError) -> (child: PtySpawn.Child, proxy: PaneProxy?) {
        var proxy: PaneProxy?
        do {
            // Only a running session's meta has one.
            request.meta?["sandboxProxyPort"] = nil
            if let opened = try openProxy(request.meta ?? [:]) {
                proxy = opened.proxy
                opened.access.setPort(in: &request.args, &request.env)
                request.meta?["sandboxProxyPort"] = .number(Double(opened.access.port))
            }
        } catch {
            throw DaemonError(description: "\(error)")
        }
        do {
            return (try PtySpawn.start(request), proxy)
        } catch {
            proxy?.close()
            throw DaemonError(description: "failed to start PTY: \(describe(error.code))")
        }
    }
}

/// A session's proxy, while it's open.
struct PaneProxy {
    let close: () -> Void
}
