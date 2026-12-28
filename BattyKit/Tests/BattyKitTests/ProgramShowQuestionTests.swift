// ProgramShowQuestionTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import GhosttyTerminal
import Testing

/// The question before a terminal was shown, which nothing asks any more. Goes with its code.
@MainActor
struct ProgramShowQuestionTests {
    typealias Fixture = ProgramShowFixture
    private let f = Fixture(asksTheUser: true)

    private static let notListed = "there is no such terminal, or this Mac may not see it"

    // MARK: - The question

    @Test func theQuestionSaysWhatTheServerSays() async throws {
        try await f.ask(["reason": .string("wants to edit files outside its folder")])
        let question = try #require(f.question)
        #expect(question.title == "A program on cameron wants to show another terminal")
        #expect(question.kind == .show(terminalIDs: ["theirs"]))
        #expect(question.action == .allow)
        let started = Fixture.created.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        #expect(question.rows.map(\.label) == ["Terminal", "Runs", "Folder", "Started", "Opens", "You can", "The program says"])
        #expect(question.rows.map(\.after) == [
            "Claude: website", "/bin/zsh -lic claude", "/srv/website", "\(started), by another program", "In a new Tab beside this one",
            "Type in it", "wants to edit files outside its folder",
        ])
        #expect(question.rows.allSatisfy { $0.before == nil })
        #expect(question.note == "Closing the new Tab doesn't end the terminal. Check what it shows before you type a password or approve anything.")
        #expect(f.offers.offer?.requester == "claude")
        #expect(f.answers.isEmpty)
    }

    @Test func missingValuesAreEmptyAndNoReasonHasNoRow() async throws {
        f.serve([Fixture.terminal(title: "", folder: nil, command: nil, description: nil)])
        try await f.ask(["placement": .string("right")])
        #expect(f.row("Terminal") == "")
        #expect(f.row("Runs") == "")
        #expect(f.row("Folder") == "")
        #expect(f.row("Opens") == "In a new Pane to the right")
        #expect(f.row("The program says") == nil)
    }

    @Test func aFolderInTheServersHomeIsShortened() async throws {
        f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: .live(.controller), home: "/Users/joe"))
        f.serve([Fixture.terminal(folder: "/Users/joe/Developer/website")])
        try await f.ask()
        #expect(f.row("Folder") == "~/Developer/website")
        try f.decline()
        await f.clock.advance(by: .seconds(600))
        f.serve([Fixture.terminal(folder: "/Users/joey/website")])
        try await f.ask()
        #expect(f.row("Folder") == "/Users/joey/website")
    }

    @Test func aTerminalOfThisAppSaysSo() async throws {
        f.store.belfryClientName = "batty-test"
        f.serve([Fixture.terminal(client: "batty-test")])
        try await f.ask()
        #expect(f.row("Started")?.hasSuffix(", by Batty on this Mac") == true)
    }

    /// The client's name says nothing then, also this app's own.
    @Test(arguments: ["batty-test", nil, "belfry"])
    func startedSaysFromWhichTerminal(client: String?) async throws {
        f.store.belfryClientName = "batty-test"
        for (parent, words) in [("asking", ", from this terminal"), ("t-9", ", from another terminal")] {
            f.serve([Fixture.terminal(client: client, parent: parent)])
            try await f.ask()
            #expect(f.row("Started")?.hasSuffix(words) == true)
            #expect(f.row("You can") == "Type in it")
            try f.decline()
            await f.clock.advance(by: .seconds(600))
        }
    }

    /// `belfry create --display` sets the command that Belfry lists, so it is only a claim for a
    /// terminal started on the server.
    @Test func aCommandThatAProgramChoseIsOnlyAClaim() async throws {
        let onServer = [
            Fixture.terminal(command: "claude", parent: "asking"),
            Fixture.terminal(command: "claude", creator: .local(client: "belfry")),
            Fixture.terminal(command: "claude", creator: nil),
        ]
        for terminal in onServer {
            f.serve([terminal], permissions: ["controlOwn", "observeOthers", "observeLocal"])
            try await f.ask()
            #expect(f.row("Says it runs") == "claude")
            #expect(f.row("Runs") == nil)
            try f.decline()
            await f.clock.advance(by: .seconds(600))
        }
        f.serve([Fixture.terminal(command: "claude")])
        try await f.ask()
        #expect(f.row("Runs") == "claude")
        #expect(f.row("Says it runs") == nil)
    }

    static let claims: [(TerminalCreator, String?)] = [
        (.local(client: "batty-test"), "batty-test"), (.device(name: "This Mac", keyHash: "ffee"), "batty-test"),
        (.device(name: "This Mac", keyHash: ProgramShowFixture.myKey), nil),
    ]

    /// A name alone is only a claim.
    @Test(arguments: 0..<3)
    func aProgramThatTakesThisAppsNameIsAnotherProgram(claim: Int) async throws {
        f.store.belfryClientName = "batty-test"
        f.serve([Fixture.terminal(creator: Self.claims[claim].0, client: Self.claims[claim].1)], permissions: ["controlOwn", "observeOthers", "observeLocal"])
        try await f.ask()
        #expect(f.row("Started")?.hasSuffix(", by another program") == true)
    }

    /// A Pane's command may be as long as this, and is shown whole.
    @Test func aCommandAsLongAsAPanesIsShownWhole() async throws {
        let command = "/bin/first " + String(repeating: "x", count: ChannelPane.commandLimit - 16) + " last"
        #expect(command.unicodeScalars.count == ChannelPane.commandLimit)
        f.serve([Fixture.terminal(command: command)])
        try await f.ask()
        #expect(f.row("Runs") == command)
    }

    @Test func aLongCommandIsCutInTheMiddle() async throws {
        f.serve([Fixture.terminal(command: "/bin/first " + String(repeating: "x", count: 5_000) + " last")])
        try await f.ask()
        let runs = try #require(f.row("Runs"))
        #expect(runs.unicodeScalars.count <= ChannelPane.commandLimit)
        #expect(runs.hasPrefix("/bin/first xx"))
        #expect(runs.contains("x…x"))
        #expect(runs.hasSuffix("xx last"))
    }

    /// The server's texts are as untrusted as the program's.
    @Test func hostileFactsAreCleaned() async throws {
        f.serve([Fixture.terminal(folder: "/srv\u{1B}[2J\n/x", command: "a\u{202E}b", description: "one\ntwo\u{200B}")])
        try await f.ask(["reason": .string("line\nnext\u{202E}\u{1B}[31m")])
        #expect(f.row("Terminal") == "onetwo")
        #expect(f.row("Runs") == "ab")
        #expect(f.row("Folder") == "/srv[2J /x")
        #expect(f.row("The program says") == "line next[31m")
    }

    // MARK: - Opening

    @Test func nothingOpensBeforeAllow() async throws {
        try await f.ask()
        #expect(f.question != nil)
        f.tab.remote?.openRequestQuestion()
        f.expectNothingOpened()
        f.offers.closeQuestion()
        f.expectNothingOpened()
        let calls = f.lookups
        f.offers.allow(try #require(f.offers.offer).id)
        // The server is asked again first.
        f.expectNothingOpened()
        await f.lookedUp()
        #expect(f.lookups == calls + 1)
        #expect(f.opened.count == 1)
    }

    /// Moved while the question is open, and while the server is asked again.
    @Test(arguments: [false, true])
    func aTabThatMovedToAnotherSessionTakesItAlong(afterAllow: Bool) async throws {
        try await f.ask()
        if !afterAllow { f.moveTabToFront() }
        f.offers.allow(try #require(f.offers.offer).id)
        if afterAllow { f.moveTabToFront() }
        await f.lookedUp()
        #expect(f.statuses == [.ok])
        #expect(f.pane.tabs.count == 2)
        let tabs = f.front.tree.allPanes[0].tabs
        try #require(tabs.count == 3)
        #expect(tabs[1].id == f.tab.id)
        #expect(tabs[2].remote?.terminalID == "theirs")
    }

    /// The user opened it by hand: during the lookup, during the question or after Allow.
    @Test(arguments: 0..<3)
    func openedByHandMeanwhileItIsNotOpenedTwice(stage: Int) async throws {
        func openByHand() {
            _ = f.pane.addRemoteTab(f.store.remoteTabSpecFactory(Fixture.server, .attach(terminalID: "theirs", role: .observer)), select: false)
        }
        try f.send()
        if stage == 0 { openByHand() }
        await f.lookedUp()
        if stage > 0 {
            if stage == 1 { openByHand() }
            f.offers.allow(try #require(f.offers.offer).id)
            if stage == 2 { openByHand() }
            await f.lookedUp()
        }
        #expect(f.statuses == [.ok])
        #expect(try f.shown().state == "shown")
        #expect(try f.shown().role == "observer")
        #expect(f.opened.count == 1)
    }

    @Test func anotherSessionsTabIsNeverMentionedToTheProgram() async throws {
        let theirs = try #require(f.front.tree.allPanes[0].addRemoteTab(
            f.store.remoteTabSpecFactory(Fixture.server, .attach(terminalID: "theirs", role: .controller)), select: false))
        theirs.remoteBridge?.start()
        theirs.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
        #expect(f.store.remoteInputOwner(pin: Fixture.server.pin, terminalID: "theirs") == .person)
        try await f.ask()
        #expect(f.row("You can") == "Type in it. Control moves here from another Tab on this Mac.")
        try await f.allow()
        let shown = try f.shown()
        #expect(shown.state == "opened")
        #expect(shown.role == "controller")
        #expect(shown.tabID == f.opened.first?.id)
        let text = String(decoding: try #require(f.bytes.first), as: UTF8.self)
        for secret in [theirs.id.uuidString, f.front.id.uuidString, "another Tab", "Other"] { #expect(!text.contains(secret), "\(secret)") }
    }

    // MARK: - Changed before Allow

    private func expectNotOpened(_ why: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(f.statuses == [.failed], sourceLocation: sourceLocation)
        #expect(f.answers.first?.message == why, sourceLocation: sourceLocation)
        #expect(f.tab.remote?.notice != nil, sourceLocation: sourceLocation)
        #expect(!f.offers.isBusy, sourceLocation: sourceLocation)
        f.expectNothingOpened(sourceLocation: sourceLocation)
    }

    nonisolated static let replacements: [TerminalInfo] = [
        ProgramShowFixture.terminal(created: ProgramShowFixture.created.addingTimeInterval(1)),
        ProgramShowFixture.terminal(command: "/bin/zsh -lic other"),
        ProgramShowFixture.terminal(client: "other"),
        ProgramShowFixture.terminal(parent: "asking"),
        ProgramShowFixture.terminal(creator: .device(name: "This Mac 2", keyHash: ProgramShowFixture.myKey)),
    ]

    @Test(arguments: replacements)
    func aTerminalReplacedBeforeAllowDoesNotOpen(_ replacement: TerminalInfo) async throws {
        try await f.ask()
        f.serve([replacement])
        try await f.allow()
        expectNotOpened("that terminal isn't the same one any more")
        #expect(f.tab.remote?.notice == "The terminal wasn't opened: it isn't the one you were asked about any more.")
    }

    @Test func aTerminalThatEndedBeforeAllowDoesNotOpen() async throws {
        try await f.ask()
        f.serve([Fixture.terminal(state: .exited(code: 0))])
        try await f.allow()
        expectNotOpened("that terminal has ended")
        #expect(f.tab.remote?.notice == "The terminal couldn't be opened: it has ended.")
    }

    @Test func aTerminalGoneBeforeAllowDoesNotOpen() async throws {
        try await f.ask()
        f.serve([])
        try await f.allow()
        expectNotOpened(Self.notListed)
        #expect(f.tab.remote?.notice == "The terminal couldn't be opened: cameron doesn't list it any more.")
    }

    @Test func aServerThatDoesNotAnswerAfterAllowOpensNothing() async throws {
        try await f.ask()
        let gate = f.calls.gate("terminals")
        f.offers.allow(try #require(f.offers.offer).id)
        let timer = f.offers.latestLookup?.timer
        #expect(await f.clock.waitForSleepers(1))
        await f.clock.advance(by: RemoteTerminalLookup.limit)
        await timer?.value
        expectNotOpened("couldn't ask the server about it")
        #expect(f.tab.remote?.notice == "The terminal couldn't be opened: cameron didn't answer.")
        gate.put(.success(.terminals([Fixture.terminal()])))
        await f.lookedUp()
        f.expectNothingOpened()
    }

    @Test func aNewTitleBeforeAllowStillOpens() async throws {
        try await f.ask()
        f.serve([Fixture.terminal(title: "vim", folder: "/tmp", description: "Something else")])
        try await f.allow()
        #expect(f.statuses == [.ok])
        #expect(f.opened.count == 1)
    }

    // MARK: - Typing or watching

    @Test func controlTakenBeforeAllowOpensNothingMoreThanWatching() async throws {
        try await f.ask()
        #expect(f.row("You can") == "Type in it")
        f.serve([Fixture.terminal(controller: "MacBook Pro")])
        try await f.allow()
        #expect(try f.shown().role == "observer")
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.role == .observer)
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreedToControl == true)
    }

    /// Control that became free after the question isn't taken: it said watching.
    @Test func aQuestionForWatchingNeverGivesMore() async throws {
        f.serve([Fixture.terminal(controller: "MacBook Pro")])
        try await f.ask()
        #expect(f.row("You can") == "Only watch it: another device controls it")
        f.serve([Fixture.terminal()])
        try await f.allow()
        #expect(try f.shown().role == "observer")
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.role == .observer)
    }

    @Test func watchOnlyIsSaidAndAnswered() async throws {
        try await f.ask(["mode": .string("observe")])
        #expect(f.row("You can") == "Only watch it")
        try await f.allow()
        #expect(try f.shown().role == "observer")
        // Take Control stays the user's to choose.
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreed == true)
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreedToControl == false)
    }

    @Test func aTerminalOfAnotherKeyIsOnlyWatched() async throws {
        f.serve([Fixture.terminal(creator: .device(name: "MacBook", keyHash: "ffee"))])
        try await f.ask()
        #expect(f.row("You can") == "Only watch it: it wasn't started from this Mac")
    }

    @Test func aServerThatCannotKeepControlOfOthersIsOnlyWatched() async throws {
        f.serve([Fixture.terminal()], capabilities: [])
        try await f.ask()
        #expect(f.row("You can") == "Only watch it: Belfry on the server may need an update")
    }

    @Test func withoutControlOwnItIsOnlyWatched() async throws {
        f.serve([Fixture.terminal()], permissions: ["observeOthers"])
        try await f.ask()
        #expect(f.row("You can") == "Only watch it: this Mac may only watch on this server")
    }

    /// The creator is this Mac's key, and the user agrees to this very terminal.
    @Test func aTerminalOnlyItsCreatorControlsCanBeTypedIn() async throws {
        var terminal = Fixture.terminal()
        terminal.controllerPolicy = .creatorOnly
        f.serve([terminal])
        try await f.ask()
        #expect(f.row("You can") == "Type in it")
        try await f.allow()
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreedToControl == true)
    }

    /// Such as `belfry`. The first attach leaves control to it.
    @Test(arguments: [nil, RunMemberControlTests.otherStream])
    func controlOfAnotherProgramOfThisMacIsSaid(stream: String?) async throws {
        var terminal = Fixture.terminal(controller: "This Mac")
        terminal.controllerStream = stream
        terminal.controlledBy = .device(name: "This Mac", keyHash: Fixture.myKey)
        f.serve([terminal])
        try await f.ask()
        #expect(f.row("You can") == "Only watch it: another program on this Mac controls it")
        try await f.allow()
        #expect(try f.shown().role == "observer")
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreedToControl == false)
    }

    /// The server still counts the stream of a Tab closed here, or of before a crash.
    @Test func thisAppsOwnLostStreamKeepsNobodyOut() async throws {
        f.store.belfryClientName = "batty-test"
        var terminal = Fixture.terminal(controller: "This Mac")
        terminal.controlledBy = .device(name: "This Mac", keyHash: Fixture.myKey)
        terminal.controllerStream = ControllerStreamName.of(GatewayStreamName.of(terminalID: terminal.id, client: "batty-test"))
        f.serve([terminal])
        try await f.ask()
        #expect(f.row("You can") == "Type in it")
    }

    /// An agent here types without holding control, so the server calls the terminal free.
    @Test func aTerminalOfAnAgentIsNotTakenOver() async throws {
        f.store.belfryClientName = "batty-test"
        var terminal = Fixture.terminal(client: "batty-test")
        terminal.labels = RemoteAgentLabels.createLabels(name: "build", reason: nil, agent: "claude")
        f.serve([terminal])
        try await f.ask()
        #expect(f.row("You can") == "Only watch it: an agent controls it")
        try await f.allow()
        #expect(try f.shown().role == "observer")
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.role == .observer)
        #expect(f.store.remoteInputOwner(pin: Fixture.server.pin, terminalID: "theirs") == .agent)
    }

    /// Allow then signs in first (`ProgramShowControlTests`).
    @Test func withoutARecentSignInTheQuestionSaysSo() async throws {
        f.requireSignIn()
        #expect(f.store.remoteSignInNeeded(pin: Fixture.server.pin) == nil)
        try await f.ask()
        #expect(f.row("You can") == "Type in it, after you sign in")
        #expect(f.store.remoteSignInNeeded(pin: Fixture.server.pin) != nil)
    }

    // MARK: - Several terminals

    private static func agent(_ id: String, state: TerminalState = .running, command: String = "claude") -> TerminalInfo {
        Fixture.terminal(id, folder: "/srv/\(id)", command: command, state: state, description: "Claude: \(id)", parent: "asking")
    }

    private func ask(_ ids: [String], placement: String? = "right", listed: [TerminalInfo]? = nil, reason: String? = nil) async throws {
        f.serve(listed ?? ids.map { Self.agent($0) })
        var args: [String: ChannelJSON] = ["ids": .array(ids.map { .string($0) })]
        args["placement"] = placement.map { .string($0) }
        args["reason"] = reason.map { .string($0) }
        try await f.ask(args)
    }

    private var openedIDs: [String?] { f.opened.map { $0.remote?.terminalID } }

    @Test func oneRequestOneLookupOneQuestionOneBell() async throws {
        try await ask(["a", "b", "c"], reason: "three agents wait")
        #expect(f.lookups == 1)
        #expect(f.answers.isEmpty)
        let question = try #require(f.question)
        #expect(question.kind == .show(terminalIDs: ["a", "b", "c"]))
        #expect(question.title == "A program on cameron wants to show 3 terminals")
        #expect(question.groups.map(\.title) == ["Claude: a", "Claude: b", "Claude: c"])
        #expect(question.groups.allSatisfy { $0.rows.map(\.label) == ["You can", "Says it runs", "Folder", "Started"] })
        #expect(f.block(1)["You can"] == "Type in it")
        #expect(f.block(1)["Folder"] == "/srv/b")
        #expect(f.block(1)["Started"]?.hasSuffix(", from this terminal") == true)
        #expect(question.rows.map(\.label) == ["Opens", "The program says"])
        #expect(question.rows.map(\.after) == ["In 3 new Panes to the right, one below the other", "three agents wait"])
        #expect(question.note == "Closing a Pane doesn't end its terminal. Check what each one shows before you type a password or approve anything.")
        #expect(f.store.bellFeed.entries.map(\.message) == ["A program on cameron asks to show 3 terminals"])
        f.expectNothingOpened()
    }

    /// Room for two Panes of 8 rows.
    @Test func aLowPaneStacksTheRestAsTabsAsTheQuestionSaid() async throws {
        f.tab.terminal.terminalDidResize(TerminalGridMetrics(columns: 80, rows: 16, widthPixels: 800, heightPixels: 320, cellWidthPixels: 10, cellHeightPixels: 20))
        await awaitTerminalStatePublish { f.tab.terminal.surfaceSize?.rows == 16 }
        try await ask(["a", "b", "c", "d"])
        #expect(f.row("Opens") == "In 2 new Panes to the right, one below the other. The last one has 3 Tabs.")
        try await f.allow()
        #expect(f.session.tree.allPanes.dropFirst().map { $0.tabs.map { $0.remote?.terminalID } } == [["a"], ["b", "c", "d"]])
        #expect(try f.results().map(\.paneID) == [1, 2, 2, 2].map { f.session.tree.allPanes[$0].id })
    }

    @Test func eachBadIDIsNamedAndTheOthersAreAsked() async throws {
        var kind = Self.agent("kind")
        kind.state = .unknown("frozen")
        try await ask(["a", "gone", "ended", "kind"], listed: [Self.agent("a"), Self.agent("ended", state: .exited(code: 1)), kind])
        #expect(f.question?.title == "A program on cameron wants to show another terminal")
        #expect(f.question?.groups.map(\.title) == ["Claude: a", "gone", "ended", "kind"])
        #expect(f.row("Opens") == "In a new Pane to the right")
        #expect((1...3).map { f.block($0) } == [
            ["Not shown": "cameron doesn't list it, or this Mac may not see it"], ["Not shown": "It has ended"],
            ["Not shown": "This version of Batty doesn't know its kind"],
        ])
        try await f.allow()
        #expect(openedIDs == ["a"])
        #expect(f.statuses == [.ok])
        let results = try f.results()
        #expect(results.map(\.terminalID) == ["a", "gone", "ended", "kind"])
        #expect(results.map(\.state) == ["opened", "notShown", "notShown", "notShown"])
        #expect(results.map(\.reason) == [nil, "notListed", "ended", "unknownKind"])
        #expect(results[1].message == ChannelTerminalShow.notListedMessage)
        // The question said so already.
        #expect(f.tab.remote?.notice == nil)
    }

    @Test func oneShownAlreadyIsLeftWhereItIs() async throws {
        try await ask(["a", "asking", "b"], listed: [Self.agent("a"), Self.agent("b"), Self.agent("asking")])
        #expect(f.question?.title == "A program on cameron wants to show 2 terminals")
        #expect(f.block(1) == ["Open already": "In this Session. It stays there, and you can type in it."])
        try await f.allow()
        #expect(openedIDs == ["a", "b"])
        let results = try f.results()
        #expect(results.map(\.state) == ["opened", "shown", "opened"])
        #expect(results[1].tabID == f.tab.id && results[1].paneID == f.pane.id)
    }

    @Test func oneOpenedByHandMeanwhileIsNotOpenedTwice() async throws {
        try await ask(["a", "b"])
        _ = f.pane.addRemoteTab(f.store.remoteTabSpecFactory(Fixture.server, .attach(terminalID: "a", role: .observer)), select: false)
        try await f.allow()
        #expect(openedIDs == ["a", "b"])
        #expect(try f.results().map(\.state) == ["shown", "opened"])
        #expect(try f.results()[0].role == "observer")
    }

    @Test func oneThatEndedBeforeAllowIsNamedAndTheOthersOpen() async throws {
        try await ask(["a", "b", "c"])
        f.serve([Self.agent("a"), Self.agent("b", state: .exited(code: 0))])
        try await f.allow()
        #expect(openedIDs == ["a"])
        #expect(f.session.tree.allPanes.count == 2)
        #expect(try f.results().map(\.reason) == [nil, "ended", "notListed"])
        #expect(f.tab.remote?.notice == "Not opened: Claude: b (it has ended), Claude: c (cameron doesn't list it any more).")
    }

    @Test func aReplacedOneIsNotOpened() async throws {
        try await ask(["a", "b"])
        f.serve([Self.agent("a", command: "other"), Self.agent("b")])
        try await f.allow()
        #expect(openedIDs == ["b"])
        #expect(try f.results()[0].reason == "changed")
        #expect(f.tab.remote?.notice == "Not opened: Claude: a (it isn't the one you were asked about any more).")
    }

    @Test func aServerThatDoesNotAnswerAfterAllowOpensNoneOfThem() async throws {
        try await ask(["a", "b"])
        f.calls.answer("terminals", with: .failure(.belfry(.http(status: 500, message: "no"))))
        try await f.allow()
        #expect(f.statuses == [.failed])
        #expect(f.tab.remote?.notice == "The terminals couldn't be opened: cameron didn't answer.")
        f.expectNothingOpened()
    }

    @Test func declineCountsForEach() async throws {
        try await ask(["a", "ended", "b"], listed: [Self.agent("a"), Self.agent("b"), Self.agent("ended", state: .exited(code: 0))])
        try f.decline()
        f.expectNothingOpened()
        await f.clock.advance(by: .seconds(61))
        for id in ["a", "b", "ended"] { try f.send(["ids": Fixture.ids(id)]) }
        #expect(f.statuses == [.declined, .declined, .declined, .declined])
        #expect(f.lookups == 1)
    }

    @Test func aDeclinedIDIsLeftOutAfterAMinute() async throws {
        try await ask(["a"])
        try f.decline()
        try f.send(["ids": Fixture.ids("a", "b")])
        #expect(f.statuses == [.declined, .declined])
        await f.clock.advance(by: .seconds(61))
        try await ask(["a", "b"])
        #expect(f.block(0) == ["Not shown": "You chose Don't Allow for it less than 10 minutes ago"])
        try await f.allow()
        #expect(openedIDs == ["b"])
        #expect(try f.results(2).map(\.reason) == ["declined", nil])
    }

    @Test func anotherSessionsTabIsNotToldToTheProgram() async throws {
        let theirs = try #require(f.front.tree.allPanes[0].addRemoteTab(
            f.store.remoteTabSpecFactory(Fixture.server, .attach(terminalID: "a", role: .controller)), select: false))
        theirs.remoteBridge?.start()
        theirs.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
        try await ask(["a", "b"])
        #expect(f.block(0)["You can"]?.contains("another Tab on this Mac") == true)
        try await f.allow()
        #expect(openedIDs == ["a", "b"])
        #expect(f.front.tree.allPanes[0].tabs.contains { $0.id == theirs.id })
        let text = String(decoding: try #require(f.bytes.first), as: UTF8.self)
        for secret in [theirs.id.uuidString, f.front.id.uuidString, "another Tab", "Other"] { #expect(!text.contains(secret), "\(secret)") }
    }

    // MARK: - What ends it

    private func open(_ gate: AsyncMailbox<Result<GatewayReply, GatewayCallError>>) async {
        gate.put(.success(.terminals([Fixture.terminal()])))
        await f.lookedUp()
    }

    private func expectOver(_ statuses: [ChannelStatus], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(f.statuses == statuses, sourceLocation: sourceLocation)
        #expect(f.offers.offer == nil, sourceLocation: sourceLocation)
        #expect(!f.offers.isBusy, sourceLocation: sourceLocation)
        #expect(f.store.bellFeed.entries.allSatisfy { $0.seen }, sourceLocation: sourceLocation)
        #expect(f.openedAnywhere <= 0, sourceLocation: sourceLocation)
    }

    @Test func closingTheTabWhileAskedMarksTheRowSeen() async throws {
        try await f.ask()
        #expect(f.store.bellFeed.unseenCount == 1)
        f.store.closeTab(id: f.tab.id)
        expectOver([])
        #expect(f.store.bellFeed.unseenCount == 0)
        #expect(f.clock.pendingCount == 0)
    }

    @Test func turningRequestsOffWhileAskedAnswersOff() async throws {
        try await f.ask()
        f.store.programPolicyChanged(pin: Fixture.server.pin, policy: .never)
        expectOver([.off])
    }

    private func allowGated() async throws -> AsyncMailbox<Result<GatewayReply, GatewayCallError>> {
        try await f.ask()
        let gate = f.calls.gate("terminals")
        f.offers.allow(try #require(f.offers.offer).id)
        #expect(f.offers.isBusy)
        return gate
    }

    @Test func aSecondRequestWhileItOpensIsBusy() async throws {
        let gate = try await allowGated()
        try f.send(["ids": .array([.string("another")])])
        #expect(f.statuses == [.busy])
        await open(gate)
        #expect(f.statuses == [.busy, .ok])
    }

    @Test func closingTheTabAfterAllowOpensNothing() async throws {
        let gate = try await allowGated()
        f.store.closeTab(id: f.tab.id)
        await open(gate)
        expectOver([])
    }

    @Test func turningRequestsOffAfterAllowOpensNothing() async throws {
        let gate = try await allowGated()
        RemoteHostRequestPolicyStore.setProgramPolicy(.never, pin: Fixture.server.pin, defaults: f.testDefaults.defaults)
        f.store.programPolicyChanged(pin: Fixture.server.pin, policy: .never)
        await open(gate)
        expectOver([.off])
    }

    @Test func quittingAfterAllowOpensNothing() async throws {
        let gate = try await allowGated()
        f.store.isQuitting = { true }
        await open(gate)
        expectOver([.failed])
    }

    @Test func turningRemoteTerminalsOffAfterAllowOpensNothing() async throws {
        let gate = try await allowGated()
        f.testDefaults.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        await open(gate)
        expectOver([.failed])
    }

    /// By then it is the user's own click. The program can't be told.
    @Test(arguments: [RemoteConnectionState.reconnecting(attempt: 1), .live(.observer)])
    func losingTheConnectionOrControlAfterAllowStillOpens(_ connection: RemoteConnectionState) async throws {
        let gate = try await allowGated()
        f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: connection))
        await open(gate)
        #expect(f.opened.count == 1)
        #expect(f.answers.isEmpty)
        #expect(!f.offers.isBusy)
    }
}
