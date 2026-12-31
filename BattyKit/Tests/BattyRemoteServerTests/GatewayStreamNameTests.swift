// GatewayStreamNameTests.swift

@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct GatewayStreamNameTests {
    @Test func oneNameForEachTerminalAndApp() {
        let names = ["batty", "batty-beta"].flatMap { client in ["t1", "t2"].map { GatewayStreamName.of(terminalID: $0, client: client) } }
        #expect(Set(names).count == 4)
        // Fixed for good: an app and a helper of two versions have to agree, and a relaunch too.
        #expect(names[0].uuidString.lowercased() == "b114ce89-2872-8be2-be9a-63b8c21cd206")
        // The gateway's default, and what the app calls itself.
        #expect(ServiceNames.Variant.allCases.map(\.cliCommandName) == ServiceNames.Variant.allCases.map(BelfryTerminalTags.clientName(for:)))
    }

    @Test func theNameIsAUUIDBelfryTakes() {
        for id in ["t1", "", "\u{1F600}", UUID().uuidString] {
            let name = GatewayStreamName.of(terminalID: id, client: "batty")
            let sent = ControllerStreamName.of(name)
            #expect(ControllerStreamName.parse(sent) == sent)
            #expect(name.uuidString.dropFirst(14).first == "8")
        }
    }
}
