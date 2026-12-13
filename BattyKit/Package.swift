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
            revision: "3308448ba4bd01eb0227f28b8b449197bf000d96"
        ),
        .package(path: "../../SlidingTabs"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
        .package(
            url: "https://github.com/gonzalezreal/textual.git",
            revision: "5b06b811c0f5313b6b84bbef98c635a630638c38"
        ),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        // Belfry pin: logs/1 and the logs permission (#0884); close codes and grant reconnects (#0900, Belfry 0072 and 0074); symlink-safe protected-path walk (#0904, Belfry 0075); limit refusal reasons and the case-insensitive protected-folder check (#0886, Belfry 0076 and 0077); ifUncontrolled stream attach, its capability, `controlledBy` and the status key hash (#0912, Belfry 0078, 0079, 0081 and 0082); the pid start time (#0880, Belfry 0083); the `until` bound on logs/1 show and its `logs.showUntil` capability (#0906, Belfry 0085); replay truncation on reattach, `since` and the `replayPosition` frame (#0846, Belfry 0086); geometry before the replay and its `stream.geometryFirst` capability, with the `refusal` frame (#0845, Belfry 0087 and 0089); host/1 thermal sensors (#0934, Belfry 0091), the git/1 rescan request (#0933, Belfry 0090) and the process working directory (#0935, Belfry 0092); PIN pairing, `BelfryPINPairing` and `pairing.pin`, with the code comparison removed (#0936, Belfry 0099, 0101 and 0102); a TLS or network failure before the certificate is sent is thrown as itself, not as notOpen (#0938, Belfry 0101 fix 24716c1); BelfryClient is Apple-only (Belfry 0103/0104); a trimmed replay is cut after the string payload it lands in (#0940, Belfry 0108 642e03a); terminal client names and tags (#0942, Belfry 0109 7382f7c); pairing security fixes (device-name rule, https-only client, device key file checks) and terminal descriptions / lastControlledAt (#0951, Belfry 0110, 0111, 0113 and 0120-0128, 0c2f399). BelfryClient now brings BelfryPAKE and swift-crypto, which only BattyGatewayCore links. The app and BattyKit link BelfryProtocol only.
        .package(url: "https://github.com/brennanMKE/Belfry", revision: "0c2f3995fa60840a209e08b0c1c9d274103f19b4"),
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
        // #0696 experiment: forkpty + execve in C, so nothing runs in Swift
        // between fork and exec.
        .target(
            name: "PTYShim"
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
        .target(
            name: "BattyKit",
            dependencies: [
                "BattyCLICore",
                "GatewayProtocol",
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
                "BattyXPCCore",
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
        // Registers an XCTest observer that runs libghostty's global init at test-bundle start.
        // Only BattyKitTests depends on it.
        .target(
            name: "BattyTestBootstrap",
            linkerSettings: [.linkedFramework("XCTest")]
        ),
        .testTarget(
            name: "BattyKitTests",
            dependencies: [
                "BattyKit", "batty", "BattyHostCore", "HostProtocol", "PTYShim", "BattyTestBootstrap",
                "BattyGatewayCore", "GatewayProtocol",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "BelfryProtocol", package: "Belfry"),
                .product(name: "BelfryIdentity", package: "Belfry"),
                .product(name: "BelfryClient", package: "Belfry"),
                .product(name: "BelfryServer", package: "Belfry"),
            ],
            resources: [
                .copy("Fixtures"),
            ],
            swiftSettings: swiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
