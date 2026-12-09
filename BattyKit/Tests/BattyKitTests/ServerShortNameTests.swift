// ServerShortNameTests.swift

import Foundation
import GatewayProtocol
import Testing

nonisolated struct ServerShortNameTests {
    @Test func normalizesToLowercaseLettersDigitsAndHyphens() {
        #expect(ServerShortName.normalized("Gordon's Mac mini") == "gordon-s-mac-mini")
        #expect(ServerShortName.normalized("--mini--") == "mini")
        #expect(ServerShortName.normalized(String(repeating: "a", count: 40)) == String(repeating: "a", count: 32))
        #expect(ServerShortName.normalized("a  b") == "a-b")
    }

    @Test func validityRules() {
        for name in ["", String(repeating: "a", count: 33), "-gordon", "gordon-", "Gordon", "gor_don"] {
            #expect(!ServerShortName.isValid(name), "\(name)")
        }
        for name in ["gordon", "mini-2", "a", String(repeating: "a", count: 32)] {
            #expect(ServerShortName.isValid(name), "\(name)")
        }
    }

    private func suggest(_ host: String, port: UInt16 = 7622, taken: [String] = []) -> String? {
        ServerShortName.suggested(host: host, port: port, localHostName: "Cameron", betaPort: 7632, taken: taken)
    }

    @Test func suggestsTheFirstDNSLabel() {
        #expect(suggest("gordon.tail1234.ts.net") == "gordon")
        #expect(suggest("Gordon.local") == "gordon")
    }

    @Test func suggestsNothingForAnIPAddress() {
        #expect(suggest("192.168.1.20") == nil)
        #expect(suggest("fd7a::1") == nil)
    }

    @Test func localhostUsesThisMacsName() {
        #expect(suggest("localhost") == "cameron")
        #expect(suggest("127.0.0.1") == "cameron")
        #expect(suggest("::1") == "cameron")
    }

    @Test func betaPortAddsBetaSuffix() {
        #expect(suggest("localhost", port: 7632) == "cameron-beta")
        #expect(suggest("localhost", port: 7622) == "cameron")
    }

    @Test func suggestsFromTheServersAdvertisedName() {
        #expect(ServerShortName.suggested(serverName: "Gordon's Mac mini", taken: []) == "gordon-s-mac-mini")
        #expect(ServerShortName.suggested(serverName: "loopback", taken: ["Loopback"]) == "loopback-2")
        #expect(ServerShortName.suggested(serverName: "☃︎", taken: []) == "server")
    }

    @Test func takenNamesGetANumber() {
        #expect(suggest("gordon.local", taken: ["Gordon"]) == "gordon-2")
        #expect(suggest("gordon.local", taken: ["gordon", "gordon-2"]) == "gordon-3")
    }

    private static func server(_ pin: String, host: String, at offset: TimeInterval, shortName: String? = nil) -> GatewayPairedServer {
        GatewayPairedServer(
            pin: pin, name: "Mac mini", pairedAt: Date(timeIntervalSince1970: 1_800_000_000 + offset), lastConnectedAt: nil,
            addresses: [GatewayServerAddress(kind: .tailnet, host: host, port: 7622)], lastWorkingAddress: nil, shortName: shortName
        )
    }

    @Test func displayNamesPreferTheStoredShortName() {
        let names = ServerShortName.displayNames(for: [Self.server("aa", host: "gordon.a.ts.net", at: 0, shortName: "joe")])
        #expect(names == ["aa": "joe"])
    }

    @Test func displayNamesFallBackAndStayUnique() {
        let names = ServerShortName.displayNames(for: [
            Self.server("bb", host: "gordon.b.ts.net", at: 10),
            Self.server("aa", host: "gordon.a.ts.net", at: 0),
            Self.server("cc", host: "10.0.0.5", at: 20),
            Self.server("dd", host: "x.ts.net", at: 30, shortName: "gordon-3"),
        ])
        #expect(names == ["aa": "gordon", "bb": "gordon-2", "cc": "mac-mini", "dd": "gordon-3"])
    }
}
