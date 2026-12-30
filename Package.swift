// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Cortland",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "Cortland", targets: ["Cortland"]),
        .executable(name: "cortland-ctl", targets: ["CortlandCtl"]),
        .executable(name: "cortland-agent-status", targets: ["CortlandAgentStatus"]),
        .executable(name: "cortland-telemetry", targets: ["CortlandTelemetry"]),
        .executable(name: "cortlandd", targets: ["cortlandd"]),
        .executable(name: "cortland-api", targets: ["cortland-api"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.13.0"),
        .package(url: "https://github.com/LebJe/TOMLKit", from: "0.5.0"),
        // Tree-sitter grammar-accurate syntax highlighting (replacing the regex
        // highlighter, starting with Swift). The grammar's `with-generated-files`
        // branch ships the generated parser.c so SwiftPM can build it.
        .package(url: "https://github.com/ChimeHQ/SwiftTreeSitter", from: "0.9.0"),
        // Pinned to the current `with-generated-files` HEAD for reproducible
        // builds (the branch ships the generated parser.c). Bump deliberately.
        .package(url: "https://github.com/alex-pinkus/tree-sitter-swift", revision: "31d17fe7e818a2048c808b5c6fdc2dc792f4f5b5"),
        // Go, Rust, and TypeScript link cleanly — their manifests list scanner.c
        // unconditionally (Go has none). JS/JSX/TS/TSX are all highlighted via
        // the TSX grammar (a superset), so tree-sitter-javascript isn't needed.
        .package(url: "https://github.com/tree-sitter/tree-sitter-go", from: "0.25.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-rust", from: "0.24.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-typescript", from: "0.23.2"),
        // Pinned to the current `split_parser` HEAD for reproducible builds.
        .package(url: "https://github.com/tree-sitter-grammars/tree-sitter-markdown", revision: "c3570720f7f7bbad22fe96603f106276618e0cf5"),
        // Python's official package compiles only parser.c (its manifest drops
        // scanner.c via a CWD-relative check). We depend on it for the large
        // parser.c (no repo bloat) and supply the small external scanner via the
        // local `TreeSitterPythonScanner` C target below.
        .package(url: "https://github.com/tree-sitter/tree-sitter-python", from: "0.25.0"),
        // In-app updates. Sparkle ships an XCFramework through SwiftPM, so
        // build-app.sh embeds Sparkle.framework into Contents/Frameworks and
        // repoints the binary's load command at @rpath.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.4"),
    ],
    targets: [
        .target(
            name: "CortlandCore",
            // GhostText reads SwiftTerm's cells, for the window's pane reads and cortlandd's.
            // Verify reads verify.toml, for the window's checks and cortlandd's.
            dependencies: ["SwiftTerm", "TOMLKit", "CortlandDaemonProtocol", "CortlandProof", "SandboxCheck"],
            path: "Sources/CortlandCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        // Asks macOS what a sandboxed process may do (SandboxAgy, Sandbox.ProxyAccess).
        .target(name: "SandboxCheck", path: "Sources/SandboxCheck"),
        // Proof cards (cortland-linux src/proof.h): what agents send with
        // cortland-ctl proof, how it is judged, and the card's verdict. Pure,
        // so cortland-ctl, cortlandd and the window share one copy.
        .target(
            name: "CortlandProof",
            dependencies: ["CortlandDaemonProtocol"],
            path: "Sources/CortlandProof",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "CortlandTelemetryCore",
            path: "Sources/CortlandTelemetryCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The agents' own conversation logs: Session Recall reads them in the
        // window, cortlandd for a queue's new lead.
        .target(
            name: "CortlandSessionLog",
            dependencies: ["CortlandCore", "CortlandTelemetryCore"],
            path: "Sources/CortlandSessionLog",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        // Supplies tree-sitter-python's external (indentation) scanner, which the
        // grammar's own SwiftPM manifest fails to compile when consumed as a
        // dependency. Just the ~15KB scanner.c + the matching tree_sitter headers
        // (vendored from v0.25.0); the multi-MB parser.c still comes from the
        // package, so this adds no meaningful repo weight.
        .target(
            name: "TreeSitterPythonScanner",
            path: "Sources/TreeSitterPythonScanner",
            sources: ["scanner.c"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("include"),
                // Vendored upstream code: keep it byte-for-byte, mute its 64-to-32 warnings.
                .unsafeFlags(["-Wno-shorten-64-to-32"]),
            ]
        ),
        .executableTarget(
            name: "Cortland",
            dependencies: [
                "SwiftTerm",
                "TOMLKit",
                "CortlandCore",
                "CortlandSessionLog",
                "CortlandTelemetryCore",
                // The app parses what the CLI helpers send, so it shares their
                // wire definitions (AgentStatusReport) rather than keeping a
                // second copy of the protocol version in sync by hand.
                "CortlandIPCCore",
                // Panes that run in cortlandd (DaemonPty).
                "CortlandDaemonProtocol",
                "CortlandProof",
                .product(name: "SwiftTreeSitter", package: "SwiftTreeSitter"),
                .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
                .product(name: "TreeSitterGo", package: "tree-sitter-go"),
                .product(name: "TreeSitterRust", package: "tree-sitter-rust"),
                // One product carries both TreeSitterTypeScript and TreeSitterTSX.
                .product(name: "TreeSitterTypeScript", package: "tree-sitter-typescript"),
                // Block-level Markdown (headings, fenced code, lists, links).
                .product(name: "TreeSitterMarkdown", package: "tree-sitter-markdown"),
                // Python: parser.c from the package, external scanner from the
                // local C target (works around the package's dropped scanner.c).
                .product(name: "TreeSitterPython", package: "tree-sitter-python"),
                "TreeSitterPythonScanner",
                // Self-updates from the GitHub Releases appcast.
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/Cortland",
            swiftSettings: [
                // The app is overwhelmingly AppKit main-thread code, so the whole
                // module defaults to the main actor; the genuinely-background
                // types (GitService, WorktreeService, ProcessRunner, IPC value
                // types, …) are marked nonisolated/Sendable individually.
                .defaultIsolation(MainActor.self),
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                // Sparkle links as @rpath/Sparkle.framework/…. SwiftPM's own
                // @loader_path rpath finds it beside the binary in .build, but
                // in the bundle the binary sits in Contents/MacOS and the
                // framework in Contents/Frameworks, so add that hop too.
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path/../Frameworks"])
            ]
        ),
        // Shared Unix-socket client for the CLI helpers (one correct copy of the
        // connect/write/read plumbing instead of four drifting ones).
        .target(
            name: "CortlandIPCCore",
            path: "Sources/CortlandIPCCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "CortlandCtl",
            dependencies: ["CortlandIPCCore", "CortlandDaemonProtocol", "CortlandProof"],
            path: "Sources/cortland-ctl",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "CortlandAgentStatus",
            dependencies: ["CortlandIPCCore", "CortlandProof"],
            path: "Sources/cortland-agent-status",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "CortlandTelemetry",
            dependencies: ["CortlandTelemetryCore", "CortlandIPCCore"],
            path: "Sources/cortland-telemetry",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        // The cortlandd wire protocol (framing and Milestone 1 messages),
        // byte-compatible with cortland-linux's src/daemonprotocol.h.
        .target(
            name: "CortlandDaemonProtocol",
            path: "Sources/CortlandDaemonProtocol",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        // The persistent PTY daemon (Milestone 1 & Step 2a).
        .executableTarget(
            name: "cortlandd",
            dependencies: [
                "CortlandCore",
                "CortlandDaemonProtocol",
                "CortlandIPCCore",
                "CortlandProof",
                "CortlandSessionLog",
                "CortlandTelemetryCore",
                // Draws the screen of a pane no window shows, for pane_read and wait_output.
                "SwiftTerm",
                "TOMLKit",
            ],
            path: "Sources/cortlandd",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        // The control socket over HTTP, on the Mac's Tailscale address only.
        .executableTarget(
            name: "cortland-api",
            dependencies: ["CortlandCore", "CortlandDaemonProtocol"],
            path: "Sources/cortland-api",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "CortlandTests",
            dependencies: ["Cortland", "CortlandCore", "CortlandSessionLog", "CortlandTelemetryCore", "CortlandIPCCore", "CortlandDaemonProtocol", "CortlandProof", "cortlandd", "cortland-api"],
            path: "Tests/CortlandTests"
        ),
    ]
)
