// swift-tools-version: 6.2

import PackageDescription

// Built only by tools/remote-loop-belfry.sh, which puts Belfry's sources beside it.
let package = Package(
    name: "remote-loop-holder",
    platforms: [.macOS(.v15)],
    dependencies: [.package(name: "Belfry", path: "../src")],
    targets: [
        .executableTarget(
            name: "remote-loop-holder",
            dependencies: [.product(name: "BelfryClient", package: "Belfry"), .product(name: "BelfryIdentity", package: "Belfry"), .product(name: "BelfryProtocol", package: "Belfry")],
            path: ".", sources: ["main.swift"]),
    ]
)
