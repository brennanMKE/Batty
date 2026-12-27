// GatewayAgentPlistTests.swift

import BattyXPCCore
import Foundation
import Testing

/// The BattyGateway LaunchAgent plists against `ServiceNames` (#0827, #0838),
/// the four-string rule `HostAgentPlistTests` checks for the host.
nonisolated struct GatewayAgentPlistTests {
    private static let configuration = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Configuration", directoryHint: .isDirectory)

    private static func plist(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: configuration.appending(path: name, directoryHint: .notDirectory))
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test(arguments: ServiceNames.Variant.allCases)
    func gatewayPlistMatchesServiceNames(variant: ServiceNames.Variant) throws {
        let plist = try Self.plist(ServiceNames.gatewayAgentPlistName(for: variant))
        #expect(plist["Label"] as? String == ServiceNames.gatewayLabel(for: variant))
        let machServices = try #require(plist["MachServices"] as? [String: Any])
        #expect(Array(machServices.keys) == [ServiceNames.gatewayMachService(for: variant)])
        #expect(plist["BundleProgram"] as? String == ServiceNames.gatewayBundleProgram)
    }

    @Test(arguments: ServiceNames.Variant.allCases)
    func gatewayPlistHasNoKeepAliveOrRunAtLoad(variant: ServiceNames.Variant) throws {
        let plist = try Self.plist(ServiceNames.gatewayAgentPlistName(for: variant))
        #expect(plist["KeepAlive"] == nil)
        #expect(plist["RunAtLoad"] == nil)
    }

    @Test(arguments: ServiceNames.Variant.allCases)
    func gatewayPlistIsInteractive(variant: ServiceNames.Variant) throws {
        let plist = try Self.plist(ServiceNames.gatewayAgentPlistName(for: variant))
        #expect(plist["ProcessType"] as? String == "Interactive")
    }

    /// `GatewayService.idleGrace` outlasts launchd's default of 10 s.
    @Test(arguments: ServiceNames.Variant.allCases)
    func gatewayPlistSetsNoThrottleInterval(variant: ServiceNames.Variant) throws {
        let plist = try Self.plist(ServiceNames.gatewayAgentPlistName(for: variant))
        #expect(plist["ThrottleInterval"] == nil)
    }

    @Test func prodAndBetaGatewayPlistsDoNotShareALabelOrMachServicesKey() throws {
        let prod = try Self.plist(ServiceNames.gatewayAgentPlistName(for: .prod))
        let beta = try Self.plist(ServiceNames.gatewayAgentPlistName(for: .beta))
        let prodLabel = try #require(prod["Label"] as? String)
        let betaLabel = try #require(beta["Label"] as? String)
        #expect(prodLabel != betaLabel)
        let prodKeys = Set(try #require(prod["MachServices"] as? [String: Any]).keys)
        let betaKeys = Set(try #require(beta["MachServices"] as? [String: Any]).keys)
        #expect(prodKeys.isDisjoint(with: betaKeys))
    }

    @Test func embedGatewayPhaseListsBothGatewayPlists() throws {
        let pbxproj = Self.configuration.deletingLastPathComponent()
            .appending(path: "Batty.xcodeproj/project.pbxproj", directoryHint: .notDirectory)
        let text = try String(contentsOf: pbxproj, encoding: .utf8)
        for variant in ServiceNames.Variant.allCases {
            #expect(text.contains("Configuration/\(ServiceNames.gatewayAgentPlistName(for: variant))"))
        }
    }
}

nonisolated struct GatewayServiceNamesTests {
    @Test func gatewayNamesDifferPerVariant() {
        #expect(ServiceNames.gatewayMachService(for: .beta) == "co.sstools.Batty.beta.gateway.xpc")
        #expect(ServiceNames.gatewayMachService(for: .prod) == "co.sstools.Batty.gateway.xpc")
        #expect(ServiceNames.gatewayAgentPlistName(for: .beta) == "co.sstools.Batty.beta.gateway.plist")
        #expect(ServiceNames.gatewayBundleProgram == "Contents/Resources/bin/BattyGateway")
    }

    @Test func gatewayNamesNeverCollideWithBrokerOrHost() {
        for variant in ServiceNames.Variant.allCases {
            let gateway = ServiceNames.gatewayMachService(for: variant)
            #expect(gateway != ServiceNames.broker(for: variant))
            #expect(gateway != ServiceNames.hostMachService(for: variant))
            let plist = ServiceNames.gatewayAgentPlistName(for: variant)
            #expect(plist != ServiceNames.agentPlistName(for: variant))
            #expect(plist != ServiceNames.hostAgentPlistName(for: variant))
        }
    }
}
