// HostAgentPlistTests.swift

import BattyXPCCore
import Foundation
import Testing

/// The BattyHost LaunchAgent plist against `ServiceNames` (#0696), the same
/// four-string rule `BrokerAgentPlistTests` checks for the broker.
nonisolated struct HostAgentPlistTests {
    private static let configuration = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Configuration", directoryHint: .isDirectory)

    private static func plist(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: configuration.appending(path: name, directoryHint: .notDirectory))
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test func betaHostPlistMatchesServiceNames() throws {
        let plist = try Self.plist(ServiceNames.hostAgentPlistName(for: .beta))
        #expect(plist["Label"] as? String == ServiceNames.hostLabel(for: .beta))
        let machServices = try #require(plist["MachServices"] as? [String: Any])
        #expect(Array(machServices.keys) == [ServiceNames.hostMachService(for: .beta)])
        #expect(plist["BundleProgram"] as? String == ServiceNames.hostBundleProgram)
    }

    @Test func hostPlistHasNoKeepAliveOrRunAtLoad() throws {
        let plist = try Self.plist(ServiceNames.hostAgentPlistName(for: .beta))
        #expect(plist["KeepAlive"] == nil)
        #expect(plist["RunAtLoad"] == nil)
    }

    @Test func hostPlistIsInteractiveAndAbandonsItsGroup() throws {
        let plist = try Self.plist(ServiceNames.hostAgentPlistName(for: .beta))
        #expect(plist["ProcessType"] as? String == "Interactive")
        #expect(plist["AbandonProcessGroup"] as? Bool == true)
    }

    @Test func noProdHostPlistExists() {
        let path = Self.configuration.appending(path: ServiceNames.hostAgentPlistName(for: .prod)).path(percentEncoded: false)
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}

nonisolated struct HostServiceNamesTests {
    @Test func hostNamesDifferPerVariant() {
        #expect(ServiceNames.hostMachService(for: .beta) == "co.sstools.Batty.beta.host.xpc")
        #expect(ServiceNames.hostMachService(for: .prod) == "co.sstools.Batty.host.xpc")
        #expect(ServiceNames.hostAgentPlistName(for: .beta) == "co.sstools.Batty.beta.host.plist")
    }

    @Test func hostCheckNotificationName() {
        #expect(ServiceNames.hostCheckNotification(for: .beta) == "co.sstools.Batty.beta.host.check")
        #expect(ServiceNames.hostCheckNotification(for: .prod) == "co.sstools.Batty.host.check")
        #expect(ServiceNames.hostCheckNotification(for: .beta) != ServiceNames.hostMachService(for: .beta))
    }

    @Test func hostNamesNeverCollideWithTheBroker() {
        for variant in ServiceNames.Variant.allCases {
            #expect(ServiceNames.hostMachService(for: variant) != ServiceNames.broker(for: variant))
            #expect(ServiceNames.hostAgentPlistName(for: variant) != ServiceNames.agentPlistName(for: variant))
        }
    }

    @Test func prodNeverResolvesBetaHost() {
        let all = Set(ServiceNames.Variant.allCases.map { ServiceNames.hostMachService(for: $0) })
        #expect(all.count == ServiceNames.Variant.allCases.count)
    }
}
