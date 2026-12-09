// GatewayAgentPlistTests.swift

import BattyXPCCore
import Foundation
import Testing

/// The BattyGateway LaunchAgent plist against `ServiceNames` (#0827), the
/// four-string rule `HostAgentPlistTests` checks for the host.
nonisolated struct GatewayAgentPlistTests {
    private static let configuration = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Configuration", directoryHint: .isDirectory)

    private static func plist(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: configuration.appending(path: name, directoryHint: .notDirectory))
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test func betaGatewayPlistMatchesServiceNames() throws {
        let plist = try Self.plist(ServiceNames.gatewayAgentPlistName(for: .beta))
        #expect(plist["Label"] as? String == ServiceNames.gatewayLabel(for: .beta))
        let machServices = try #require(plist["MachServices"] as? [String: Any])
        #expect(Array(machServices.keys) == [ServiceNames.gatewayMachService(for: .beta)])
        #expect(plist["BundleProgram"] as? String == ServiceNames.gatewayBundleProgram)
    }

    @Test func gatewayPlistHasNoKeepAliveOrRunAtLoad() throws {
        let plist = try Self.plist(ServiceNames.gatewayAgentPlistName(for: .beta))
        #expect(plist["KeepAlive"] == nil)
        #expect(plist["RunAtLoad"] == nil)
    }

    @Test func gatewayPlistIsInteractive() throws {
        let plist = try Self.plist(ServiceNames.gatewayAgentPlistName(for: .beta))
        #expect(plist["ProcessType"] as? String == "Interactive")
    }

    @Test func noProdGatewayPlistExists() {
        let path = Self.configuration.appending(path: ServiceNames.gatewayAgentPlistName(for: .prod)).path(percentEncoded: false)
        #expect(!FileManager.default.fileExists(atPath: path))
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
