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

    @Test func paletteOffersTakeControlForAFocusedObserver() throws {
        var performed: [RemoteTabControl.Action] = []
        let list = RemoteTerminalsMenu.paletteCommands(
            state: state(), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {},
            controlAction: .takeControl, controlKeyHint: "", performControl: { performed.append($0) })
        let command = try #require(list.first { $0.id == "remote.takeControl" })
        #expect(command.title == "Take Control")
        #expect(command.keyHint == nil)
        #expect(!list.contains { $0.id == "remote.observeOnly" })
        command.action()
        #expect(performed == [.takeControl])
    }

    @Test func paletteOffersObserveOnlyForAFocusedController() throws {
        let list = RemoteTerminalsMenu.paletteCommands(
            state: state(), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {},
            controlAction: .observeOnly, controlKeyHint: "\u{2303}\u{2318}O")
        let command = try #require(list.first { $0.id == "remote.observeOnly" })
        #expect(command.title == "Observe Only")
        #expect(command.keyHint == "\u{2303}\u{2318}O")
        #expect(!list.contains { $0.id == "remote.takeControl" })
    }

    @Test func paletteOffersNeitherWithTheGateClosed() {
        let list = RemoteTerminalsMenu.paletteCommands(
            state: state(optIn: false), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {},
            controlAction: .takeControl)
        #expect(list.isEmpty)
        #expect(!commands(state()).contains { $0.id == "remote.takeControl" || $0.id == "remote.observeOnly" })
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
        #expect(titles == ["New Remote Terminal", "New Remote Terminal\u{2026}", "Show Remote Terminals\u{2026}"])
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
}
