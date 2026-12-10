// RemoteServerDraftTests.swift

@testable import BattyKit
import Foundation
import GatewayProtocol
import Testing

nonisolated struct RemoteServerDraftTests {
    private func address(_ host: String, _ port: String) -> Result<GatewayServerAddress, RemoteServerDraft.DraftError> {
        RemoteServerDraft(host: host, port: port).parsedAddress()
    }

    @Test func parsesHostAndPort() {
        #expect(address("localhost", "7632") == .success(GatewayServerAddress(kind: .manual, host: "localhost", port: 7632)))
        #expect(address(" gordon.tail1234.ts.net ", "7632") == .success(GatewayServerAddress(kind: .manual, host: "gordon.tail1234.ts.net", port: 7632)))
        #expect(address("127.0.0.1", "7622") == .success(GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: 7622)))
    }

    @Test func prefilledKindKeptUntilHostEdited() {
        var draft = RemoteServerDraft(host: "gordon.local", port: "7632", kind: .bonjour, serviceName: "gordon", prefilledHost: "gordon.local")
        #expect(draft.parsedAddress() == .success(GatewayServerAddress(kind: .bonjour, host: "gordon.local", port: 7632, serviceName: "gordon")))
        draft.port = "7000"
        #expect(draft.parsedAddress() == .success(GatewayServerAddress(kind: .bonjour, host: "gordon.local", port: 7000, serviceName: "gordon")))
        draft.host = "gordon.lan"
        #expect(draft.parsedAddress() == .success(GatewayServerAddress(kind: .manual, host: "gordon.lan", port: 7000)))
        let tailnet = RemoteServerDraft(host: "gordon.ts.net", port: "7632", kind: .tailnet, serviceName: nil, prefilledHost: "gordon.ts.net")
        #expect(tailnet.parsedAddress() == .success(GatewayServerAddress(kind: .tailnet, host: "gordon.ts.net", port: 7632)))
    }

    @Test func hostWithPortWins() {
        #expect(address("localhost:7000", "7632") == .success(GatewayServerAddress(kind: .manual, host: "localhost", port: 7000)))
    }

    @Test func bracketedAndBareIPv6() throws {
        let expected = GatewayServerAddress(kind: .manual, host: "::1", port: 7632)
        #expect(address("::1", "7632") == .success(expected))
        #expect(address("[::1]", "7632") == .success(expected))
        #expect(address("[::1]:7632", "") == .success(expected))
        #expect(try address("[::1]", "7632").get().baseURL == URL(string: "https://[::1]:7632"))
    }

    @Test func refusesEmptyHostSpacesAndBadPorts() {
        #expect(address("", "7632") == .failure(.emptyHost))
        #expect(address("my mac", "7632") == .failure(.invalidHost))
        for port in ["0", "70000", "abc", ""] {
            #expect(address("localhost", port) == .failure(.invalidPort), "\(port)")
        }
    }

    @Test func nameFollowsHostUntilEdited() {
        var draft = RemoteServerDraft(port: "7632")
        draft.host = "localhost"
        draft.refreshSuggestedName(localHostName: "Cameron", betaPort: 7632, taken: [])
        #expect(draft.shortName == "cameron-beta")
        draft.host = "gordon.tail1234.ts.net"
        draft.refreshSuggestedName(localHostName: "Cameron", betaPort: 7632, taken: [])
        #expect(draft.shortName == "gordon-beta")
        draft.shortName = "joe"
        draft.shortNameEdited = true
        draft.host = "localhost"
        draft.refreshSuggestedName(localHostName: "Cameron", betaPort: 7632, taken: [])
        #expect(draft.shortName == "joe")
    }
}
