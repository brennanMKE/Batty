// RemoteServerDetailsTextTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct RemoteServerDetailsTextTests {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static func details(os: ServerOS? = .macOS, capabilities: [String]? = nil) -> GatewayServerDetails {
        GatewayServerDetails(
            serverVersion: "0.9.0",
            platform: os.map { ServerPlatform(os: $0, osVersion: "26.1.0", architecture: "arm64", hostName: "cameron") },
            capabilities: capabilities, learnedAt: date
        )
    }

    @Test func macOSTitleAndLines() {
        let details = Self.details(capabilities: ["host/1", "logs/1+macos"])
        #expect(RemoteServerDetailsText.title(shortName: "cameron", details: details) == "cameron · macOS")
        #expect(RemoteServerDetailsText.platformLine(details) == "macOS 26.1.0, arm64")
        #expect(RemoteServerDetailsText.servicesLine(details) == "Belfry 0.9.0 · host/1, logs/1+macos")
    }

    @Test func linuxIsShownAsLinux() {
        let details = GatewayServerDetails(
            serverVersion: "0.9.0", platform: ServerPlatform(os: .linux, osVersion: "6.8.0", architecture: "x86_64", hostName: "box"),
            capabilities: ["logs/1+journald"], learnedAt: Self.date
        )
        #expect(RemoteServerDetailsText.title(shortName: "box", details: details) == "box · Linux")
        #expect(RemoteServerDetailsText.platformLine(details) == "Linux 6.8.0, x86_64")
        #expect(RemoteServerDetailsText.servicesLine(details) == "Belfry 0.9.0 · logs/1+journald")
    }

    @Test func unknownOSIsShownVerbatim() {
        let details = Self.details(os: .other("FreeBSD"))
        #expect(RemoteServerDetailsText.title(shortName: "bsd", details: details) == "bsd · FreeBSD")
        #expect(RemoteServerDetailsText.platformLine(details) == "FreeBSD 26.1.0, arm64")
        let empty = Self.details(os: .other(""))
        #expect(RemoteServerDetailsText.title(shortName: "bsd", details: empty) == "bsd")
        #expect(RemoteServerDetailsText.platformLine(empty) == nil)
    }

    @Test func noPlatformShowsShortNameOnly() {
        let details = Self.details(os: nil)
        #expect(RemoteServerDetailsText.title(shortName: "cameron", details: details) == "cameron")
        #expect(RemoteServerDetailsText.platformLine(details) == nil)
        #expect(RemoteServerDetailsText.servicesLine(details) == "Belfry 0.9.0 · terminals only")
    }

    @Test func neverLearnedShowsNothing() {
        #expect(RemoteServerDetailsText.title(shortName: "cameron", details: nil) == "cameron")
        #expect(RemoteServerDetailsText.platformLine(nil) == nil)
        #expect(RemoteServerDetailsText.servicesLine(nil) == nil)
    }

    @Test func noCapabilitiesSaysTerminalsOnly() {
        #expect(RemoteServerDetailsText.servicesLine(Self.details(capabilities: nil)) == "Belfry 0.9.0 · terminals only")
        #expect(RemoteServerDetailsText.servicesLine(Self.details(capabilities: [])) == "Belfry 0.9.0 · terminals only")
    }

    @Test func featureOnlyCapabilitiesReadTerminalsOnly() {
        #expect(RemoteServerDetailsText.servicesLine(Self.details(capabilities: ["stream.ifUncontrolled"])) == "Belfry 0.9.0 · terminals only")
    }

    @Test func unparseableCapabilitiesAreSkippedAndKnownOnesKept() {
        let details = Self.details(capabilities: ["host/1", "HOST/1", "logs/1+macos", "x", "files/0", "host/1"])
        #expect(RemoteServerDetailsText.servicesLine(details) == "Belfry 0.9.0 · host/1, logs/1+macos")
    }
}
