// swift-tools-version: 6.3
import PackageDescription

// Important: Use these settings for every target, including tests.
let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("StrictConcurrency"),
    .defaultIsolation(MainActor.self),
]

let package = Package(
    name: "BattyKit",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "BattyKit",
            targets: ["BattyKit"]
        ),
        .executable(
            name: "batty",
            targets: ["batty"]
        ),
        .executable(
            name: "BattyBroker",
            targets: ["BattyBroker"]
        ),
        .executable(
            name: "BattyHost",
            targets: ["BattyHost"]
        ),
        .executable(
            name: "BattyGateway",
            targets: ["BattyGateway"]
        ),
    ],
    dependencies: [
        .package(
            url: "https://github.com/brennanMKE/libghostty-spm",
            revision: "ea1a575176cf89672a8d90c5cbb50294566d44c1"
        ),
        .package(path: "../../SlidingTabs"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
        .package(
            url: "https://github.com/gonzalezreal/textual.git",
            revision: "5b06b811c0f5313b6b84bbef98c635a630638c38"
        ),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        // Batty ships only with an exact Belfry release (0.x minors may change the wire protocol).
        // GatewayRelay and GatewayDataHub handle `BelfryDeviceRefused`, which needs 0.4.1 or later.
        // BelfryClient brings BelfryPAKE and swift-crypto, which among shipping targets only
        // BattyGatewayCore links. The app and BattyKit link BelfryProtocol only.
        .package(url: "https://github.com/brennanMKE/Belfry", exact: "0.5.0"),
    ],
    targets: [
        // Foundation-only core (plus BattyXPCCore, also Foundation-only)
        // shared by the GUI app and the `batty` CLI. Keeping it free of
        // Sparkle/libghostty/etc. lets the CLI link only these — otherwise the CLI transitively drags in Sparkle and crashes
        // at launch from the app bundle (no rpath to Contents/Frameworks).
        .target(
            name: "BattyCLICore",
            dependencies: ["BattyXPCCore"],
            swiftSettings: swiftSettings
        ),
        // Dependency-free shared XPC contract (protocol trio, JSON-in-Data
        // payloads, service names, exit codes) for the app, the broker
        // agent (#0270), and the `batty` CLI (#0271). Foundation only, no
        // product dependencies — same discipline as BattyCLICore, and for
        // the same reason: the broker sits outside Contents/Frameworks/
        // reach just like the CLI does, so anything it links must not
        // transitively drag in Sparkle/libghostty/etc.
        .target(
            name: "BattyXPCCore",
            swiftSettings: swiftSettings
        ),
        // The JSON request and answer a program in a remote terminal exchanges with the Batty
        // showing it. The `batty` CLI and the app both link it, so BattyXPCCore only: never
        // BattyKit, Belfry or AppKit.
        .target(
            name: "BattyChannelCore",
            dependencies: ["BattyXPCCore"],
            swiftSettings: swiftSettings
        ),
        // #0696 experiment: forkpty + execve in C, so nothing runs in Swift
        // between fork and exec.
        .target(
            name: "PTYShim",
            cSettings: [.define("_DARWIN_UNLIMITED_SELECT")]
        ),
        // #0696 experiment: what the app and a PTY host share. Foundation,
        // PTYShim and the dependency-free BattyXPCCore only, so a bare Mach-O
        // helper can link it.
        .target(
            name: "HostProtocol",
            dependencies: ["PTYShim", "BattyXPCCore"],
            swiftSettings: swiftSettings
        ),
        // #0696 experiment: the PTY host's state, a library so tests can
        // reach it. Dependency-free like the broker, for the same reason.
        .target(
            name: "BattyHostCore",
            dependencies: ["BattyXPCCore", "HostProtocol", "PTYShim"],
            swiftSettings: swiftSettings
        ),
        // The static file server, the port picker and the `tailscale` command, for the app and for
        // `batty server` in a remote terminal (#0992), and the app's `photon`. System frameworks and BattyXPCCore only,
        // because the CLI links it.
        .target(
            name: "BattyServe",
            dependencies: ["BattyXPCCore"],
            swiftSettings: swiftSettings
        ),
        // The app/BattyGateway wire types (#0827). Foundation and the dependency-free
        // BelfryProtocol only, so the app links it without any Belfry identity or client code.
        .target(
            name: "GatewayProtocol",
            dependencies: [
                .product(name: "BelfryProtocol", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // BattyGateway's logic, a library so tests can reach it. Dependency-free
        // like BattyHost (never BattyKit); the only target holding Belfry's
        // device key and client.
        .target(
            name: "BattyGatewayCore",
            dependencies: [
                "GatewayProtocol",
                "BattyXPCCore",
                "HostProtocol",
                .product(name: "BelfryIdentity", package: "Belfry"),
                .product(name: "BelfryClient", package: "Belfry"),
                .product(name: "BelfryProtocol", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // The app's system-facing support: the agent registrations, the process
        // inspection and stopping, the ports and the user data folders. Used by
        // BattyKit, which re-exports it (ModuleReexports.swift).
        .target(
            name: "BattySystemSupport",
            dependencies: [
                "BattyXPCCore",
                "BattyServe",
                .product(name: "BelfryProtocol", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // Pane-side model types: alerts, typed input and what a refused paste says. Nothing
        // here knows a view or libghostty.
        .target(
            name: "BattyPaneModel",
            dependencies: [
                "BattySystemSupport",
                "HostProtocol",
            ],
            swiftSettings: swiftSettings
        ),
        // The PTY host's terminal side: the client to the helper, its launch and its quit.
        // Libghostty stays out of it (BattyKit's HostTerminalBridge+Surface.swift holds it).
        .target(
            name: "BattyHostTerminals",
            dependencies: [
                "BattyCLICore",
                "BattyXPCCore",
                "BattyServe",
                "BattySystemSupport",
                "BattyPaneModel",
                "HostProtocol",
                "PTYShim",
            ],
            swiftSettings: swiftSettings
        ),
        .target(
            name: "BattyKit",
            dependencies: [
                "BattyCLICore",
                "BattyChannelCore",
                "BattySystemSupport",
                "BattyPaneModel",
                "BattyHostTerminals",
                "GatewayProtocol",
                "BattyServe",
                "BattyXPCCore",
                "HostProtocol",
                .product(name: "GhosttyKit", package: "libghostty-spm"),
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
                .product(name: "GhosttyTheme", package: "libghostty-spm"),
                .product(name: "SlidingTabs", package: "SlidingTabs"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "Textual", package: "textual"),
                .product(name: "BelfryProtocol", package: "Belfry"),
            ],
            resources: [
                .process("Resources"),
                .copy("Help"),
            ],
            swiftSettings: swiftSettings
        ),
        .executableTarget(
            name: "batty",
            dependencies: [
                "BattyCLICore",
                "BattyChannelCore",
                "BattyServe",
                "BattyXPCCore",
                "PTYShim",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: swiftSettings
        ),
        // The broker launch agent (#0270). Same dependency-free discipline
        // as `batty`, and for the same reason: it sits outside
        // Contents/Frameworks/ reach, so it links only BattyXPCCore.
        .executableTarget(
            name: "BattyBroker",
            dependencies: [
                "BattyXPCCore",
            ],
            swiftSettings: swiftSettings
        ),
        // #0696 experiment: the LaunchAgent that owns Terminal Sessions'
        // PTYs. Embedded by the "Embed Host" phase, Beta only.
        .executableTarget(
            name: "BattyHost",
            dependencies: ["BattyHostCore", "BattyXPCCore", "HostProtocol"],
            swiftSettings: swiftSettings
        ),
        // #0827: the Remote Terminals LaunchAgent, the only process holding
        // this Mac's Belfry device key. Embedded by "Embed Gateway", Beta only.
        .executableTarget(
            name: "BattyGateway",
            dependencies: ["BattyGatewayCore", "GatewayProtocol", "BattyXPCCore", "HostProtocol"],
            swiftSettings: swiftSettings
        ),
        // No code of its own: `swift build --target EmbeddedPrograms` builds the four programs that
        // Batty.app embeds in one run. The "Embed CLI" phase uses it.
        .target(
            name: "EmbeddedPrograms",
            dependencies: ["batty", "BattyBroker", "BattyHost", "BattyGateway"],
            swiftSettings: swiftSettings
        ),
        // Renders website/docs/snippets/ (tools/build-agent-snippets.sh).
        .executableTarget(
            name: "BattyAgentSnippets",
            dependencies: ["BattyCLICore"],
            swiftSettings: swiftSettings
        ),
        // Renders the public Claude Code marketplace repo (tools/build-agent-downloads.py).
        .executableTarget(
            name: "BattyAgentPackages",
            dependencies: ["BattyCLICore"],
            swiftSettings: swiftSettings
        ),
        // Registers an XCTest observer that runs libghostty's global init at test-bundle start,
        // gives the test process a private pasteboard in place of the user's clipboard,
        // gives it a temporary folder of its own, refuses to start the user's programs, and keeps XCTest from opening the user's address book.
        // Every test target needs it; BattyTestSupport holds the Swift half and brings it along.
        .target(
            name: "BattyTestBootstrap",
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("XCTest")]
        ),
        // Test helpers that need no module of Batty, for all test targets: `TestSupport.swift` in
        // each of them exports it to the target's other files. It also defines the C functions that BattyTestBootstrap asks
        // before a program starts or the pasteboard is used; no other target may define them.
        .target(
            name: "BattyTestSupport",
            dependencies: ["BattyTestBootstrap"],
            path: "Tests/BattyTestSupport",
            swiftSettings: swiftSettings
        ),
        // The helpers themselves, and the audits that read source files.
        .testTarget(
            name: "BattyTestSupportTests",
            dependencies: ["BattyTestSupport", "BattyTestBootstrap"],
            swiftSettings: swiftSettings
        ),
        // A test target links only the modules it tests, so a change in one of them builds little.
        .testTarget(
            name: "BattyXPCCoreTests",
            dependencies: ["BattyXPCCore", "BattyTestSupport", "BattyTestBootstrap"],
            swiftSettings: swiftSettings
        ),
        // Fixtures of BattyCLICore, BattyChannelCore and BattyXPCCore that several test targets use.
        .target(
            name: "BattyCLITestSupport",
            dependencies: ["BattyCLICore", "BattyChannelCore", "BattyXPCCore", "BattyTestSupport", "BattyTestBootstrap"],
            path: "Tests/BattyCLITestSupport",
            swiftSettings: swiftSettings
        ),
        // BattyCLICore and BattyChannelCore, which both build only on BattyXPCCore.
        .testTarget(
            name: "BattyCLICoreTests",
            dependencies: [
                "BattyCLICore", "BattyChannelCore", "BattyXPCCore", "BattyCLITestSupport", "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // PTYShim, HostProtocol and BattyHostCore.
        .testTarget(
            name: "BattyHostTests",
            dependencies: ["BattyHostCore", "HostProtocol", "PTYShim", "BattyTestSupport", "BattyTestBootstrap"],
            swiftSettings: swiftSettings
        ),
        // Fixtures of BattyGatewayCore that the targets below and those of BattyKit use.
        .target(
            name: "BattyGatewayTestSupport",
            dependencies: [
                "GatewayProtocol", "BattyGatewayCore", "BattyXPCCore", "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
                .product(name: "BelfryIdentity", package: "Belfry"),
                .product(name: "BelfryClient", package: "Belfry"),
            ],
            path: "Tests/BattyGatewayTestSupport",
            swiftSettings: swiftSettings
        ),
        // GatewayProtocol and BattyGatewayCore.
        .testTarget(
            name: "BattyGatewayTests",
            dependencies: [
                "GatewayProtocol", "BattyGatewayCore", "BattyXPCCore", "BattyGatewayTestSupport", "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
                .product(name: "BelfryIdentity", package: "Belfry"),
                .product(name: "BelfryClient", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // Fixtures that use the batty program itself. Only for test targets that link `batty`.
        .target(
            name: "BattyCommandsTestSupport",
            dependencies: [
                "batty", "BattyCLICore", "BattyChannelCore", "BattyXPCCore", "BattyCLITestSupport", "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Tests/BattyCommandsTestSupport",
            swiftSettings: swiftSettings
        ),
        // The batty program and its MCP server.
        .testTarget(
            name: "BattyCommandsTests",
            dependencies: [
                "batty", "BattyCLICore", "BattyChannelCore", "BattyXPCCore", "HostProtocol", "BattyCLITestSupport", "BattyCommandsTestSupport",
                "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: swiftSettings
        ),
        // The batty program in a remote terminal.
        .testTarget(
            name: "BattyRemoteCommandsTests",
            dependencies: [
                "batty", "BattyCLICore", "BattyChannelCore", "BattyServe", "BattyXPCCore", "PTYShim", "BattyCLITestSupport",
                "BattyCommandsTestSupport", "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: swiftSettings
        ),
        // Test fixtures that need no module of BattyKit: what the BattyHostTerminals, BattyPaneModel and
        // BattySystemSupport tests share. BattyKitTestSupport and the other targets import it too.
        .target(
            name: "BattyHostTestSupport",
            dependencies: [
                "BattyCLICore", "BattyHostCore", "BattyHostTerminals", "BattyPaneModel", "BattyServe",
                "BattySystemSupport", "BattyXPCCore", "HostProtocol", "PTYShim", "BattyTestSupport", "BattyTestBootstrap",
            ],
            path: "Tests/BattyHostTestSupport",
            swiftSettings: swiftSettings
        ),
        // The tests of BattyHostTerminals, BattyPaneModel and BattySystemSupport. Never BattyKit.
        .testTarget(
            name: "BattyHostTerminalTests",
            dependencies: [
                "BattyHostTerminals", "BattyPaneModel", "BattySystemSupport", "BattyHostCore", "BattyHostTestSupport",
                "BattyServe", "BattyXPCCore", "BattyCLICore", "HostProtocol", "PTYShim", "BattyTestSupport", "BattyTestBootstrap",
            ],
            resources: [
                .copy("Fixtures"),
            ],
            swiftSettings: swiftSettings
        ),
        // Fixtures that need BattyKit and that several of the test targets below use. It also defines the C functions
        // that BattyKit asks before it shows an alert and that BattyTestBootstrap calls to start libghostty; no other
        // target may define them. Every edit here builds all those targets again. Never `batty`: only a test target can link a program.
        .target(
            name: "BattyKitTestSupport",
            dependencies: [
                "BattyGatewayTestSupport", "BattyHostTestSupport",
                "BattyKit", "BattyChannelCore", "BattyCLICore", "BattyGatewayCore", "BattyHostCore", "BattyServe", "BattyXPCCore",
                "GatewayProtocol", "HostProtocol", "PTYShim", "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
                .product(name: "BelfryIdentity", package: "Belfry"),
                .product(name: "BelfryClient", package: "Belfry"),
                .product(name: "BelfryServer", package: "Belfry"),
                .product(name: "BelfryShell", package: "Belfry"),
            ],
            path: "Tests/BattyKitTestSupport",
            resources: [
                .copy("Fixtures"),
            ],
            swiftSettings: swiftSettings
        ),
        // Runs of a Project, the saved layout and Tabs that come back from a server.
        .testTarget(
            name: "BattyProjectRunTests",
            dependencies: [
                "BattyGatewayTestSupport", "BattyHostTestSupport",
                "BattyKit", "BattyKitTestSupport", "BattyChannelCore", "BattyXPCCore", "GatewayProtocol", "HostProtocol",
                "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
                .product(name: "BelfryIdentity", package: "Belfry"),
                .product(name: "BelfryServer", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // Status views, the Bell Feed and alerts.
        .testTarget(
            name: "BattyStatusViewTests",
            dependencies: [
                "BattyHostTestSupport",
                "BattyKit", "BattyKitTestSupport", "BattyServe", "BattyXPCCore", "GatewayProtocol", "HostProtocol",
                "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
                // `TerminalModes` only; no test starts a shell with it.
                .product(name: "BelfryShell", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // Remote terminals: the bridge, their Tabs and the lists.
        .testTarget(
            name: "BattyRemoteTerminalTests",
            dependencies: [
                "BattyCLITestSupport", "BattyGatewayTestSupport", "BattyHostTestSupport",
                "BattyKit", "BattyKitTestSupport", "batty", "BattyChannelCore", "BattyCLICore", "BattyGatewayCore", "BattyServe",
                "BattyXPCCore", "GatewayProtocol", "HostProtocol", "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
                .product(name: "BelfryIdentity", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // Servers of remote terminals, their data, and the gateway end to end.
        .testTarget(
            name: "BattyRemoteServerTests",
            dependencies: [
                "BattyCLITestSupport", "BattyGatewayTestSupport", "BattyHostTestSupport",
                "BattyKit", "BattyKitTestSupport", "batty", "BattyChannelCore", "BattyCLICore", "BattyGatewayCore",
                "BattyXPCCore", "GatewayProtocol", "HostProtocol", "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
                .product(name: "BelfryIdentity", package: "Belfry"),
                .product(name: "BelfryClient", package: "Belfry"),
                .product(name: "BelfryServer", package: "Belfry"),
                // `TerminalModes` only; no test starts a shell with it.
                .product(name: "BelfryShell", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // What `batty`, the MCP server and agents ask of the app.
        .testTarget(
            name: "BattyAgentAccessTests",
            dependencies: [
                "BattyCLITestSupport", "BattyCommandsTestSupport", "BattyHostTestSupport",
                "BattyKit", "BattyKitTestSupport", "batty", "BattyChannelCore", "BattyCLICore", "BattyServe", "BattyXPCCore",
                "GatewayProtocol", "HostProtocol", "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "BelfryProtocol", package: "Belfry"),
                .product(name: "BelfryIdentity", package: "Belfry"),
                .product(name: "BelfryServer", package: "Belfry"),
                // `TerminalModes` only; no test starts a shell with it.
                .product(name: "BelfryShell", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // Projects and their screens.
        .testTarget(
            name: "BattyProjectTests",
            dependencies: [
                "BattyHostTestSupport",
                "BattyKit", "BattyKitTestSupport", "BattyChannelCore", "BattyXPCCore", "GatewayProtocol", "HostProtocol",
                "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
                .product(name: "BelfryIdentity", package: "Belfry"),
                .product(name: "BelfryServer", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // Windows' content: Sessions, Tabs, Panes and the store.
        .testTarget(
            name: "BattyWorkspaceTests",
            dependencies: [
                "BattyHostTestSupport",
                "BattyKit", "BattyKitTestSupport", "BattyChannelCore", "BattyXPCCore", "GatewayProtocol", "HostProtocol",
                "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // Themes, controls, pictures, Backgrounds, names of Sessions and Settings.
        .testTarget(
            name: "BattyAppearanceTests",
            dependencies: [
                "BattyCLITestSupport", "BattyHostTestSupport",
                "BattyKit", "BattyKitTestSupport", "batty", "BattyChannelCore", "BattyXPCCore", "GatewayProtocol",
                "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
        // Panes, terminals of the host, servers and what the system offers. It has the Fixtures folder.
        .testTarget(
            name: "BattyFoundationTests",
            dependencies: [
                "BattyHostTestSupport",
                "BattyKit", "BattyKitTestSupport", "BattyHostCore", "BattyServe", "BattyXPCCore", "GatewayProtocol",
                "HostProtocol", "PTYShim", "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "BelfryProtocol", package: "Belfry"),
            ],
            resources: [
                .copy("Fixtures"),
            ],
            swiftSettings: swiftSettings
        ),
        // Everything that needs BattyKit itself, and tests that share a fixture with those.
        .testTarget(
            name: "BattyKitTests",
            dependencies: [
                "BattyCLITestSupport", "BattyHostTestSupport",
                "BattyKit", "BattyKitTestSupport", "batty", "BattyChannelCore", "BattyCLICore", "BattyXPCCore",
                "GatewayProtocol", "BattyTestSupport", "BattyTestBootstrap",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "BelfryProtocol", package: "Belfry"),
            ],
            swiftSettings: swiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
