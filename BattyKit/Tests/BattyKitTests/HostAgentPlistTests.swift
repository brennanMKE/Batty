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

    @Test(arguments: ServiceNames.Variant.allCases)
    func hostPlistMatchesServiceNames(variant: ServiceNames.Variant) throws {
        let plist = try Self.plist(ServiceNames.hostAgentPlistName(for: variant))
        #expect(plist["Label"] as? String == ServiceNames.hostLabel(for: variant))
        let machServices = try #require(plist["MachServices"] as? [String: Any])
        #expect(Array(machServices.keys) == [ServiceNames.hostMachService(for: variant)])
        #expect(plist["BundleProgram"] as? String == ServiceNames.hostBundleProgram)
    }

    @Test(arguments: ServiceNames.Variant.allCases)
    func hostPlistHasNoKeepAliveOrRunAtLoad(variant: ServiceNames.Variant) throws {
        let plist = try Self.plist(ServiceNames.hostAgentPlistName(for: variant))
        #expect(plist["KeepAlive"] == nil)
        #expect(plist["RunAtLoad"] == nil)
    }

    @Test(arguments: ServiceNames.Variant.allCases)
    func hostPlistIsInteractiveAndAbandonsItsGroup(variant: ServiceNames.Variant) throws {
        let plist = try Self.plist(ServiceNames.hostAgentPlistName(for: variant))
        #expect(plist["ProcessType"] as? String == "Interactive")
        #expect(plist["AbandonProcessGroup"] as? Bool == true)
    }

    @Test func prodAndBetaHostPlistsDoNotShareALabelOrMachServicesKey() throws {
        let prod = try Self.plist(ServiceNames.hostAgentPlistName(for: .prod))
        let beta = try Self.plist(ServiceNames.hostAgentPlistName(for: .beta))
        let prodLabel = try #require(prod["Label"] as? String)
        let betaLabel = try #require(beta["Label"] as? String)
        #expect(prodLabel != betaLabel)
        let prodKeys = Set(try #require(prod["MachServices"] as? [String: Any]).keys)
        let betaKeys = Set(try #require(beta["MachServices"] as? [String: Any]).keys)
        #expect(prodKeys.isDisjoint(with: betaKeys))
    }

    @Test func embedHostPhaseListsBothHostPlists() throws {
        let pbxproj = Self.configuration.deletingLastPathComponent()
            .appending(path: "Batty.xcodeproj/project.pbxproj", directoryHint: .notDirectory)
        let text = try String(contentsOf: pbxproj, encoding: .utf8)
        for variant in ServiceNames.Variant.allCases {
            #expect(text.contains("Configuration/\(ServiceNames.hostAgentPlistName(for: variant))"))
        }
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

    @Test func hostReadyNotificationName() {
        #expect(ServiceNames.hostReadyNotification(for: .beta) == "co.sstools.Batty.beta.host.ready")
        #expect(ServiceNames.hostReadyNotification(for: .prod) == "co.sstools.Batty.host.ready")
        #expect(ServiceNames.hostReadyNotification(for: .beta) != ServiceNames.hostCheckNotification(for: .beta))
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
