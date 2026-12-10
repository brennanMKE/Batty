// ReadFromMenuTests.swift

@testable import BattyKit
import Foundation
import Testing

nonisolated struct ReadFromMenuTests {
    static let cameron = RemoteServerRef(pin: "aa11", name: "cameron")
    static let gordon = RemoteServerRef(pin: "bb22", name: "gordon")
    static let servers = [cameron, gordon]

    @Test func noItemsWithTheGateClosed() {
        #expect(ReadFromMenu.items(kind: .systemMetrics, current: .thisMac, gateOpen: false, servers: Self.servers, defaultPin: nil).isEmpty)
    }

    @Test(arguments: [PaneContentKind.gitStatus, .lmStudioDashboard, .terminal])
    func noItemsForKindsThatCannotSwitch(kind: PaneContentKind) {
        #expect(ReadFromMenu.items(kind: kind, current: .thisMac, gateOpen: true, servers: Self.servers, defaultPin: nil).isEmpty)
    }

    @Test func logsOffersReadFrom() {
        let items = ReadFromMenu.items(kind: .logs, current: .server(Self.cameron), gateOpen: true, servers: Self.servers, defaultPin: nil)
        #expect(items.map(\.title) == ["This Mac", "cameron", "gordon"])
        #expect(items.map(\.isChecked) == [false, true, false])
    }

    @Test func serverRefusalAcceptsLogs() {
        #expect(AppXPCService.serverRefusal(kind: .logs, viewOptions: nil) == nil)
        #expect(AppXPCService.serverRefusal(kind: .lmStudioDashboard, viewOptions: nil) != nil)
    }

    // MARK: - Process Status (#0899)

    @Test(arguments: [ProcessStatusPaneContent.Target.followingTab(UUID()), .followingName("node")])
    func processStatusFollowingATabOrANameOffersReadFrom(target: ProcessStatusPaneContent.Target) {
        let items = ReadFromMenu.items(kind: .processStatus, current: .thisMac, gateOpen: true, servers: Self.servers, defaultPin: nil, processTarget: target)
        #expect(items.map(\.title) == ["This Mac", "cameron", "gordon"])
    }

    @Test func processStatusWithNoProcessSelectedOffersReadFrom() {
        let items = ReadFromMenu.items(kind: .processStatus, current: .server(Self.gordon), gateOpen: true, servers: Self.servers, defaultPin: nil, processTarget: nil)
        #expect(items.map(\.title) == ["This Mac", "cameron", "gordon"])
        #expect(items.map(\.isChecked) == [false, false, true])
    }

    @Test func pinnedProcessStatusOffersNoReadFrom() {
        #expect(ReadFromMenu.items(kind: .processStatus, current: .thisMac, gateOpen: true, servers: Self.servers, defaultPin: nil, processTarget: .pinned(42)).isEmpty)
    }

    @Test func devServerProcessStatusOffersNoReadFrom() {
        #expect(ReadFromMenu.items(kind: .processStatus, current: .thisMac, gateOpen: true, servers: Self.servers, defaultPin: nil,
                                   processTarget: .followingTab(UUID()), isDevServerPane: true).isEmpty)
    }

    @Test func processStatusWithTheGateClosedOffersNoReadFrom() {
        #expect(ReadFromMenu.items(kind: .processStatus, current: .thisMac, gateOpen: false, servers: Self.servers, defaultPin: nil, processTarget: .followingName("node")).isEmpty)
    }

    @Test func thisMacThenServersWithTheCurrentChecked() {
        let items = ReadFromMenu.items(kind: .systemMetrics, current: .server(Self.gordon), gateOpen: true, servers: Self.servers, defaultPin: nil)
        #expect(items.map(\.title) == ["This Mac", "cameron", "gordon"])
        #expect(items.map(\.isChecked) == [false, false, true])
        #expect(items.map(\.source) == [.thisMac, .server(Self.cameron), .server(Self.gordon)])

        let local = ReadFromMenu.items(kind: .systemMetrics, current: .thisMac, gateOpen: true, servers: Self.servers, defaultPin: nil)
        #expect(local.map(\.isChecked) == [true, false, false])
    }

    @Test func defaultServerIsListedFirst() {
        let items = ReadFromMenu.items(kind: .systemMetrics, current: .thisMac, gateOpen: true, servers: Self.servers, defaultPin: Self.gordon.pin)
        #expect(items.map(\.title) == ["This Mac", "gordon", "cameron"])
    }

    @Test func unpairedCurrentServerStaysListedAndChecked() {
        let gone = RemoteServerRef(pin: "cc33", name: "joe")
        let items = ReadFromMenu.items(kind: .systemMetrics, current: .server(gone), gateOpen: true, servers: Self.servers, defaultPin: nil)
        #expect(items.map(\.title) == ["This Mac", "cameron", "gordon", "joe"])
        #expect(items.last?.isChecked == true)
        #expect(items.filter(\.isChecked).count == 1)
    }

    @Test func identifiersAreStable() {
        let items = ReadFromMenu.items(kind: .systemMetrics, current: .thisMac, gateOpen: true, servers: Self.servers, defaultPin: nil)
        #expect(items.map(\.identifier) == ["pane-read-from.this-mac", "pane-read-from.server.cameron", "pane-read-from.server.gordon"])
        #expect(ReadFromMenu.menuIdentifier == "pane-read-from")
    }
}

nonisolated struct RemoteViewServerMatchTests {
    static let cameron = RemoteServerRef(pin: "aa11", name: "cameron")
    static let gordon = RemoteServerRef(pin: "bb22", name: "gordon")

    @Test func exactNameMatches() {
        #expect(RemoteViewServerMatch.resolve("gordon", servers: [Self.cameron, Self.gordon]) == .success(Self.gordon))
    }

    @Test func matchIsCaseInsensitiveAndTrimmed() {
        #expect(RemoteViewServerMatch.resolve("  Cameron \n", servers: [Self.cameron, Self.gordon]) == .success(Self.cameron))
    }

    @Test func unknownNameListsThePairedNames() {
        let result = RemoteViewServerMatch.resolve("foo", servers: [Self.cameron, Self.gordon])
        #expect(result == .failure(.unknown("foo", paired: ["cameron", "gordon"])))
        #expect(result.failureMessage == #"no paired server named "foo" (paired: cameron, gordon)"#)
    }

    @Test func namesDifferingOnlyInCaseAreAmbiguous() {
        let upper = RemoteServerRef(pin: "cc33", name: "Cameron")
        let result = RemoteViewServerMatch.resolve("Cameron", servers: [upper, Self.cameron])
        #expect(result == .failure(.ambiguous("Cameron", matches: ["Cameron", "cameron"], by: .shortName)))
        #expect(result.failureMessage == #""Cameron" matches more than one paired server (Cameron, cameron); rename one in Settings"#)
    }

    @Test func noPairedServersSaysSo() {
        let result = RemoteViewServerMatch.resolve("cameron", servers: [])
        #expect(result == .failure(.noServers))
        #expect(result.failureMessage == "no paired servers; pair one in Settings › Advanced › Remote Terminals (Preview)")
    }

    @Test func emptyNameIsRefused() {
        #expect(RemoteViewServerMatch.resolve("   ", servers: [Self.cameron]) == .failure(.empty))
    }

    @Test func aPrefixDoesNotMatch() {
        #expect(RemoteViewServerMatch.resolve("cam", servers: [Self.cameron]) == .failure(.unknown("cam", paired: ["cameron"])))
    }

    // MARK: - Hostname and pin tiers

    static let mini = RemoteServerRef(pin: "0a1b2c3d4e5f6071", name: "mini")
    static let studio = RemoteServerRef(pin: "0a1b2c3dffff0000", name: "studio")
    static let hosts: [String: [String]] = [
        mini.pin: ["mini.tail1234.ts.net", "Mac-mini.local"],
        studio.pin: ["studio.tail1234.ts.net", "shared.example.com"],
    ]

    @Test func fullHostnameMatchesCaseInsensitively() {
        #expect(RemoteViewServerMatch.resolve("MINI.tail1234.ts.net", servers: [Self.mini, Self.studio], hostnames: Self.hosts) == .success(Self.mini))
        #expect(RemoteViewServerMatch.resolve("mac-mini.local.", servers: [Self.mini, Self.studio], hostnames: Self.hosts) == .success(Self.mini))
    }

    @Test func partOfAHostnameDoesNotMatch() {
        let result = RemoteViewServerMatch.resolve("mini.tail1234", servers: [Self.mini, Self.studio], hostnames: Self.hosts)
        #expect(result == .failure(.unknown("mini.tail1234", paired: ["mini", "studio"])))
    }

    @Test func hostnameSharedByTwoServersIsAmbiguous() {
        var hosts = Self.hosts
        hosts[Self.mini.pin, default: []].append("shared.example.com")
        let result = RemoteViewServerMatch.resolve("shared.example.com", servers: [Self.mini, Self.studio], hostnames: hosts)
        #expect(result == .failure(.ambiguous("shared.example.com", matches: ["mini", "studio"], by: .hostname)))
        #expect(result.failureMessage == #""shared.example.com" matches more than one paired server (mini, studio); use its short name"#)
    }

    @Test func pinPrefixOfEightHexCharactersMatches() {
        #expect(RemoteViewServerMatch.resolve("0A1B2C3D4E", servers: [Self.mini, Self.studio]) == .success(Self.mini))
        #expect(RemoteViewServerMatch.resolve("0a1b2c3dffff0000", servers: [Self.mini, Self.studio]) == .success(Self.studio))
    }

    @Test func pinPrefixShorterThanEightOrNotHexDoesNotMatch() {
        #expect(RemoteViewServerMatch.resolve("0a1b2c3", servers: [Self.mini]) == .failure(.unknown("0a1b2c3", paired: ["mini"])))
        #expect(RemoteViewServerMatch.resolve("0a1b2c3z4e", servers: [Self.mini]) == .failure(.unknown("0a1b2c3z4e", paired: ["mini"])))
    }

    @Test func pinPrefixSharedByTwoServersIsAmbiguous() {
        let result = RemoteViewServerMatch.resolve("0a1b2c3d", servers: [Self.mini, Self.studio])
        #expect(result == .failure(.ambiguous("0a1b2c3d", matches: ["mini", "studio"], by: .pinPrefix)))
        #expect(result.failureMessage == #""0a1b2c3d" matches more than one paired server (mini, studio); use more of the pin or its short name"#)
    }

    @Test func anEarlierTierWins() {
        // A short name that is also another server's hostname and pin prefix.
        let named = RemoteServerRef(pin: "ffff000011112222", name: "0a1b2c3d")
        let hosts = [Self.mini.pin: ["0a1b2c3d"]]
        #expect(RemoteViewServerMatch.resolve("0a1b2c3d", servers: [Self.mini, named], hostnames: hosts) == .success(named))
        // A hostname wins over a pin prefix.
        #expect(RemoteViewServerMatch.resolve("0a1b2c3dffff", servers: [Self.mini, Self.studio], hostnames: [Self.mini.pin: ["0a1b2c3dffff"]]) == .success(Self.mini))
    }
}

private nonisolated extension Result where Failure == RemoteViewServerMatch.Failure {
    var failureMessage: String? {
        if case .failure(let failure) = self { failure.message } else { nil }
    }
}
