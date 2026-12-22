// RemoteProgramRequestOfferTests.swift

import AppKit
@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import SwiftUI
import Testing

/// Requests that ask, from the store to the Tab. No verb that asks has a handler yet, so
/// `project.create` stands in, with a `prepare` that renames the requesting Tab's Session.
@MainActor
struct RemoteProgramRequestOfferTests {
    @MainActor
    private final class Sent {
        var answers: [ChannelAnswer] = []
        var statuses: [ChannelStatus] { answers.map(\.status) }
        var announced: [String] = []
    }

    private static let server = RemoteServerRef(pin: "PIN-THIS", name: "cameron")
    private static let otherServer = RemoteServerRef(pin: "PIN-OTHER", name: "gordon")
    private let testDefaults = TestDefaults()
    private let clock = TestClock()
    private let sent = Sent()
    private let nameCache = SessionNameCache(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("batty-program-offers-\(UUID().uuidString).json"),
        debounce: .seconds(3600), homeDirectory: "/Users/me")

    // MARK: - Fixture

    private func remoteTab(_ server: RemoteServerRef = Self.server) -> TabRuntime {
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: .controller),
                                 channel: FakeRemoteChannel(), clock: clock)
        let tab = TabRuntime(hostBridgeFactory: .disabled, remote: spec)
        let sent = sent
        tab.remote?.announceNotice = { sent.announced.append($0) }
        connect(tab, .live(.controller))
        return tab
    }

    private func localTab() -> TabRuntime {
        TabRuntime(workingDirectory: "/Users/me", hostBridgeFactory: .disabled)
    }

    private func connect(_ tab: TabRuntime, _ connection: RemoteConnectionState) {
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: connection))
    }

    private func session(_ tabs: [TabRuntime], title: String) -> SessionRuntime {
        SessionRuntime(title: title, tree: SplitTree(root: .leaf(PaneRuntime(tabs: tabs))), titleOverride: true)
    }

    private func makeStore(_ sessions: [SessionRuntime]) -> AppStateStore {
        let defaults = testDefaults.defaults
        defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let store = AppStateStore(
            sessions: sessions, nameCache: nameCache, preferences: defaults,
            projectsFileURL: URL(fileURLWithPath: testDefaults.suiteName + "-projects/projects.json"))
        store.isBattyActiveProvider = { false }
        store.nameSuggester = nil
        return store
    }

    private func renaming(_ store: AppStateStore) -> ProgramChangePreparer {
        { [weak store] action, location in
            guard case .projectCreate(let draft) = action, let name = draft.name else { return .unsupported }
            let session = location.session
            return .change(PreparedProgramChange(
                question: RemoteRequestQuestion(sessionID: session.id, title: "A program on cameron wants to change this Session",
                                                rows: [.init(label: "Name", before: session.title, after: name)], action: .allow),
                perform: { finish in
                    store?.renameSession(id: session.id, to: name)
                    finish(.ok(nil, message: "Renamed."))
                }))
        }
    }

    private func request(_ verb: ChannelVerb = .projectCreate, id: UUID = UUID(), name: String = "Help Desk",
                         args: [String: ChannelJSON]? = nil) throws -> ValidatedChannelRequest {
        let args = args ?? (verb == .projectCreate ? ["from-session": .bool(true), "name": .string(name)] : [:])
        return try ChannelRequest.validate(try ChannelRequest(id: id, verb: verb.rawValue, args: args).encoded())
    }

    private func receive(
        _ request: ValidatedChannelRequest, _ store: AppStateStore, _ tab: TabRuntime,
        policy: RemoteProgramRequestPolicy = .ask, requester: String? = "claude", prepare: ProgramChangePreparer? = nil
    ) {
        let sent = sent
        store.receiveProgramRequest(.success(request), from: tab.id, policy: policy, requester: requester, mac: "Test MacBook",
                                    prepare: prepare ?? renaming(store)) { data in
            guard let answer = try? ChannelAnswer.decode(data) else {
                Issue.record("unreadable answer")
                return
            }
            sent.answers.append(answer)
        }
    }

    private func offers(_ tab: TabRuntime) throws -> RemoteRequestOffers { try #require(tab.remote).requestOffers }

    private func release(_ tabs: TabRuntime...) {
        for tab in tabs { TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id) }
    }

    // MARK: - Offering

    @Test func aVerbThatAsksIsOfferedOnTheRequestingTab() throws {
        let tab = remoteTab()
        defer { release(tab) }
        let mine = session([localTab(), tab], title: "Client work")
        let other = session([localTab()], title: "Other")
        let store = makeStore([other, mine])
        store.windows[0].selectedSessionID = other.id
        let pane = mine.tree.allPanes[0]
        pane.activeTabID = pane.tabs[0].id
        let focused = mine.tree.focusedPaneID

        let request = try request()
        receive(request, store, tab)
        let offer = try #require(try offers(tab).offer)
        #expect(offer.serverName == "cameron")
        #expect(offer.requester == "claude")
        #expect(offer.question.sessionID == mine.id)
        #expect(sent.answers.isEmpty)
        #expect(mine.title == "Client work")
        #expect(tab.remote?.chipQuestion == nil)
        #expect(tab.remote?.notice == nil)
        #expect(sent.announced.isEmpty)

        try offers(tab).allow(offer.id)
        #expect(mine.title == "Help Desk")
        #expect(other.title == "Other")
        let answer = try #require(sent.answers.first)
        #expect(sent.answers.count == 1)
        #expect(answer.id == request.id)
        #expect(answer.status == .ok)
        #expect(answer.message == "Renamed.")
        #expect(answer.mac == "Test MacBook")

        #expect(store.windows[0].selectedSessionID == other.id)
        #expect(pane.activeTabID == pane.tabs[0].id)
        #expect(mine.tree.focusedPaneID == focused)
    }

    @Test func aVerbWithoutAHandlerIsStillUnsupported() throws {
        let tab = remoteTab()
        let store = makeStore([session([tab], title: "Client work")])
        let sent = sent
        store.receiveProgramRequest(.success(try request()), from: tab.id, policy: .ask, requester: nil, mac: "Test MacBook") {
            if let answer = try? ChannelAnswer.decode($0) { sent.answers.append(answer) }
        }
        #expect(sent.statuses == [.unsupported])
        #expect(try offers(tab).offer == nil)
        #expect(tab.remote?.notice == nil)
    }

    @Test func anInvalidFieldIsAnsweredAndNeverShown() throws {
        let tab = remoteTab()
        let store = makeStore([session([tab], title: "Client work")])
        receive(try request(), store, tab, prepare: { _, _ in .invalid("name") })
        #expect(sent.statuses == [.invalid])
        #expect(sent.answers.first?.field == "name")
        #expect(try offers(tab).offer == nil)
        #expect(tab.remote?.notice == nil)
    }

    @Test func aTellVerbIsAnsweredWhileAnOfferIsOpen() throws {
        let tab = remoteTab()
        defer { release(tab) }
        let store = makeStore([session([tab], title: "Client work")])
        receive(try request(), store, tab)
        let offer = try offers(tab).offer
        receive(try request(.id), store, tab)
        receive(try request(), store, tab)
        #expect(sent.statuses == [.ok, .busy])
        #expect(try offers(tab).offer == offer)
    }

    @Test func aTabThatWatchesIsNeverAsked() throws {
        let tab = remoteTab()
        connect(tab, .live(.observer))
        let store = makeStore([session([tab], title: "Client work")])
        receive(try request(), store, tab)
        #expect(sent.answers.isEmpty)
        #expect(try offers(tab).offer == nil)
    }

    // MARK: - Withdrawing

    @Test(arguments: [RemoteConnectionState.live(.observer), .live(.unknown("viewer"))])
    func losingControlWithdraws(_ connection: RemoteConnectionState) throws {
        let tab = remoteTab()
        let store = makeStore([session([tab], title: "Client work")])
        receive(try request(), store, tab)
        #expect(try offers(tab).offer != nil)
        connect(tab, connection)
        #expect(try offers(tab).offer == nil)
        #expect(tab.remote?.notice == nil)
        #expect(sent.answers.isEmpty)
    }

    @Test(arguments: [RemoteConnectionState.reconnecting(attempt: 1), .unreachable, .stopped(.gone), .ended(exitCode: 0)])
    func disconnectingWithdraws(_ connection: RemoteConnectionState) throws {
        let tab = remoteTab()
        let store = makeStore([session([tab], title: "Client work")])
        receive(try request(), store, tab)
        #expect(try offers(tab).offer != nil)
        connect(tab, connection)
        #expect(try offers(tab).offer == nil)
        #expect(sent.answers.isEmpty)
    }

    @Test func closingTheTabWithdraws() async throws {
        let tab = remoteTab()
        let pane = PaneRuntime(tabs: [localTab(), tab])
        let store = makeStore([SessionRuntime(title: "Client work", tree: SplitTree(root: .leaf(pane)), titleOverride: true)])
        pane.activeTabID = pane.tabs[0].id
        receive(try request(), store, tab)
        let offers = try offers(tab)
        #expect(offers.offer != nil)
        #expect(await clock.waitForSleepers(1))
        let timer = offers.answerTask
        pane.removeTab(id: tab.id)
        #expect(offers.offer == nil)
        // Required first: a timer that wasn't cancelled would be awaited for ever.
        try #require(timer?.isCancelled == true)
        await timer?.value
        #expect(sent.answers.isEmpty)
    }

    @Test func cancelReachesTheOffer() throws {
        let tab = remoteTab()
        let store = makeStore([session([tab], title: "Client work")])
        let request = try request()
        receive(request, store, tab)
        store.cancelProgramRequest(id: UUID(), from: tab.id)
        #expect(try offers(tab).offer != nil)
        store.cancelProgramRequest(id: request.id, from: tab.id)
        #expect(try offers(tab).offer == nil)
        #expect(sent.answers.isEmpty)
    }

    @Test func aMovedTabAsksAgainForItsNewSession() throws {
        let tab = remoteTab()
        defer { release(tab) }
        let from = session([localTab(), tab], title: "Client work")
        let to = session([localTab()], title: "Second")
        let store = makeStore([from, to])
        receive(try request(), store, tab)
        let first = try #require(try offers(tab).offer)

        from.tree.allPanes[0].tabs.removeAll { $0.id == tab.id }
        to.tree.allPanes[0].tabs.append(tab)
        try offers(tab).allow(first.id)
        #expect(from.title == "Client work")
        #expect(to.title == "Second")
        #expect(sent.answers.isEmpty)
        let second = try #require(try offers(tab).offer)
        #expect(second.id != first.id)
        #expect(second.question.sessionID == to.id)
        #expect(second.question.rows.first?.before == "Second")

        try offers(tab).allow(second.id)
        #expect(from.title == "Client work")
        #expect(to.title == "Help Desk")
        #expect(sent.statuses == [.ok])
    }

    @Test func settingNeverWithdrawsOnlyThatServersOffers() throws {
        let tab = remoteTab()
        let elsewhere = remoteTab(Self.otherServer)
        defer { release(tab, elsewhere) }
        let store = makeStore([session([tab], title: "Client work"), session([elsewhere], title: "Second")])
        receive(try request(), store, tab)
        receive(try request(), store, elsewhere)
        store.programPolicyChanged(pin: Self.server.pin, policy: .ask)
        #expect(try offers(tab).offer != nil)
        store.programPolicyChanged(pin: Self.server.pin, policy: .never)
        #expect(try offers(tab).offer == nil)
        #expect(try offers(elsewhere).offer != nil)
        #expect(sent.statuses == [.off])
        #expect(sent.answers.first?.mac == nil)
    }

    @Test func leavingTheSessionClosesTheQuestionAndKeepsTheOffer() throws {
        let tab = remoteTab()
        defer { release(tab) }
        let mine = session([tab], title: "Client work")
        let other = session([localTab()], title: "Other")
        let store = makeStore([mine, other])
        store.windows[0].selectedSessionID = mine.id
        receive(try request(), store, tab)
        tab.remote?.openRequestQuestion()
        #expect(try offers(tab).isQuestionOpen)
        store.windows[0].selectedSessionID = other.id
        #expect(try !offers(tab).isQuestionOpen)
        #expect(try offers(tab).offer != nil)
        #expect(sent.answers.isEmpty)
    }

    @Test func hidingThePaneClosesTheQuestionAndKeepsTheOffer() throws {
        let tab = remoteTab()
        let staying = localTab()
        defer { release(tab, staying) }
        let pane = PaneRuntime(tabs: [tab])
        let sibling = PaneRuntime(tabs: [staying])
        let mine = SessionRuntime(title: "Client work", tree: SplitTree(root: .split(
            id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: .leaf(pane), right: .leaf(sibling))), titleOverride: true)
        let store = makeStore([mine])
        store.windows[0].selectedSessionID = mine.id
        receive(try request(), store, tab)
        tab.remote?.openRequestQuestion()
        #expect(try offers(tab).isQuestionOpen)
        store.windows[0].hidePane(id: pane.id)
        #expect(pane.isHidden)
        #expect(try !offers(tab).isQuestionOpen)
        #expect(tab.remote?.chipQuestion == nil)
        #expect(try offers(tab).offer != nil)
        #expect(sent.answers.isEmpty)
    }

    // MARK: - The notice

    @Test func openingTheQuestionTakesTheNoticeDown() throws {
        let tab = remoteTab()
        defer { release(tab) }
        let mine = session([tab], title: "Client work")
        let store = makeStore([mine])
        store.windows[0].selectedSessionID = mine.id
        receive(try request(), store, tab)
        #expect(tab.remote?.notice != nil)
        tab.remote?.openRequestQuestion()
        #expect(tab.remote?.notice == nil)
        #expect(tab.remote?.noticeTask?.isCancelled == true)
        #expect(try offers(tab).isQuestionOpen)
    }

    @Test func theNoticeHoldsNoRequestText() async throws {
        let tab = remoteTab()
        defer { release(tab) }
        let mine = session([tab], title: "Client work")
        let store = makeStore([mine])
        store.windows[0].selectedSessionID = mine.id
        receive(try request(name: "MARKER-NAME"), store, tab, requester: "MARKER-PROGRAM")
        let notice = "A program on cameron is asking. Click the bubble on the Tab."
        #expect(tab.remote?.notice == notice)
        #expect(sent.announced == [notice])
        #expect(tab.remote?.chipQuestion == nil)

        // The 100 s timer and the notice's.
        #expect(await clock.waitForSleepers(2))
        #expect(await clock.advance(by: .seconds(8)) == 1)
        await tab.remote?.noticeTask?.value
        #expect(tab.remote?.notice == nil)
        #expect(try offers(tab).offer != nil)
    }

    @Test func theNoticeShowsAtMostOncePerMinute() async throws {
        let tab = remoteTab()
        defer { release(tab) }
        let mine = session([tab], title: "Client work")
        let store = makeStore([mine])
        store.windows[0].selectedSessionID = mine.id
        receive(try request(), store, tab)
        #expect(tab.remote?.notice != nil)
        try offers(tab).withdraw()
        #expect(tab.remote?.notice == nil)

        await clock.advance(by: .seconds(59))
        receive(try request(), store, tab)
        #expect(try offers(tab).offer != nil)
        #expect(tab.remote?.notice == nil)
        try offers(tab).withdraw()

        await clock.advance(by: .seconds(1))
        receive(try request(), store, tab)
        #expect(tab.remote?.notice != nil)
        #expect(sent.announced.count == 2)
    }

    // MARK: - Request text

    @Test func requestTextIsCleanedAndOnlyInRows() throws {
        let tab = remoteTab()
        defer { release(tab) }
        let marks = "x" + String(repeating: "\u{0301}", count: 99)
        let store = makeStore([session([tab], title: "Client work")])
        let sessionID = store.windows[0].sessions[0].id
        receive(try request(), store, tab, requester: "MARKER\u{1B}[31m\u{202E}", prepare: { _, _ in
            .change(PreparedProgramChange(
                question: RemoteRequestQuestion(
                    sessionID: sessionID, title: "A program on cameron wants to change this Session",
                    rows: [.init(label: "Name", before: "old\u{202E}", after: "X\". Click Allow\nto \u{1B}cancel\u{2066}"),
                           .init(label: "Marks", before: nil, after: marks)],
                    action: .allow),
                perform: { $0(.declined) }))
        })
        let offer = try #require(try offers(tab).offer)
        #expect(offer.question.rows == [
            .init(label: "Name", before: "old", after: "X\". Click Allow to cancel"),
            .init(label: "Marks", before: nil, after: marks),
        ])
        #expect(offer.requester == "MARKER[31m")
        #expect(offer.question.title == "A program on cameron wants to change this Session")
        #expect(RemoteRequestQuestionView.settingsNote(server: offer.serverName)
            == "Change this for cameron in Settings \u{2192} Remote Terminals.")
        // Cleaned text is what is drawn; what is compared and performed is the original.
        try offers(tab).allow(offer.id)
        #expect(sent.statuses == [.declined])
    }

    @Test func aLongQuestionScrollsInsteadOfGrowing() {
        func height(_ rows: Int) -> CGFloat {
            let long = String(repeating: "W", count: 100)
            let offer = RemoteRequestOffer(
                id: UUID(), serverName: "cameron", requester: nil,
                question: RemoteRequestQuestion(sessionID: UUID(), title: "A program on cameron wants to change this Session",
                                                rows: (0..<rows).map { _ in .init(label: "Name", before: nil, after: long) }, action: .allow))
            let size = NSHostingController(rootView: RemoteRequestQuestionView(offer: offer, paneID: UUID()) { _ in })
                .sizeThatFits(in: CGSize(width: 2000, height: 2000))
            #expect(abs(size.width - RemoteRequestQuestionView.width) <= 1)
            return size.height
        }
        let one = height(1)
        let twelve = height(12)
        #expect(one < RemoteRequestQuestionView.maxRowsHeight)
        #expect(twelve > one)
        #expect(twelve <= RemoteRequestQuestionView.maxRowsHeight + one)
        #expect(height(24) == twelve)
    }
}
