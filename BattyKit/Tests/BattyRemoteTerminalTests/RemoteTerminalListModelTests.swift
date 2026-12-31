// RemoteTerminalListModelTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import Testing

@MainActor
struct RemoteTerminalListModelTests {
    static let joe = RemoteServerRef(pin: "bb22", name: "joe")

    private final class Recorder {
        var opened: [(RemoteServerRef, RemoteTerminalRequest)] = []
        var split: [(RemoteServerRef, RemoteTerminalRequest)] = []
        /// The agreement of each open, in a Tab or a split.
        var agreed: [Bool] = []
        var background: [String] = []
        var shown: [UUID] = []
        var endedTabs: [UUID] = []
        var endedListed: [String] = []
        var endResult: Result<Void, GatewayCallError>? = .success(())
        var forgotListed: [String] = []
        var offers = RemoteTabOffers.none
        var projects: [UUID: String] = [:]
    }

    private func model(_ f: RemoteRegistryFixture, recorder: Recorder = Recorder(), now: @escaping () -> Date = { RemoteTerminalListModelFixtures.now }) -> RemoteTerminalListModel {
        RemoteTerminalListModel(registry: f.registry(), hooks: .init(
            open: { server, terminal, role, agreed in
                recorder.opened.append((server, .attach(terminalID: terminal.id, role: role)))
                recorder.agreed.append(agreed)
                return true
            },
            openInSplit: { server, request, agreed in
                recorder.split.append((server, request))
                recorder.agreed.append(agreed)
                return true
            },
            openInBackground: { recorder.background.append("\($0.pin)/\($1.id)") },
            showTab: { recorder.shown.append($0) },
            tabOffers: { _ in recorder.offers },
            control: { _, _ in },
            disconnect: { _ in },
            endTab: { recorder.endedTabs.append($0) },
            endListed: { terminal, _, _ in
                recorder.endedListed.append(terminal.id)
                let result = recorder.endResult
                return Task { result }
            },
            forgetTab: { _ in .success(()) },
            forgetListed: { _, id in recorder.forgotListed.append(id); return .success(()) },
            projectName: { recorder.projects[$0] }
        ), now: now, clock: f.clock)
    }

    private func loaded(_ f: RemoteRegistryFixture, _ model: RemoteTerminalListModel, _ list: [TerminalInfo]) async -> [RemoteTerminalListModel.Row] {
        f.device()
        f.terminals(list)
        await model.registry.refresh(pins: f.servers.map(\.pin))
        return model.content().rows
    }

    @Test func rowsComeFromTheRegistryInTheirSection() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        f.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "tabbed", tabID: UUID(), isController: true)]
        let model = model(f)
        _ = await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1"), RemoteTerminalListModelFixtures.terminal("o", creator: .device(name: "Joe", keyHash: "dd44")), RemoteTerminalListModelFixtures.terminal("tabbed")])
        #expect(model.content().servers.isEmpty)
        #expect(model.content().sections.map(\.section) == [.connected, .disconnected])
        #expect(model.content().sections.map { $0.rows.map(\.terminalID) } == [["tabbed"], ["o", "t1"]])
        #expect(model.content().rows.map(\.isDisconnected) == [false, false, true], "only an own free one offers Reconnect")
        f.openTabs = []
        #expect(model.content().sections.map(\.section) == [.disconnected], "a section without rows isn't there")
    }

    /// Needs the user, running, ended; by name within each, over all servers.
    @Test func needsYouThenRunningThenEndedThenName() async {
        let f = RemoteRegistryFixture(servers: [RemoteRegistryFixture.gordon, RemoteRegistryFixture.joe])
        defer { f.tearDown() }
        func terminal(_ id: String, _ name: String, state: TerminalState = .running, asks: Bool = false, lastOutput: TimeInterval = -60) -> TerminalInfo {
            var terminal = RemoteTerminalListModelFixtures.terminal(id, state: state, lastOutput: lastOutput)
            terminal.title = name
            terminal.attention = TerminalAttention(level: asks ? .question : .none)
            return terminal
        }
        f.device(pin: "bb22")
        f.terminals([terminal("6", "Same"), terminal("7", "agent 9", lastOutput: -1), terminal("8", "alpha", state: .exited(code: 0))], pin: "bb22")
        let rows = await loaded(f, model(f), [
            terminal("1", "Agent 10", lastOutput: -900), terminal("2", "zebra", asks: true), terminal("3", "Bravo", state: .exited(code: 0)),
            terminal("5", "Same"), terminal("4", "Same"),
        ])
        #expect(rows.map(\.id) == ["aa11/2", "bb22/7", "aa11/1", "aa11/4", "aa11/5", "bb22/6", "bb22/8", "aa11/3"])
        #expect(rows.map(\.isEnded) == [false, false, false, false, false, false, true, true])
    }

    @Test(arguments: [true, false])
    func severalServersNameTheirRows(isSeveral: Bool) async throws {
        let f = RemoteRegistryFixture(servers: isSeveral ? [RemoteRegistryFixture.gordon, RemoteRegistryFixture.joe] : [RemoteRegistryFixture.gordon])
        defer { f.tearDown() }
        var bare = RemoteTerminalListModelFixtures.terminal("bare")
        (bare.workingDirectory, bare.command) = (nil, nil)
        // The other one has none.
        f.terminals([], pin: "bb22")
        let rows = await loaded(f, model(f), [RemoteTerminalListModelFixtures.terminal("t1"), bare])
        #expect(rows.first { $0.terminalID == "t1" }?.detailLine == (isSeveral ? "gordon · /src · make" : "/src · make"))
        #expect(rows.first { $0.terminalID == "bare" }?.detailLine == (isSeveral ? "gordon" : nil))
    }

    /// Own and not, disconnected, held, started from another terminal, an agent, and not confirmed by the server.
    @Test func aTerminalThatAsksSaysSoFirst() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let model = model(f)
        let asks = TerminalAttention(level: .question, reason: "push?")
        var list = [
            RemoteTerminalListModelFixtures.terminal("own"), RemoteTerminalListModelFixtures.terminal("theirs", creator: .device(name: "Joe", keyHash: "dd44")),
            RemoteTerminalListModelFixtures.terminal("held", controller: "Joe's Mac", controlledBy: .device(name: "Joe", keyHash: "dd44")),
            Self.child(), A.agent(),
        ]
        for index in list.indices { list[index].attention = asks }
        let rows = await loaded(f, model, list)
        #expect(rows.count == 5)
        for row in rows {
            #expect(row.needsYou)
            #expect(row.statusLine.hasPrefix("Needs an answer: push? · "), "\(row.statusLine)")
            #expect(row.accessibilityLabel.contains("on gordon, Needs an answer: push?, "))
            #expect(row.statusLine.components(separatedBy: "Needs an answer").count == 2, "once")
        }
        #expect(rows.first { $0.terminalID == "own" }?.statusLine.hasPrefix("Needs an answer: push? · Disconnected · ") == true)
        #expect(rows.first { $0.terminalID == "t2" }?.statusLine.hasPrefix("Needs an answer: push? · Started from another terminal · ") == true)
        f.calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        await model.registry.refresh(pins: ["aa11"])
        let away = model.content().rows
        #expect(away.count == 5 && away.allSatisfy { $0.isStale && $0.statusLine.hasPrefix("Needs an answer: push? · ") && $0.statusLine.contains("checking\u{2026}") })
        model.registry.stop()
    }

    @Test func noRowBeginsWithAgent() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let rows = await loaded(f, model(f), [
            A.agent("1", name: "One", attention: TerminalAttention(level: .approval)), A.agent("2", name: "Two"), A.agent("3", name: "Three", state: .exited(code: 0)),
        ])
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { !$0.statusLine.hasPrefix("Agent") })
    }

    @Test func anEndedTerminalSaysWhen() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        var known = RemoteTerminalListModelFixtures.terminal("known", state: .exited(code: 1)), theirs = RemoteTerminalListModelFixtures.terminal("theirs", creator: .local(client: "kolo"), state: .exited(code: 0))
        known.endedAt = RemoteTerminalListModelFixtures.now.addingTimeInterval(-3 * 3600)
        theirs.endedAt = known.endedAt
        let rows = await loaded(f, model(f, now: { RemoteTerminalListModelFixtures.now }), [known, theirs, RemoteTerminalListModelFixtures.terminal("unknown", state: .exited(code: 1))])
        #expect(rows.map(\.terminalID).sorted() == ["known", "theirs", "unknown"])
        func line(_ id: String) -> String? { rows.first { $0.terminalID == id }?.statusLine }
        #expect(line("known") == "Ended 3 hours ago (exit 1)")
        #expect(line("theirs") == "Ended 3 hours ago (exit 0) · Started on gordon (kolo)")
        #expect(line("unknown") == "Ended (exit 1)")
        #expect(rows.allSatisfy { $0.isEnded })
    }

    // MARK: - The servers' lines

    @Test(arguments: [true, false])
    func aServerHasALineOnlyWhenItHasSomethingToSay(hasRows: Bool) async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let model = model(f)
        func status() -> [RemoteTerminalRegistry.ServerStatus] { model.content().servers.map(\.status) }
        #expect(status() == [.checking], "so that the list doesn't claim to be empty")
        _ = await loaded(f, model, hasRows ? [RemoteTerminalListModelFixtures.terminal("t1")] : [])
        #expect(status().isEmpty)
        f.calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        await model.registry.refresh(pins: ["aa11"])
        #expect(status() == [.unreachable(lastSeen: f.now)])
        f.calls.answer("terminals", pin: "aa11", with: .failure(.signInRequired(GatewaySignInNeeded(account: FakeOIDCServer.account, serverName: "gordon", recent: false, appUnavailable: false))))
        await model.registry.refresh(pins: ["aa11"])
        #expect(status() == [.signInRequired])
        #expect(model.content().rows.count == (hasRows ? 1 : 0))
        model.registry.stop()
        // The next launch: rows that are remembered say "checking…" themselves.
        let next = self.model(f)
        next.registry.start()
        #expect(next.content().servers.map(\.status) == (hasRows ? [] : [.checking]))
        #expect(next.content().rows.map(\.status) == (hasRows ? ["checking\u{2026}"] : []))
        await awaitTaskBounded(next.registry.launchTask)
        next.registry.stop()
    }

    @Test func aFailedActionShowsOnAConnectedServersLine() async throws {
        let f = RemoteRegistryFixture(servers: [RemoteRegistryFixture.gordon, RemoteRegistryFixture.joe])
        defer { f.tearDown() }
        let recorder = Recorder()
        recorder.endResult = .failure(.noAddress(pin: "aa11"))
        let model = model(f, recorder: recorder)
        f.terminals([], pin: "bb22")
        let row = try #require(await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1")]).first)
        #expect(model.content().servers.isEmpty)
        await model.perform(.endRemoteTerminal, row: row, server: row.server)
        let line = try #require(model.content().servers.first)
        #expect(model.content().servers.count == 1)
        #expect(line.server == RemoteTerminalListModelFixtures.gordon && line.status == .connected)
        #expect(line.error != nil && line.error == model.error(for: "aa11"))
        model.registry.stop()
    }

    /// The button and what it does can't disagree.
    @Test func forgetAllEndedIsOfferedExactlyWhenItForgets() async {
        let ended = TerminalState.exited(code: 0)
        let cases: [([TerminalInfo], [String])] = [
            ([RemoteTerminalListModelFixtures.terminal("t1")], []), ([RemoteTerminalListModelFixtures.terminal("t1", state: ended)], ["t1"]),
            ([RemoteTerminalListModelFixtures.terminal("o", creator: .device(name: "Joe", keyHash: "dd44"), state: ended)], []), ([A.agent(state: ended)], []),
            ([RemoteTerminalListModelFixtures.terminal("t1", state: ended), A.agent(state: ended), RemoteTerminalListModelFixtures.terminal("t2")], ["t1"]),
        ]
        for (list, forgotten) in cases {
            for permissions in [["controlOwn", "observeOthers"], []] {
                let f = RemoteRegistryFixture()
                defer { f.tearDown() }
                let model = model(f)
                f.device(permissions)
                f.terminals(list)
                await model.registry.refresh(pins: ["aa11"])
                let isOffered = RemoteTerminalListModel.offersForgetAllEnded(model.content())
                await model.registry.forgetAllEnded()
                let forgets = f.calls.calls.compactMap { if case .forget(_, let id) = $0 { id } else { nil } }
                #expect(forgets == (permissions.isEmpty ? [] : forgotten))
                #expect(isOffered == !forgets.isEmpty)
                model.registry.stop()
            }
        }
    }

    @Test func rowsSortRunningBeforeExitedNewestFirst() {
        let sorted = RemoteTerminalListModel.sorted([
            RemoteTerminalListModelFixtures.terminal("old", created: -900),
            RemoteTerminalListModelFixtures.terminal("ended", state: .exited(code: 0), created: -10),
            RemoteTerminalListModelFixtures.terminal("new", created: -900, lastOutput: -5),
        ])
        #expect(sorted.map(\.id) == ["new", "old", "ended"])
    }

    @Test func rowNamePrefersTheNameLabel() {
        let row = RemoteTerminalListModel.row(RemoteTerminalListModelFixtures.terminal("t", labels: ["batty.name": "build"]), server: RemoteTerminalListModelFixtures.gordon,
                                              access: RemoteServerAccess(server: nil, device: nil), open: [], now: RemoteTerminalListModelFixtures.now)
        #expect(row.name == "build")
        #expect(row.detail == "/src · make")
    }

    @Test func rowNameStripsControlsFromTheNameLabel() {
        let access = RemoteServerAccess(server: nil, device: nil)
        let row = RemoteTerminalListModel.row(RemoteTerminalListModelFixtures.terminal("t", labels: ["batty.name": "a\u{202E}bc"]), server: RemoteTerminalListModelFixtures.gordon,
                                              access: access, open: [], now: RemoteTerminalListModelFixtures.now)
        #expect(row.name == "abc")
        let blank = RemoteTerminalListModel.row(RemoteTerminalListModelFixtures.terminal("t", labels: ["batty.name": "   "]), server: RemoteTerminalListModelFixtures.gordon,
                                                access: access, open: [], now: RemoteTerminalListModelFixtures.now)
        #expect(blank.name == "zsh")
    }

    @Test func rowStatusPhrases() {
        let mine = OpenRemoteTab(pin: "aa11", terminalID: "t", tabID: UUID(), isController: true)
        #expect(RemoteTerminalListModel.statusPhrase(RemoteTerminalListModelFixtures.terminal("t"), openTab: mine, now: RemoteTerminalListModelFixtures.now).hasPrefix("You control · "))
        #expect(RemoteTerminalListModel.statusPhrase(RemoteTerminalListModelFixtures.terminal("t", controller: "Joe's Mac"), openTab: nil, now: RemoteTerminalListModelFixtures.now).hasPrefix("Controlled from Joe's Mac · Not open here · "))
        let none = RemoteTerminalListModel.statusPhrase(RemoteTerminalListModelFixtures.terminal("t", observers: 2), openTab: nil, now: RemoteTerminalListModelFixtures.now)
        #expect(none.hasPrefix("No one in control · Not open here · 2 observers · started "))
        #expect(none.hasSuffix(" · 120×40"))
        #expect(RemoteTerminalListModel.statusPhrase(RemoteTerminalListModelFixtures.terminal("t", state: .exited(code: 3)), openTab: nil, now: RemoteTerminalListModelFixtures.now) == "Ended (exit 3)")
    }

    /// Another client's words can't break the line, turn it around or hide in it.
    @Test func namesOfClientsAreMadeSafe() {
        let name = "Mac\u{1B}[31m\nBook\u{202E}"
        for (given, shown) in [(name, "Mac[31m Book"), ("\u{200B}\u{7}", "another client")] {
            #expect(RemoteTerminalListModel.statusPhrase(RemoteTerminalListModelFixtures.terminal("t", controller: given), openTab: nil, now: RemoteTerminalListModelFixtures.now).hasPrefix("Controlled from \(shown) · "))
            #expect(RemoteTerminalListModel.creatorLine(.device(name: given, keyHash: "dd44"), server: RemoteTerminalListModelFixtures.gordon, myKeyHash: RemoteTerminalListModelFixtures.me) == "Started from \(shown)")
            #expect(RemoteTerminalListModel.creatorLine(.local(client: given), server: RemoteTerminalListModelFixtures.gordon, myKeyHash: RemoteTerminalListModelFixtures.me)?.hasSuffix("(\(shown))") == true)
            #expect(RemoteSlotOrigin.of(.device(name: given, keyHash: "dd44")) == .device(name: shown))
        }
        #expect(RemoteTerminalListModel.creatorLine(.unknown(type: name), server: RemoteTerminalListModelFixtures.gordon, myKeyHash: RemoteTerminalListModelFixtures.me) == "Started by a Mac[31m Book client")
    }

    /// The server knows it only by this Mac's name.
    @Test func aRowNamesAnotherProgramOfThisMac() {
        let me = TerminalCreator.device(name: "Batty", keyHash: RemoteTerminalListModelFixtures.me)
        var held = RemoteTerminalListModelFixtures.terminal("t", controller: "Batty", controlledBy: me)
        held.controllerStream = RunMemberControlFixtures.otherStream
        let row = RemoteTerminalListModel.row(held, server: RemoteTerminalListModelFixtures.gordon, access: access(["controlOwn"]), open: [], isStale: false, now: RemoteTerminalListModelFixtures.now)
        #expect(row.status.hasPrefix("Controlled by another program on this Mac · Not open here · "))
    }

    @Test func staleRowSaysChecking() {
        let row = RemoteTerminalListModel.row(RemoteTerminalListModelFixtures.terminal("t"), server: RemoteTerminalListModelFixtures.gordon, access: access(["controlOwn"]), open: [], isStale: true, now: RemoteTerminalListModelFixtures.now)
        #expect(row.status == "checking\u{2026}")
        #expect(row.isStale)
    }

    private func access(_ permissions: [String]) -> RemoteServerAccess {
        RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: RemoteTerminalListModelFixtures.me, permissions: permissions), clientName: "batty")
    }

    @Test func openHereRowMenuUsesTabOffers() {
        let offers = RemoteTabOffers(control: .observeOnly, disconnect: true, end: true)
        let actions = RemoteTerminalListModel.actions(RemoteTerminalListModelFixtures.terminal("t"), access: access(["controlOwn"]), tabOffers: offers)
        #expect(actions == [.showTab, .observeOnly, .disconnect, .endRemoteTerminal])
        #expect(RemoteTerminalListModel.actions(RemoteTerminalListModelFixtures.terminal("t"), access: access(["controlOwn"]), tabOffers: RemoteTabOffers.none) == [.showTab])
    }

    @Test func notOpenOwnRowOffersControlObserveSplitEnd() {
        let actions = RemoteTerminalListModel.actions(RemoteTerminalListModelFixtures.terminal("t"), access: access(["controlOwn"]), tabOffers: nil)
        #expect(actions == [.control, .observe, .openInSplit, .endRemoteTerminal])
    }

    @Test func ownKeyOtherClientRowOffersObserveNotControl() {
        let agora = RemoteTerminalListModelFixtures.terminal("t", client: "agora")
        let actions = RemoteTerminalListModel.actions(agora, access: access(["controlOwn"]), tabOffers: nil)
        #expect(!actions.contains(.control))
        #expect(actions.contains(.observe))
        #expect(actions.contains(.openInSplit))
    }

    @Test func ownKeyOtherClientOpensInSplitAsObserver() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1", client: "agora")]).first)
        #expect(await model.perform(.openInSplit, row: row, server: RemoteTerminalListModelFixtures.gordon))
        #expect(recorder.split.first?.1 == .attach(terminalID: "t1", role: .observer))
    }

    @Test func endedRowPrimaryIsShowOutput() {
        let ended = RemoteTerminalListModel.row(RemoteTerminalListModelFixtures.terminal("t", state: .exited(code: 0)), server: RemoteTerminalListModelFixtures.gordon, access: access(["controlOwn"]), open: [], now: RemoteTerminalListModelFixtures.now)
        #expect(ended.actions == [.observe, .forget])
        #expect(ended.title(for: .observe) == "Show Output")
    }

    @Test func othersTerminalOffersObserveOnly() {
        let other = RemoteTerminalListModelFixtures.terminal("t", creator: .device(name: "Joe", keyHash: "dd44"))
        #expect(RemoteTerminalListModel.actions(other, access: access(["controlOwn", "observeOthers"]), tabOffers: nil) == [.observe, .openInSplit])
        #expect(RemoteTerminalListModel.actions(other, access: access(["controlOwn"]), tabOffers: nil).isEmpty)
    }

    @Test func localCreatorNeedsObserveLocal() {
        let local = RemoteTerminalListModelFixtures.terminal("t", creator: .local(client: "kolo"))
        #expect(RemoteTerminalListModel.actions(local, access: access(["controlOwn"]), tabOffers: nil).isEmpty)
        #expect(RemoteTerminalListModel.actions(local, access: access(["observeLocal"]), tabOffers: nil) == [.observe, .openInSplit])
    }

    @Test func noDeviceInfoHidesActionsButListsRows() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let model = model(f)
        f.terminals([RemoteTerminalListModelFixtures.terminal("t1")])
        await model.registry.refresh(pins: ["aa11"])
        let rows = model.content().rows
        #expect(rows.map(\.terminalID) == ["t1"])
        #expect(rows.first?.actions.isEmpty == true)
    }

    @Test func controlAttachesAsControllerAndCloses() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1")]).first)
        #expect(await model.perform(.control, row: row, server: RemoteTerminalListModelFixtures.gordon))
        #expect(recorder.opened.first?.1 == .attach(terminalID: "t1", role: .controller))
    }

    @Test func observeAttachesAsObserver() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1")]).first)
        #expect(await model.perform(.observe, row: row, server: RemoteTerminalListModelFixtures.gordon))
        #expect(recorder.opened.first?.1 == .attach(terminalID: "t1", role: .observer))
    }

    @Test func openInSplitAttachesInASplit() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1")]).first)
        #expect(await model.perform(.openInSplit, row: row, server: RemoteTerminalListModelFixtures.gordon))
        #expect(recorder.split.first?.1 == .attach(terminalID: "t1", role: .controller))
    }

    @Test func endWithTabCallsRequestEndRemoteTerminal() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        recorder.offers = RemoteTabOffers(end: true)
        let tabID = UUID()
        f.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "t1", tabID: tabID, isController: true)]
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1")]).first)
        #expect(!(await model.perform(.endRemoteTerminal, row: row, server: RemoteTerminalListModelFixtures.gordon)))
        #expect(recorder.endedTabs == [tabID])
        #expect(recorder.endedListed.isEmpty)
        #expect(!f.calls.calls.contains { $0.kind == "terminate" })
    }

    @Test func endWithoutTabGoesThroughTheListedRule() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1")]).first)
        await model.perform(.endRemoteTerminal, row: row, server: RemoteTerminalListModelFixtures.gordon)
        #expect(recorder.endedListed == ["t1"])
        #expect(!f.calls.calls.contains { $0.kind == "terminate" }, "never terminates directly")
    }

    @Test func endFailureShowsMappedMessage() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        recorder.endResult = .failure(.noAddress(pin: "x"))
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1")]).first)
        await model.perform(.endRemoteTerminal, row: row, server: RemoteTerminalListModelFixtures.gordon)
        #expect(model.actionErrors["aa11"] == RemoteTerminalError(.noAddress(pin: "x"), operation: .terminate, serverName: "gordon").message)
    }

    @Test func forgetWithoutTabForgetsAndClearsUnseen() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        _ = await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1")])
        let row = try #require(await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1", state: .exited(code: 0))]).first)
        #expect(model.registry.own["aa11"]?.first?.endedUnseen == true)
        await model.perform(.forget, row: row, server: RemoteTerminalListModelFixtures.gordon)
        #expect(recorder.forgotListed == ["t1"])
        #expect(model.registry.own["aa11"]?.first?.endedUnseen == false)
        await awaitTaskBounded(model.registry.eventTask)
    }

    private func lostRow(_ f: RemoteRegistryFixture, _ model: RemoteTerminalListModel) async -> RemoteTerminalListModel.Row? {
        f.capabilities = ["aa11": [ServerCapability.terminalStatus]]
        _ = await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1"), RemoteTerminalListModelFixtures.terminal("t2")])
        f.statuses([RemoteRegistryFixture.lost("t1", endedAt: RemoteTerminalListModelFixtures.now)])
        return await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t2")]).first { $0.terminalID == "t1" }
    }

    @Test func lostRowSaysServerRestartedAndOffersOnlyForget() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let model = model(f)
        let row = try #require(await lostRow(f, model))
        #expect(row.status == RemoteTerminalListModel.lostPhrase(serverName: "gordon"))
        #expect(row.status == "Stopped when gordon restarted")
        #expect(row.actions == [.forget])
        #expect(row.isEnded && row.isForgottenWithAll)
        #expect(row.isLost)
    }

    @Test func forgettingLostRowDoesNotCallServer() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await lostRow(f, model))
        await model.perform(.forget, row: row, server: RemoteTerminalListModelFixtures.gordon)
        #expect(recorder.forgotListed.isEmpty)
        #expect(model.registry.own["aa11"]?.map(\.id) == ["t2"])
        #expect(!f.calls.calls.contains { $0.kind == "forget" })
        await awaitTaskBounded(model.registry.eventTask)
    }

    @Test func disconnectedRowOffersReconnectFirst() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1")]).first)
        #expect(row.isDisconnected)
        #expect(row.actions.first == .control)
        #expect(row.title(for: .control) == "Reconnect")
        #expect(row.primaryAccessibilityLabel == "Reconnect zsh on gordon")
        #expect(await model.perform(.control, row: row, server: RemoteTerminalListModelFixtures.gordon))
        #expect(recorder.opened.first?.1 == .attach(terminalID: "t1", role: .controller))
    }

    @Test func statusLineShowsLastOutputAndProject() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let projectID = UUID()
        recorder.projects[projectID] = "Website"
        let model = model(f, recorder: recorder)
        let five = RemoteTerminalListStrings.relative(RemoteTerminalListModelFixtures.now.addingTimeInterval(-300), to: RemoteTerminalListModelFixtures.now)
        let ten = RemoteTerminalListStrings.relative(RemoteTerminalListModelFixtures.now.addingTimeInterval(-600), to: RemoteTerminalListModelFixtures.now)
        let rows = await loaded(f, model, [
            RemoteTerminalListModelFixtures.terminal("labelled", lastOutput: -300, labels: [ProjectSlotRequest.projectLabel: projectID.uuidString.lowercased()],
                          tags: ["project.site"]),
            RemoteTerminalListModelFixtures.terminal("tagged", lastOutput: -300, labels: [ProjectSlotRequest.projectLabel: UUID().uuidString.lowercased()],
                          tags: ["project.website"]),
            RemoteTerminalListModelFixtures.terminal("quiet"),
        ])
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.terminalID, $0) })
        #expect(byID["labelled"]?.status == "Disconnected · started \(ten) · last output \(five) · Website")
        #expect(byID["tagged"]?.status == "Disconnected · started \(ten) · last output \(five) · website")
        #expect(byID["quiet"]?.status == "Disconnected · started \(ten)")
        #expect(five.contains("5"), "full units, e.g. '5 minutes ago'")
    }

    @Test func descriptionIsRowNameAndTitleMovesToTooltip() {
        var terminal = RemoteTerminalListModelFixtures.terminal("t")
        terminal.description = "deploy"
        let row = RemoteTerminalListModel.row(terminal, server: RemoteTerminalListModelFixtures.gordon, access: access(["controlOwn"]), open: [], now: RemoteTerminalListModelFixtures.now)
        #expect(row.name == "deploy")
        #expect(row.detail == "/src · make")
        #expect(row.tooltip.components(separatedBy: "\n").contains("Title: zsh"))
    }

    @Test func agentRowKeepsNameAndShowsDescriptionAsDetail() {
        let labels = ["batty.name": "build", "batty.reason": "Run the build", "batty.agent": "claude"]
        var terminal = RemoteTerminalListModelFixtures.terminal("t", labels: labels)
        terminal.description = "Run the nightly build"
        let row = RemoteTerminalListModel.row(terminal, server: RemoteTerminalListModelFixtures.gordon, access: access(["controlOwn"]), open: [], now: RemoteTerminalListModelFixtures.now)
        #expect(row.name == "build")
        #expect(row.detail == "Run the nightly build")
        terminal.description = "build"
        let same = RemoteTerminalListModel.row(terminal, server: RemoteTerminalListModelFixtures.gordon, access: access(["controlOwn"]), open: [], now: RemoteTerminalListModelFixtures.now)
        #expect(same.detail == "Run the build", "a description equal to the name falls back to the reason")
        terminal.description = nil
        let none = RemoteTerminalListModel.row(terminal, server: RemoteTerminalListModelFixtures.gordon, access: access(["controlOwn"]), open: [], now: RemoteTerminalListModelFixtures.now)
        #expect(none.detail == "Run the build")
    }

    @Test func disconnectedStatusLeadsWithLastControlled() {
        var terminal = RemoteTerminalListModelFixtures.terminal("t")
        terminal.lastControlledAt = RemoteTerminalListModelFixtures.now.addingTimeInterval(-7200)
        let two = RemoteTerminalListStrings.relative(RemoteTerminalListModelFixtures.now.addingTimeInterval(-7200), to: RemoteTerminalListModelFixtures.now)
        let ten = RemoteTerminalListStrings.relative(RemoteTerminalListModelFixtures.now.addingTimeInterval(-600), to: RemoteTerminalListModelFixtures.now)
        #expect(RemoteTerminalListModel.disconnectedStatus(terminal, projectName: nil, now: RemoteTerminalListModelFixtures.now) == "Disconnected \(two) · started \(ten)")
    }

    private static func disconnectedStatus(_ controlled: TimeInterval?, created: TimeInterval = -600, lastOutput: TimeInterval? = nil) -> String {
        var terminal = RemoteTerminalListModelFixtures.terminal("t", created: created, lastOutput: lastOutput)
        terminal.lastControlledAt = controlled.map { RemoteTerminalListModelFixtures.now.addingTimeInterval($0) }
        return RemoteTerminalListModel.disconnectedStatus(terminal, projectName: nil, now: RemoteTerminalListModelFixtures.now)
    }

    @Test func disconnectedUnderAMinuteReadsJustNow() {
        #expect(Self.disconnectedStatus(0).hasPrefix("Disconnected just now · "))
        #expect(Self.disconnectedStatus(-59).hasPrefix("Disconnected just now · "))
        #expect(Self.disconnectedStatus(-60).hasPrefix("Disconnected 1 minute ago · "))
    }

    @Test func aServerClockAheadNeverReadsInTheFuture() {
        #expect(Self.disconnectedStatus(10, created: 5, lastOutput: 10) == "Disconnected just now · last output just now · started just now")
        #expect(Self.disconnectedStatus(7200).hasPrefix("Disconnected just now · "))
    }

    @Test func aTerminalNobodyControlledShowsWhenItStarted() {
        #expect(Self.disconnectedStatus(nil, created: -180) == "Disconnected · started 3 minutes ago")
        #expect(Self.disconnectedStatus(nil, created: -7200, lastOutput: -300) == "Disconnected · started 2 hours ago · last output 5 minutes ago")
    }

    @Test func aDisconnectedTerminalThatNeedsYouShowsItsTime() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        var asking = RemoteTerminalListModelFixtures.terminal("t1")
        asking.attention = TerminalAttention(level: .question)
        asking.lastControlledAt = RemoteTerminalListModelFixtures.now.addingTimeInterval(-7200)
        let row = try #require(await loaded(f, model(f), [asking]).first)
        #expect(row.needsYou)
        #expect(row.status.hasPrefix("Disconnected 2 hours ago · "))
        #expect(row.statusLine == "Needs an answer · " + row.status)
    }

    @Test func theDisconnectedTimeMovesWithEachRefresh() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let model = model(f, now: { f.now })
        var terminal = RemoteTerminalListModelFixtures.terminal("t1")
        terminal.lastControlledAt = RemoteTerminalListModelFixtures.now.addingTimeInterval(-60)
        let row = try #require(await loaded(f, model, [terminal]).first)
        #expect(row.status.hasPrefix("Disconnected 1 minute ago · "))

        nonisolated final class Flag: @unchecked Sendable { var fired = false }
        let flag = Flag()
        withObservationTracking { _ = model.content() } onChange: { flag.fired = true }
        f.now = RemoteTerminalListModelFixtures.now.addingTimeInterval(60)
        await model.registry.refresh(pins: ["aa11"])
        #expect(flag.fired, "the same terminals, answered later, still redraw the open list")
        let later = model.content().rows.first
        #expect(later?.status.hasPrefix("Disconnected 2 minutes ago · ") == true)
        model.registry.stop()
    }

    @Test func theTooltipHoldsTheWholeStatusLine() {
        var terminal = RemoteTerminalListModelFixtures.terminal("t1", creator: .local(client: "batty"), lastOutput: -300)
        terminal.lastControlledAt = RemoteTerminalListModelFixtures.now.addingTimeInterval(-7200)
        func lines(isStale: Bool) -> [String] {
            RemoteTerminalListModel.row(terminal, server: RemoteTerminalListModelFixtures.gordon, access: access(["controlOwn"]), open: [],
                                        isStale: isStale, disconnected: true, projectName: "Website", now: RemoteTerminalListModelFixtures.now)
                .tooltip.components(separatedBy: "\n")
        }
        #expect(lines(isStale: false).first
            == "Disconnected 2 hours ago · last output 5 minutes ago · started 10 minutes ago · Website · Started on gordon (batty)")
        #expect(lines(isStale: true).first == "ID: t1")
    }

    @Test func disconnectedTooltipCarriesIDTagsClientSize() {
        let row = RemoteTerminalListModel.row(
            RemoteTerminalListModelFixtures.terminal("t9", labels: ["batty.name": "build"], tags: ["project.site", "ci"], lastInput: -60),
            server: RemoteTerminalListModelFixtures.gordon, access: access(["controlOwn"]), open: [], disconnected: true, now: RemoteTerminalListModelFixtures.now)
        let lines = row.tooltip.components(separatedBy: "\n")
        #expect(lines.contains("Title: zsh"))
        #expect(lines.contains("ID: t9"))
        #expect(lines.contains("Tags: project.site, ci"))
        #expect(lines.contains("Client: batty"))
        #expect(lines.contains("Size: 120×40"))
        #expect(lines.contains { $0.hasPrefix("Last input: ") })
        #expect(row.accessibilityValue == "ID: t9, Tags: project.site, ci, Client: batty")
        #expect(row.accessibilityLabel.hasPrefix("build, /src, make, on gordon, Disconnected, started "))

        let bare = RemoteTerminalListModel.row(RemoteTerminalListModelFixtures.terminal("t8", client: nil), server: RemoteTerminalListModelFixtures.gordon, access: access(["controlOwn"]),
                                               open: [], now: RemoteTerminalListModelFixtures.now)
        let bareLines = bare.tooltip.components(separatedBy: "\n")
        #expect(bareLines == ["ID: t8", "Size: 120×40"])
        #expect(bare.accessibilityValue == "ID: t8")
    }

    @Test func controlledElsewhereRowOffersObserveFirst() {
        let held = RemoteTerminalListModelFixtures.terminal("t", controller: "Joe's Mac", controlledBy: .device(name: "Joe", keyHash: "dd44"))
        #expect(RemoteTerminalListModel.actions(held, access: access(["controlOwn"]), tabOffers: nil) == [.observe, .openInSplit, .endRemoteTerminal])
        let mine = RemoteTerminalListModelFixtures.terminal("t", controller: "Batty", controlledBy: .device(name: "Batty", keyHash: RemoteTerminalListModelFixtures.me))
        #expect(RemoteTerminalListModel.actions(mine, access: access(["controlOwn"]), tabOffers: nil).first == .control)
        // `belfry control` on this Mac has it.
        var other = mine
        other.controllerStream = RunMemberControlFixtures.otherStream
        #expect(RemoteTerminalListModel.actions(other, access: access(["controlOwn"]), tabOffers: nil) == [.observe, .openInSplit, .endRemoteTerminal])
    }

    // MARK: - Started by a program in one of this Mac's terminals (#1235)

    private static func child(asks: Bool = true, mine: Bool = true, state: TerminalState = .running, parent: String? = "t1") -> TerminalInfo {
        RemoteTerminalStartedFromMineGroupFixtures.child(asks: asks, mine: mine, state: state, parent: parent)
    }

    /// Its row after its action `action` ran.
    private func performed(_ action: RemoteTerminalListModel.Action, on info: TerminalInfo) async throws -> (Recorder, RemoteTerminalListModel.Row) {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        f.device(["controlOwn", "observeOthers"])
        f.terminals([info])
        await model.registry.refresh(pins: ["aa11"])
        let row = try #require(model.content().rows.first)
        #expect(row.actions.contains(action))
        #expect(await model.perform(action, row: row, server: RemoteTerminalListModelFixtures.gordon))
        model.registry.stop()
        return (recorder, row)
    }

    @Test func itsRowOffersObserveFirstAndNeverControl() async throws {
        let (_, row) = try await performed(.observe, on: Self.child())
        #expect(row.needsYou)
        #expect(row.actions == [.observe, .openInSplit, .endRemoteTerminal])
        #expect(row.title(for: .observe) == "Observe")
    }

    @Test func itsRowSaysItWasStartedFromAnotherTerminal() async throws {
        let (_, row) = try await performed(.observe, on: Self.child())
        #expect(row.creator == "Started from another terminal")
        #expect(row.statusLine == "Needs an answer · Started from another terminal · " + row.status)
        #expect(row.accessibilityLabel.hasSuffix(", Started from another terminal"))
        let (_, others) = try await performed(.observe, on: Self.child(mine: false))
        #expect(others.creator == "Started from Joe")
        #expect(others.statusLine == "Needs an answer · " + others.status + " · Started from Joe")
        let (_, plain) = try await performed(.observe, on: Self.child(parent: nil))
        #expect(plain.creator == nil)
    }

    /// Its program chose the command that the server lists, and the title,
    /// so they stand there bare and nothing says that it runs.
    @Test func itsRowClaimsNothingAboutItsCommand() async throws {
        var info = Self.child()
        info.title = "production"
        info.workingDirectory = "/src"
        info.command = "claude"
        let (_, row) = try await performed(.observe, on: info)
        #expect(row.name == "production")
        #expect(row.detail == "/src · claude")
        let own = [row.statusLine, row.tooltip].joined(separator: "\n").lowercased()
        #expect(!own.contains("claude") && !own.contains("runs") && !own.contains("production"))
    }

    /// Its program can set an agent's labels too: the row takes the name from
    /// them, but only the server says who is in control.
    @Test(arguments: [ControllerPolicy.any, .creatorOnly])
    func itsLabelsDoNotSayWhoIsInControl(policy: ControllerPolicy) async throws {
        var info = Self.child()
        info.labels = [RemoteAgentLabels.agentKey: "Brennan", RemoteAgentLabels.nameKey: "deploy"]
        info.controllerPolicy = policy
        let (_, row) = try await performed(.observe, on: info)
        #expect(row.name == "deploy")
        #expect(row.statusLine.hasPrefix("Needs an answer · Started from another terminal · No one in control · Not open here"))
        #expect(!row.accessibilityLabel.contains("Brennan"))
        #expect(row.actions == [.observe, .openInSplit, .endRemoteTerminal])
        info.controller = "MacBook Pro"
        let (_, held) = try await performed(.observe, on: info)
        #expect(held.status.hasPrefix("Controlled from MacBook Pro"))
    }

    @Test func observingItAgreesToTheTab() async throws {
        let (recorder, _) = try await performed(.observe, on: Self.child())
        #expect(recorder.opened.map(\.1) == [.attach(terminalID: "t2", role: .observer)])
        #expect(recorder.agreed == [true])
    }

    @Test func openingItInASplitAgreesToo() async throws {
        let (recorder, _) = try await performed(.openInSplit, on: Self.child())
        #expect(recorder.split.map(\.1) == [.attach(terminalID: "t2", role: .observer)])
        #expect(recorder.agreed == [true])
    }

    @Test(arguments: [RemoteTerminalListModel.Action.observe, .openInSplit])
    func anotherKeysRowGivesNoAgreement(action: RemoteTerminalListModel.Action) async throws {
        #expect(try await performed(action, on: Self.child(mine: false)).0.agreed == [false])
    }

    @Test(arguments: [RemoteTerminalListModel.Action.observe, .openInSplit])
    func aRowWithoutAParentGivesNoAgreement(action: RemoteTerminalListModel.Action) async throws {
        #expect(try await performed(action, on: Self.child(parent: nil)).0.agreed == [false])
    }

    @Test func itsEndedRowGivesNoAgreement() async throws {
        let (recorder, row) = try await performed(.observe, on: Self.child(state: .exited(code: 0)))
        #expect(row.title(for: .observe) == "Show Output")
        #expect(recorder.agreed == [false])
    }

    @Test func oneThatDoesNotAskOpensTheSameWay() async throws {
        let (recorder, row) = try await performed(.observe, on: Self.child(asks: false))
        #expect(!row.needsYou)
        #expect(recorder.opened.map(\.1) == [.attach(terminalID: "t2", role: .observer)])
        #expect(recorder.agreed == [true])
    }

    // MARK: - Agents that a program in one of this Mac's terminals named (#1311)

    private typealias A = RemoteNamedAgentFixtures

    private func agentRow(_ info: TerminalInfo, open: [OpenRemoteTab] = [], needsYou: Bool = false, isStale: Bool = false) -> RemoteTerminalListModel.Row {
        RemoteTerminalListModel.row(info, server: RemoteTerminalListModelFixtures.gordon, access: access(["controlOwn"]), open: open, needsYou: needsYou, isStale: isStale, now: RemoteTerminalListModelFixtures.now)
    }

    @Test func anAgentsRowLeadsWithItsName() {
        var info = A.agent()
        let row = agentRow(info)
        #expect(row.name == "AWS")
        #expect(row.agent == nil)
        #expect(row.detail == "/Developer/AWS · claude: AWS")
        #expect(row.accessibilityLabel == "AWS, /Developer/AWS, claude: AWS, on gordon, Running, last output 12 minutes ago, Started from another terminal")
        #expect(row.tooltip.components(separatedBy: "\n").prefix(2)
            == ["Running · last output 12 minutes ago", "Started from another terminal · started 1 hour ago"])
        #expect(row.tooltip.contains("Size: 120×40"))
        info.description = "AWS"
        #expect(agentRow(info).detail == "/Developer/AWS · make")
        info.description = nil
        #expect(agentRow(info).detail == "/Developer/AWS · make")
    }

    @Test func runningSaysWhenItLastPrinted() {
        #expect(agentRow(A.agent()).statusLine == "Running · last output 12 minutes ago")
        #expect(agentRow(A.agent(lastOutput: 5)).statusLine == "Running · last output just now")
        #expect(agentRow(A.agent(lastOutput: nil)).statusLine == "Running · started 1 hour ago")
        #expect(agentRow(A.agent(state: .exited(code: 1), attention: TerminalAttention(level: .question), controller: "MacBook")).statusLine
            == "Ended (exit 1) · last output 12 minutes ago")
    }

    @Test func anEndedAgentSaysWhenItEnded() {
        let row = agentRow(A.agent(state: .exited(code: 1), ended: -3 * 3600))
        #expect(row.statusLine == "Ended 3 hours ago (exit 1)")
        #expect(row.tooltip.components(separatedBy: "\n").contains("Last output: 12 minutes ago"))
        #expect(agentRow(A.agent(state: .exited(code: 0), ended: 5)).statusLine == "Ended just now (exit 0)")
        #expect(agentRow(A.agent(state: .exited(code: 0), lastOutput: nil, ended: -60)).statusLine == "Ended 1 minute ago (exit 0)")
    }

    @Test func withoutAnEndTheRowReadsAsBefore() {
        let row = agentRow(A.agent(state: .exited(code: 1)))
        #expect(row.statusLine == "Ended (exit 1) · last output 12 minutes ago")
        #expect(!row.tooltip.contains("Last output:"))
        #expect(agentRow(A.agent(ended: -60)).statusLine == "Running · last output 12 minutes ago", "the state says whether it ended")
        var other = RemoteTerminalListModelFixtures.terminal("t1", state: .exited(code: 1), lastOutput: -720)
        other.endedAt = RemoteTerminalListModelFixtures.now.addingTimeInterval(-60)
        let plain = agentRow(other)
        #expect(plain.status == "Ended 1 minute ago (exit 1)")
        #expect(!plain.tooltip.contains("Last output:"))
    }

    @Test(arguments: [(AttentionLevel.question, "Needs an answer"), (.approval, "Needs approval"), (.review, "Ready for review")])
    func eachAttentionLevelHasItsWords(level: AttentionLevel, words: String) {
        #expect(agentRow(A.agent(attention: TerminalAttention(level: level)), needsYou: true).statusLine
            == "\(words) · last output 12 minutes ago")
        let reasoned = A.agent(attention: TerminalAttention(level: level, reason: "push to \u{202E}main?"))
        #expect(agentRow(reasoned, needsYou: true).statusLine == "\(words): push to main? · last output 12 minutes ago")
    }

    @Test func anUnknownLevelNeedsYou() {
        #expect(agentRow(A.agent(attention: TerminalAttention(level: .unknown("urgent"))), needsYou: true).statusLine
            == "Needs you · last output 12 minutes ago")
    }

    private static func reporting(_ body: String, schema: String = RemoteAgentStatus.schema, lastOutput: TimeInterval? = -120, state: TerminalState = .running,
                                  attention: TerminalAttention = .none, controller: String? = nil) -> TerminalInfo {
        var info = A.agent(state: state, lastOutput: lastOutput, attention: attention, controller: controller)
        info.status = TerminalStatus(schema: schema, body: body)
        return info
    }

    private static func busy(_ at: TimeInterval) -> String { RemoteAgentStatusTests.body("busy", at) }
    private static func idle(_ at: TimeInterval) -> String { RemoteAgentStatusTests.body("idle", at) }

    @Test func busyLeadsTheLine() {
        let row = agentRow(Self.reporting(Self.busy(-300), controller: "MacBook Pro"))
        #expect(row.statusLine == "Busy · last output 2 minutes ago · Controlled from MacBook Pro")
        #expect(row.accessibilityLabel.contains("on gordon, Busy, last output 2 minutes ago, "))
        #expect(row.tooltip.components(separatedBy: "\n").prefix(3)
            == [row.statusLine, "Busy and Idle are what the agent reports", "Started from another terminal · started 1 hour ago"])
    }

    @Test func idleSaysSinceWhen() {
        #expect(agentRow(Self.reporting(Self.idle(-125))).statusLine == "Idle · finished 2 minutes ago")
        #expect(agentRow(Self.reporting(Self.idle(-720), controller: "MacBook Pro")).statusLine
            == "Idle · finished 12 minutes ago · last output 2 minutes ago · Controlled from MacBook Pro")
        #expect(agentRow(Self.reporting(#"{"state":"idle"}"#)).statusLine == "Idle · last output 2 minutes ago")
        #expect(agentRow(Self.reporting(#"{"state":"idle"}"#, lastOutput: nil)).statusLine == "Idle · started 1 hour ago")
    }

    @Test func attentionWinsOverBusy() {
        let row = agentRow(Self.reporting(Self.busy(-300), attention: TerminalAttention(level: .approval)), needsYou: true)
        #expect(row.statusLine == "Needs approval · last output 2 minutes ago")
        #expect(!row.tooltip.contains("reports"))
    }

    /// Word for word the row of the same agent without a status.
    @Test func whatIsntAStatusReadsAsWithoutOne() {
        func reads(_ info: TerminalInfo, _ line: String, sourceLocation: SourceLocation = #_sourceLocation) {
            var plain = info
            plain.status = nil
            let row = agentRow(info), without = agentRow(plain)
            #expect(row.statusLine == line, sourceLocation: sourceLocation)
            #expect([row.statusLine, row.tooltip, row.accessibilityLabel] == [without.statusLine, without.tooltip, without.accessibilityLabel], sourceLocation: sourceLocation)
        }
        reads(Self.reporting(Self.busy(-300), schema: "agora.agent/1"), "Running · last output 2 minutes ago")
        reads(Self.reporting(#"{"state":"You control"}"#), "Running · last output 2 minutes ago")
        reads(Self.reporting(Self.busy(-840), lastOutput: -840), "Running · last output 14 minutes ago")
        reads(Self.reporting(Self.busy(-300), state: .exited(code: 1)), "Ended (exit 1) · last output 2 minutes ago")
        reads(Self.reporting(Self.idle(-300), state: .exited(code: 0)), "Ended (exit 0) · last output 2 minutes ago")
    }

    /// Only an agent that its starter named, and only while its server answers.
    @Test func aStatusChangesNoOtherRow() {
        var unnamed = Self.reporting(Self.busy(-300))
        unnamed.labels[RemoteNamedAgent.label] = nil
        let row = agentRow(unnamed)
        #expect(!row.statusLine.contains("Busy") && !row.tooltip.contains("reports"))
        let away = agentRow(Self.reporting(Self.busy(-300)), isStale: true)
        #expect(away.status == "checking\u{2026}")
        #expect(!away.tooltip.contains("reports"))
    }

    /// Neither its labels nor its reason say anything about control.
    @Test func whoControlsIsTheServersWord() {
        let line = "Running · last output 12 minutes ago"
        #expect(!agentRow(A.agent()).accessibilityLabel.contains("Alex"))
        #expect(agentRow(A.agent(controller: "MacBook Pro")).statusLine == line + " · Controlled from MacBook Pro")
        let tab = OpenRemoteTab(pin: "aa11", terminalID: "a1", tabID: UUID(), isController: true)
        #expect(agentRow(A.agent(controller: "Batty"), open: [tab]).statusLine == line + " · You control")
        var held = A.agent(controller: "Batty")
        held.controlledBy = .device(name: "Batty", keyHash: RemoteTerminalListModelFixtures.me)
        held.controllerStream = RunMemberControlFixtures.otherStream
        #expect(agentRow(held).statusLine == line + " · Controlled by another program on this Mac")
        let posing = A.agent(attention: TerminalAttention(level: .question, reason: "why? · You control"))
        #expect(agentRow(posing).statusLine == "Needs an answer: why? - You control · last output 12 minutes ago")
    }

    /// Neither the row nor what VoiceOver says has a part that the program made up.
    @Test func itsDescriptionAndReasonStayOnePart() {
        var info = A.agent(attention: TerminalAttention(level: .question, reason: "why?\u{2028}You control \u{B7} now"))
        info.description = "build \u{B7} You control"
        let row = agentRow(info, needsYou: true)
        #expect(row.detail == "/Developer/AWS · build - You control")
        #expect(row.accessibilityLabel == "AWS, /Developer/AWS, build - You control, on gordon, Needs an answer: why? You control - now, last output 12 minutes ago, Started from another terminal")
        #expect(row.tooltip.components(separatedBy: "\n").first == row.statusLine)
    }

    /// Whichever printed last.
    @Test func rowsKeepTheirPlacesWhateverTheyPrint() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let model = model(f)
        for attention in [TerminalAttention.none, TerminalAttention(level: .question)] {
            for (aws, web) in [(-1.0, -900.0), (-900.0, -1.0)] {
                let rows = await loaded(f, model, [A.agent("1", name: "Website", lastOutput: web, attention: attention), A.agent("2", lastOutput: aws, attention: attention)])
                #expect(rows.map(\.name) == ["AWS", "Website"])
                let others = await loaded(f, model, [A.agent("1", name: nil, lastOutput: web, attention: attention), A.agent("2", name: nil, lastOutput: aws, attention: attention)])
                #expect(others.map(\.terminalID) == ["1", "2"])
            }
        }
        model.registry.stop()
    }

    /// Also how long an agent is busy.
    @Test func agesGoOnWithoutANewList() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        f.now = RemoteTerminalListModelFixtures.now
        let model = model(f, now: { f.now })
        let busy = Self.reporting(Self.busy(-120))
        let ended = A.agent("a2", name: "Lint", state: .exited(code: 0), ended: 60 - 24 * 60 * 60)
        #expect(await loaded(f, model, [busy, ended]).map(\.statusLine) == ["Busy · last output 2 minutes ago", "Ended 23 hours ago (exit 0)"])
        let calls = f.calls.calls.count
        let open = Task { await model.keepAgesCurrent() }
        try #require(await f.clock.waitForSleepers(1))
        nonisolated final class Flag: @unchecked Sendable { var fired = false }
        let flag = Flag()
        withObservationTracking { _ = model.content() } onChange: { flag.fired = true }
        f.now = RemoteTerminalListModelFixtures.now.addingTimeInterval(600)
        #expect(await f.clock.advance(by: .seconds(15)) == 1)
        try #require(await f.clock.waitForSleepers(1))
        #expect(flag.fired)
        #expect(model.content().rows.map(\.statusLine) == ["Running · last output 12 minutes ago", "Ended 1 day ago (exit 0)"])
        #expect(f.calls.calls.count == calls)
        open.cancel()
        #expect(await awaitTaskBounded(open))
        model.registry.stop()
        #expect(f.clock.pendingCount == 0)
    }

    @Test func agentsAreSortedByName() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let rows = await loaded(f, model(f), [
            A.agent("1", name: "Website", lastOutput: -1), A.agent("2", name: "agent 10"), A.agent("3", name: "Agent 9", lastOutput: -900),
            A.agent("5", name: "Twin"), A.agent("4", name: "Twin"), A.agent("0", name: "AAA", state: .exited(code: 0)),
        ])
        #expect(rows.map(\.name) == ["Agent 9", "agent 10", "Twin", "Twin", "Website", "AAA"])
        #expect(rows.map(\.terminalID) == ["3", "2", "4", "5", "1", "0"])
    }

    @Test func itsButtonIsObserve() async throws {
        let (recorder, row) = try await performed(try #require(agentRow(A.agent()).actions.first), on: A.agent())
        #expect(row.primaryAccessibilityLabel == "Observe AWS on gordon")
        #expect(recorder.opened.map(\.1) == [.attach(terminalID: "a1", role: .observer)])
        #expect(recorder.agreed == [true])
        #expect(row.title(for: .endRemoteTerminal) == "End Remote Terminal\u{2026}")
        #expect(agentRow(A.agent(state: .exited(code: 0))).actions == [.observe, .forget])
    }

    @Test func anAgentOffersControlInTheMenuNotOnTheButton() async throws {
        let (recorder, row) = try await performed(.control, on: A.agent())
        #expect(row.actions == [.observe, .control, .openInBackground, .openInSplit, .endRemoteTerminal])
        #expect(row.actions.map(row.title(for:)) == ["Observe", "Control", "Open in Background", "Open in Split", "End Remote Terminal\u{2026}"])
        #expect(recorder.opened.map(\.1) == [.attach(terminalID: "a1", role: .controller)])
        #expect(recorder.agreed == [true], "so the Tab asks before it takes control")
        #expect(agentRow(A.agent(attention: TerminalAttention(level: .question)), needsYou: true).actions.first == .observe)
    }

    private static let watchOnly: [RemoteTerminalListModel.Action] = [.observe, .openInBackground, .openInSplit, .endRemoteTerminal]

    /// Also by this Mac's key without a stream's name: `belfry` may have it.
    @Test(arguments: [TerminalCreator.device(name: "Joe", keyHash: "dd44"), .device(name: "Batty", keyHash: "cc33"), .local(client: "dumont"), nil])
    func heldByAnotherItOffersNoControl(by holder: TerminalCreator?) {
        var held = A.agent(controller: "MacBook Pro")
        held.controlledBy = holder
        #expect(agentRow(held).actions == Self.watchOnly)
    }

    @Test(arguments: [ControllerPolicy.creatorOnly, .unknown("nobody")])
    func creatorOnlyOffersNoControl(policy: ControllerPolicy) {
        var info = A.agent()
        info.controllerPolicy = policy
        #expect(agentRow(info).actions == Self.watchOnly)
    }

    @Test func withoutControlOwnItOffersNone() {
        #expect(RemoteTerminalListModel.actions(A.agent(), access: access([]), tabOffers: nil) == [.observe, .openInBackground, .openInSplit])
        #expect(RemoteTerminalListModel.actions(A.agent(), access: RemoteServerAccess(server: nil, device: nil), tabOffers: nil).isEmpty)
    }

    @Test func anotherTerminalWithAParentStillOffersNone() {
        for info in [Self.child(), A.agent(name: nil), A.agent(mine: false)] {
            let actions = RemoteTerminalListModel.actions(info, access: access(["controlOwn", "observeOthers"]), tabOffers: nil)
            #expect(actions.first == .observe)
            #expect(!actions.contains(.control) && !actions.contains(.openInBackground))
        }
    }

    @Test func openInSplitStillWatches() async throws {
        let (recorder, row) = try await performed(.openInSplit, on: A.agent())
        #expect(row.actions.contains(.control))
        #expect(recorder.split.map(\.1) == [.attach(terminalID: "a1", role: .observer)])
        #expect(recorder.agreed == [true])
    }

    @Test func openInBackgroundKeepsTheListOpen() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [A.agent()]).first)
        #expect(!(await model.perform(.openInBackground, row: row, server: RemoteTerminalListModelFixtures.gordon)))
        #expect(recorder.background == ["aa11/a1"])
        #expect(recorder.opened.isEmpty && recorder.shown.isEmpty)
        model.registry.stop()
    }

    @Test func aTerminalWithoutTheLabelReadsAsBefore() async throws {
        let (_, row) = try await performed(.observe, on: A.agent(name: nil))
        #expect(row.agentName == nil)
        #expect(row.name == "deploy")
        #expect(row.detail == "claude: AWS")
        #expect(row.statusLine == "Started from another terminal · No one in control · Not open here · started 1 hour ago · 120×40")
    }

    @Test func forgetAllEndedIsNotOfferedForAgentsOnly() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let model = model(f)
        _ = await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1"), A.agent()])
        let agent = A.agent(state: .exited(code: 0))
        _ = await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1"), agent])
        #expect(model.content().rows.contains { $0.actions.contains(.forget) })
        #expect(!RemoteTerminalListModel.offersForgetAllEnded(model.content()))
        _ = await loaded(f, model, [RemoteTerminalListModelFixtures.terminal("t1", state: .exited(code: 0)), agent])
        #expect(RemoteTerminalListModel.offersForgetAllEnded(model.content()))
    }

    @Test func anAwayServerKeepsItsAgentsDimmed() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let model = model(f)
        _ = await loaded(f, model, [A.agent(attention: TerminalAttention(level: .question)), A.agent("a2", name: "Lint")])
        f.calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        await model.registry.refresh(pins: ["aa11"])
        #expect(model.content().servers.map(\.status) == [.unreachable(lastSeen: f.now)])
        let rows = model.content().rows
        #expect(rows.map(\.name) == ["AWS", "Lint"])
        #expect(rows.allSatisfy { $0.isStale && $0.status == "checking\u{2026}" })
        model.registry.stop()
    }

    @Test func refreshNotesAccessInTheDirectory() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        f.device(["observeOthers"])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        #expect(f.access == ["aa11"])
    }

    /// Show Tab, wired to the store as in the app (#1149).
    @Test func showTabInAnotherWindowBringsItForward() async throws {
        let (f, _) = await RemoteRelaunch.fixture(listing: [RemoteRelaunch.own("new", inputAt: 90)])
        defer { f.tearDown() }
        let server = try #require(f.store.remoteTerminalRegistry.serverRef(pin: "aa11"))
        let other = f.store.openWindowRuntime(for: WindowID())
        let pane = try #require(other.selectedSession?.focusedTerminalPane)
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "new", role: .observer), channel: FakeRemoteChannel(), clock: TestClock())
        let open = try #require(f.store.openRemoteTerminal(spec, inPaneID: pane.id))
        pane.activeTabID = pane.tabs[0].id
        var activated: [WindowID] = []
        f.store.windowActivationObserver = { activated.append($0.id) }

        for window in [other, f.window] {
            let model = RemoteTerminalListModel.live(store: f.store, window: window)
            let row = try #require(model.content().rows.first { $0.openTabID == open.id })
            #expect(await model.perform(.showTab, row: row, server: server))
            #expect(pane.activeTabID == open.id)
            #expect(activated == (window === other ? [] : [other.id]))
        }
    }
}
