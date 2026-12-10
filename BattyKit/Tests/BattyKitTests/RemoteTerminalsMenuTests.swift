// RemoteTerminalsMenuTests.swift

@testable import BattyKit
import BattyXPCCore
import Testing

@MainActor
struct RemoteTerminalsMenuTests {
    static let on = FeatureFlags(sharedProjectImages: false, ptyHost: false, remoteTerminals: true)
    static let off = FeatureFlags(sharedProjectImages: false, ptyHost: false, remoteTerminals: false)
    static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    static let joe = RemoteServerRef(pin: "bb22", name: "joe")

    private func commands(_ state: RemoteMenuState, hasTerminalPane: Bool = true) -> [PaletteCommand] {
        RemoteTerminalsMenu.paletteCommands(state: state, hasTerminalPane: hasTerminalPane, create: { _ in }, showSheet: {}, showList: {})
    }

    private func state(flags: FeatureFlags = on, optIn: Bool = true, servers: [RemoteServerRef] = [gordon], denied: Set<String> = []) -> RemoteMenuState {
        RemoteMenuState(flags: flags, optIn: optIn, servers: servers, denied: denied)
    }

    @Test func paletteSheetEntryCarriesTheKeyHint() throws {
        let withHint = RemoteTerminalsMenu.paletteCommands(state: state(), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {}, sheetKeyHint: "\u{2325}\u{2318}T")
        #expect(try #require(withHint.first { $0.id == "remote.new.sheet" }).keyHint == "\u{2325}\u{2318}T")
        let empty = RemoteTerminalsMenu.paletteCommands(state: state(), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {}, sheetKeyHint: "")
        #expect(try #require(empty.first { $0.id == "remote.new.sheet" }).keyHint == nil)
    }

    @Test func paletteListEntryOpensThePopoverWithTheToggleHint() throws {
        var shown = 0
        let commands = RemoteTerminalsMenu.paletteCommands(state: state(), hasTerminalPane: true, create: { _ in }, showSheet: {},
                                                           showList: { shown += 1 }, listKeyHint: "\u{2318}U")
        let entry = try #require(commands.first { $0.id == "remote.list" })
        #expect(entry.title == "Show Remote Terminals")
        #expect(entry.keyHint == "\u{2318}U")
        entry.action()
        #expect(shown == 1)
    }

    @Test func paletteOffersTakeControlForAFocusedObserver() throws {
        var performed: [RemotePaletteTabCommand] = []
        let list = RemoteTerminalsMenu.paletteCommands(
            state: state(), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {},
            tab: RemoteTabOffers(control: .takeControl), keyHint: { _ in "" }, perform: { performed.append($0) })
        let command = try #require(list.first { $0.id == "remote.takeControl" })
        #expect(command.title == "Take Control")
        #expect(command.keyHint == nil)
        #expect(!list.contains { $0.id == "remote.observeOnly" })
        command.action()
        #expect(performed == [.control(.takeControl)])
    }

    @Test func paletteOffersObserveOnlyForAFocusedController() throws {
        let list = RemoteTerminalsMenu.paletteCommands(
            state: state(), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {},
            tab: RemoteTabOffers(control: .observeOnly), keyHint: { _ in "\u{2303}\u{2318}O" })
        let command = try #require(list.first { $0.id == "remote.observeOnly" })
        #expect(command.title == "Observe Only")
        #expect(command.keyHint == "\u{2303}\u{2318}O")
        #expect(!list.contains { $0.id == "remote.takeControl" })
    }

    @Test func paletteOffersNeitherWithTheGateClosed() {
        let list = RemoteTerminalsMenu.paletteCommands(
            state: state(optIn: false), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {},
            tab: RemoteTabOffers(control: .takeControl))
        #expect(list.isEmpty)
        #expect(!commands(state()).contains { $0.id == "remote.takeControl" || $0.id == "remote.observeOnly" })
    }

    static let tabIDs: Set<String> = [
        "remote.takeControl", "remote.observeOnly", "remote.tryAgain", "remote.openSettings", "remote.signIn",
        "remote.forget", "remote.disconnect", "remote.end",
    ]

    private func tabCommands(
        _ offers: RemoteTabOffers, optIn: Bool = true, keyHint: @escaping (RemotePaletteTabCommand) -> String? = { _ in nil },
        perform: @escaping @MainActor (RemotePaletteTabCommand) -> Void = { _ in }
    ) -> [PaletteCommand] {
        RemoteTerminalsMenu.paletteCommands(
            state: state(optIn: optIn), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {},
            tab: offers, keyHint: keyHint, perform: perform)
    }

    @Test func paletteOffersTryAgainForAFailedRemoteTab() throws {
        var performed: [RemotePaletteTabCommand] = []
        let list = tabCommands(RemoteTabOffers(tryAgain: true), keyHint: { _ in "" }, perform: { performed.append($0) })
        let command = try #require(list.first { $0.id == "remote.tryAgain" })
        #expect(command.title == "Try Again")
        #expect(command.keyHint == nil)
        command.action()
        #expect(performed == [.tryAgain])
        #expect(!list.contains { $0.id == "remote.openSettings" || $0.id == "remote.signIn" })
    }

    @Test func paletteOffersTheRemedyEntryBesideTryAgain() throws {
        let settings = tabCommands(RemoteTabOffers(tryAgain: true, remedy: .openSettings)).map(\.id)
        let index = try #require(settings.firstIndex(of: "remote.tryAgain"))
        #expect(settings[index + 1] == "remote.openSettings")
        var performed: [RemotePaletteTabCommand] = []
        let signIn = tabCommands(RemoteTabOffers(tryAgain: true, remedy: .signIn), perform: { performed.append($0) })
        let command = try #require(signIn.first { $0.id == "remote.signIn" })
        #expect(command.title == "Sign In\u{2026}")
        #expect(try #require(tabCommands(RemoteTabOffers(tryAgain: true, remedy: .openSettings)).first { $0.id == "remote.openSettings" }).title == "Open Settings\u{2026}")
        command.action()
        #expect(performed == [.remedy(.signIn)])
    }

    @Test func paletteOffersForgetForAnEndedRemoteTab() throws {
        var performed: [RemotePaletteTabCommand] = []
        let list = tabCommands(RemoteTabOffers(forget: true), keyHint: { $0 == .forget ? "\u{2303}\u{2318}F" : nil }, perform: { performed.append($0) })
        let command = try #require(list.first { $0.id == "remote.forget" })
        #expect(command.title == "Forget")
        #expect(command.keyHint == "\u{2303}\u{2318}F")
        command.action()
        #expect(performed == [.forget])
        #expect(!list.contains { $0.id == "remote.disconnect" || $0.id == "remote.end" || $0.id == "remote.tryAgain" })
    }

    @Test func paletteOffersDisconnectAndEndForALiveRemoteTab() throws {
        var performed: [RemotePaletteTabCommand] = []
        let live = tabCommands(
            RemoteTabOffers(control: .observeOnly, disconnect: true, end: true),
            keyHint: { command in
                switch command {
                case .disconnect: "\u{2318}W"
                case .end: "\u{2325}\u{2318}W"
                default: nil
                }
            },
            perform: { performed.append($0) })
        let disconnect = try #require(live.first { $0.id == "remote.disconnect" })
        let end = try #require(live.first { $0.id == "remote.end" })
        #expect(disconnect.title == "Disconnect")
        #expect(disconnect.keyHint == "\u{2318}W")
        #expect(end.title == "End Remote Terminal")
        #expect(end.keyHint == "\u{2325}\u{2318}W")
        disconnect.action()
        end.action()
        #expect(performed == [.disconnect, .end])
        let ids = live.map(\.id)
        #expect(ids.firstIndex(of: "remote.end")! < ids.firstIndex(of: "remote.list")!)

        let reconnecting = tabCommands(RemoteTabOffers(tryAgain: true, disconnect: true)).map(\.id)
        #expect(reconnecting.contains("remote.disconnect"))
        #expect(!reconnecting.contains("remote.end"))
    }

    @Test func paletteOffersNoTabEntriesForALocalTab() {
        let ids = Set(tabCommands(.none).map(\.id))
        #expect(ids.isDisjoint(with: Self.tabIDs))
        #expect(ids.contains("remote.list"))
    }

    @Test func paletteOffersNoTabEntriesWithTheGateClosed() {
        let all = RemoteTabOffers(control: .takeControl, tryAgain: true, remedy: .openSettings, forget: true, disconnect: true, end: true)
        #expect(tabCommands(all, optIn: false).isEmpty)
    }

    @Test func paletteTabEntryIdsAreStable() {
        let settings = tabCommands(RemoteTabOffers(tryAgain: true, remedy: .openSettings)).map(\.id)
        let again = tabCommands(RemoteTabOffers(tryAgain: true, remedy: .openSettings)).map(\.id)
        #expect(settings == again)
        let signIn = tabCommands(RemoteTabOffers(tryAgain: true, remedy: .signIn)).map(\.id)
        #expect(settings.filter { $0 != "remote.openSettings" } == signIn.filter { $0 != "remote.signIn" })
    }

    @Test func hiddenWithTheFlagOff() {
        #expect(!RemoteTerminalsMenu.isVisible(flags: Self.off, optIn: true, servers: [Self.gordon]))
    }

    @Test func hiddenWithTheOptInOff() {
        #expect(!RemoteTerminalsMenu.isVisible(flags: Self.on, optIn: false, servers: [Self.gordon]))
    }

    @Test func hiddenWithNoPairedServer() {
        #expect(!RemoteTerminalsMenu.isVisible(flags: Self.on, optIn: true, servers: []))
    }

    @Test func shownWithFlagOptInAndAServer() {
        #expect(RemoteTerminalsMenu.isVisible(flags: Self.on, optIn: true, servers: [Self.gordon]))
    }

    @Test func deniedServersAreNotOfferedForCreate() {
        #expect(RemoteTerminalsMenu.createServers([Self.gordon, Self.joe], denied: ["aa11"]) == [Self.joe])
    }

    @Test func paletteIsEmptyWhenHidden() {
        #expect(commands(state(flags: Self.off)).isEmpty)
        #expect(commands(state(optIn: false)).isEmpty)
        #expect(commands(state(servers: [])).isEmpty)
    }

    @Test func paletteOneServerHasUnnamedNewRemoteTerminal() {
        let titles = commands(state()).map(\.title)
        #expect(titles == ["New Remote Terminal", "New Remote Terminal\u{2026}", "Show Remote Terminals"])
    }

    @Test func paletteTwoServersHaveOneEntryEachByShortName() {
        let titles = commands(state(servers: [Self.gordon, Self.joe])).map(\.title)
        #expect(titles.prefix(2) == ["New Remote Terminal on gordon", "New Remote Terminal on joe"])
    }

    @Test func paletteIdsAreStableAndContentDerived() {
        let s = state(servers: [Self.gordon, Self.joe])
        #expect(commands(s).map(\.id) == commands(s).map(\.id))
        #expect(commands(s).map(\.id) == ["remote.new.aa11", "remote.new.bb22", "remote.new.sheet", "remote.list"])
    }

    @Test func paletteDeniedServerHasNoCreateEntry() {
        let ids = commands(state(servers: [Self.gordon, Self.joe], denied: ["aa11"])).map(\.id)
        #expect(!ids.contains("remote.new.aa11"))
        #expect(ids.contains("remote.new.bb22"))
    }

    @Test func paletteHasNoCreateEntriesWithoutATerminalPane() {
        #expect(commands(state(), hasTerminalPane: false).map(\.id) == ["remote.list"])
    }

    @Test func paletteListsTheSheetAndListEntriesWhenVisible() {
        let ids = commands(state()).map(\.id)
        #expect(ids.contains("remote.new.sheet"))
        #expect(ids.contains("remote.list"))
    }
    private func hinted(_ state: RemoteMenuState, keyedPin: String?) -> [PaletteCommand] {
        RemoteTerminalsMenu.paletteCommands(state: state, hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {},
                                            sheetKeyHint: "\u{2325}\u{2318}T", createKeyHint: "\u{2303}\u{2318}T", keyedPin: keyedPin)
    }

    @Test func oneStepEntryCarriesTheCreateKeyHint() throws {
        let entry = try #require(hinted(state(), keyedPin: nil).first { $0.id == "remote.new.aa11" })
        #expect(entry.keyHint == "\u{2303}\u{2318}T")
        let empty = RemoteTerminalsMenu.paletteCommands(state: state(), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {}, createKeyHint: "")
        #expect(try #require(empty.first { $0.id == "remote.new.aa11" }).keyHint == nil)
    }

    @Test func onlyTheKeyedServersEntryCarriesTheHint() {
        let commands = hinted(state(servers: [Self.gordon, Self.joe]), keyedPin: "bb22")
        #expect(commands.first { $0.id == "remote.new.aa11" }?.keyHint == nil)
        #expect(commands.first { $0.id == "remote.new.bb22" }?.keyHint == "\u{2303}\u{2318}T")
        #expect(commands.first { $0.id == "remote.new.sheet" }?.keyHint == "\u{2325}\u{2318}T")
    }

    @Test func paletteListsTheDefaultFirst() {
        let s = state(servers: [Self.gordon, Self.joe])
        let ids = RemoteTerminalsMenu.paletteCommands(state: s, hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {}, defaultPin: "bb22").map(\.id)
        let creates = ids.filter { $0 == "remote.new.aa11" || $0 == "remote.new.bb22" }
        #expect(creates == ["remote.new.bb22", "remote.new.aa11"])
        #expect(Set(ids) == Set(commands(s).map(\.id)))
    }

    @Test func paletteKeyHintFollowsTheDefault() {
        let creatable = [Self.gordon, Self.joe]
        let keyed = RemoteCreateRule.server(creatable: creatable, explicit: nil, source: .init(), defaultPin: "bb22", lastUsedPin: "aa11")
        let commands = hinted(state(servers: creatable), keyedPin: keyed?.pin)
        #expect(commands.first { $0.id == "remote.new.bb22" }?.keyHint == "\u{2303}\u{2318}T")
        #expect(commands.first { $0.id == "remote.new.aa11" }?.keyHint == nil)
    }

    @Test func paletteOrderUnchangedWithoutDefault() {
        let s = state(servers: [Self.gordon, Self.joe])
        let ids = RemoteTerminalsMenu.paletteCommands(state: s, hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {}, defaultPin: nil).map(\.id)
        #expect(ids == commands(s).map(\.id))
        #expect(ids.filter { $0.hasPrefix("remote.new.") && $0.count == 15 } == ["remote.new.aa11", "remote.new.bb22"])
    }

    @Test func paletteIdsAreUnchanged() {
        let s = state(servers: [Self.gordon, Self.joe])
        #expect(hinted(s, keyedPin: "aa11").map(\.id) == commands(s).map(\.id))
        #expect(hinted(s, keyedPin: "aa11").map(\.title) == commands(s).map(\.title))
    }

    @Test func paletteCommandsIncludeReconnectLastOnlyWhenAvailable() throws {
        #expect(!commands(state()).contains { $0.id == "remote.reconnectLast" })
        var ran = false
        let with = RemoteTerminalsMenu.paletteCommands(state: state(), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {},
                                                       reconnectLast: { ran = true }, reconnectLastKeyHint: "")
        let entry = try #require(with.first { $0.id == "remote.reconnectLast" })
        #expect(entry.title == "Reconnect Last Remote Terminal")
        #expect(entry.keyHint == nil)
        entry.action()
        #expect(ran)
        let closed = RemoteTerminalsMenu.paletteCommands(state: state(optIn: false), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {},
                                                         reconnectLast: {})
        #expect(closed.isEmpty)
    }
}
