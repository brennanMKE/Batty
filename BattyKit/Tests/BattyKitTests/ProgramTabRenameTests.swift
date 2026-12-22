// ProgramTabRenameTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `tab.rename` from a program in a remote terminal.
@MainActor
struct ProgramTabRenameTests {
    private let f = ProgramChangeFixture()

    @Test func renamesTheRequestingTab() throws {
        let tab = f.remoteTab(title: "zsh")
        let beside = f.remoteTab(title: "beside")
        let store = f.store([f.session([beside, tab])])
        try f.send(.tabRename, ["title": .string("deploy")], from: tab, to: store)
        let question = try #require(try f.question(tab))
        #expect(question.title == "A program on cameron wants to rename this Tab")
        #expect(question.tabID == tab.id)
        #expect(question.rows == [.init(label: "Name", before: "zsh", after: "deploy")])
        #expect(tab.titleOverride == "zsh")
        try f.allow(tab)
        #expect(tab.titleOverride == "deploy")
        #expect(beside.titleOverride == "beside")
        #expect(store.windows[0].sessions[0].title == "Client work")
        #expect(f.answers.map(\.result) == [.object(["tabID": .string(tab.id.uuidString), "changed": .bool(true), "title": .string("deploy")])])

        let again = try f.answer(.tabRename, ["title": .string("deploy")], from: tab, to: store)
        #expect(again.result(as: ChannelTabEdit.self) == ChannelTabEdit(tabID: tab.id, changed: false, title: "deploy"))

        try f.send(.tabRename, ["reset": .bool(true)], from: tab, to: store)
        #expect(try f.question(tab)?.rows == [.init(label: "Name", before: "deploy", after: "", isAutomatic: true)])
        try f.allow(tab)
        #expect(tab.titleOverride == nil)
        #expect(f.answers.last?.result == .object(["tabID": .string(tab.id.uuidString), "changed": .bool(true)]))
        #expect(try f.answer(.tabRename, ["reset": .bool(true)], from: tab, to: store).result(as: ChannelTabEdit.self)?.changed == false)
    }

    @Test func anotherTabOnTheServerIsNamedInTheTitle() throws {
        let tab = f.remoteTab(title: "zsh")
        let beside = f.remoteTab(title: "logs")
        let store = f.store([f.session([tab, beside])])
        try f.send(.tabRename, ["title": .string("deploy"), "tab": .string(beside.id.uuidString)], from: tab, to: store)
        let question = try #require(try f.question(tab))
        #expect(question.title == "A program on cameron wants to rename another Tab in this Session")
        #expect(question.rows == [.init(label: "Name", before: "logs", after: "deploy")])
        #expect(try f.offers(beside).offer == nil)
        try f.allow(tab)
        #expect(beside.titleOverride == "deploy")
        #expect(tab.titleOverride == "zsh")
    }

    @Test func aLocalTabOrOneOnAnotherServerIsInvalid() throws {
        let tab = f.remoteTab()
        let local = f.localTab()
        let elsewhere = f.remoteTab(ProgramChangeFixture.otherServer, title: "gordon")
        let far = f.remoteTab(title: "far")
        let store = f.store([f.session([tab, local, elsewhere]), f.session([far], title: "Other")])
        for id in [local.id, elsewhere.id, far.id, UUID()] {
            let answer = try f.answer(.tabRename, ["title": .string("a"), "tab": .string(id.uuidString)], from: tab, to: store)
            #expect(answer.status == .invalid && answer.field == "tab")
        }
        #expect(local.titleOverride == nil && elsewhere.titleOverride == "gordon" && far.titleOverride == "far")
    }

    @Test func aClosedTargetAnswersFailed() throws {
        let tab = f.remoteTab()
        let beside = f.remoteTab(title: "logs")
        let mine = f.session([tab, beside])
        let store = f.store([mine])
        try f.send(.tabRename, ["title": .string("deploy"), "tab": .string(beside.id.uuidString)], from: tab, to: store)
        mine.tree.allPanes[0].removeTab(id: beside.id)
        #expect(f.answers.isEmpty)
        try f.allow(tab)
        #expect(f.answers.map(\.status) == [.failed])
        #expect(tab.titleOverride == nil)
    }

    /// An agent animates its terminal's title while it works, so an Allow that needed the old
    /// title to be still the same would never come in time.
    @Test func aTitleThatChangesByItselfDoesNotStopAllow() throws {
        let tab = f.remoteTab()
        let store = f.store([f.session([tab])])
        tab.terminalTitle = "* working"
        try f.send(.tabRename, ["title": .string("deploy")], from: tab, to: store)
        #expect(try f.question(tab)?.rows == [.init(label: "Name", before: "* working (automatic)", after: "deploy", isLive: true)])
        tab.terminalTitle = "+ working"
        try f.allow(tab)
        #expect(tab.titleOverride == "deploy")
        #expect(f.answers.map(\.status) == [.ok])
    }

    @Test func aTitleTheUserChoseMeanwhileAsksAgain() throws {
        let tab = f.remoteTab()
        let store = f.store([f.session([tab])])
        tab.terminalTitle = "* working"
        try f.send(.tabRename, ["title": .string("deploy")], from: tab, to: store)
        store.renameTab(tab, to: "mine")
        try f.allow(tab)
        #expect(tab.titleOverride == "mine")
        #expect(f.answers.isEmpty)
        #expect(try f.question(tab)?.rows == [.init(label: "Name", before: "mine", after: "deploy")])
    }

    @Test func theDescriptionOnTheServerFollows() async throws {
        let channel = FakeRemoteChannel()
        channel.reply(RemoteDescriptionTests.serving())
        let tab = f.remoteTab(channel: channel)
        let store = f.store([f.session([tab])])
        try f.send(.tabRename, ["title": .string("deploy")], from: tab, to: store)
        #expect(!channel.calls.buffered.contains(where: RemoteDescriptionTests.isUpdate))
        try f.allow(tab)
        guard case .updateDescription(_, let id, let description)? = await channel.calls.next(where: RemoteDescriptionTests.isUpdate) else {
            Issue.record("no update")
            return
        }
        #expect(id == "t1")
        #expect(description == "deploy")
    }

    @Test func aDescriptionIsShownAndAResetClearsIt() throws {
        let tab = f.remoteTab()
        let store = f.store([f.session([tab])])
        tab.remote?.apply(RemoteTerminalSnapshot(
            terminalID: "t1", connection: .live(.controller), metadata: TerminalMetadata(description: "nightly build")))
        try f.send(.tabRename, ["reset": .bool(true)], from: tab, to: store)
        #expect(try f.question(tab)?.rows == [.init(label: "Name", before: "nightly build", after: "", isAutomatic: true)])
    }

    /// Whoever made the terminal named it, so it is neither Batty's choice nor a title that
    /// changes by itself.
    @Test func anAgentsNameIsChosenAndCompared() throws {
        let tab = f.remoteTab()
        let store = f.store([f.session([tab])])
        func setAgent(_ name: String, description: String? = nil) {
            tab.remote?.apply(RemoteTerminalSnapshot(
                terminalID: "t1", connection: .live(.controller), metadata: TerminalMetadata(description: description),
                control: AgentTerminalFixture.control(RemoteAgentLabels(name: name, reason: nil, agent: "claude"))))
        }
        setAgent("deploy-agent")
        try f.send(.tabRename, ["title": .string("deploy")], from: tab, to: store)
        #expect(try f.question(tab)?.rows == [.init(label: "Name", before: "deploy-agent", after: "deploy")])
        setAgent("build-agent")
        try f.allow(tab)
        #expect(f.answers.isEmpty && tab.titleOverride == nil)
        #expect(try f.question(tab)?.rows == [.init(label: "Name", before: "build-agent", after: "deploy")])
        try f.allow(tab)
        #expect(tab.titleOverride == "deploy")

        // A reset brings the agent's name back.
        try f.send(.tabRename, ["reset": .bool(true)], from: tab, to: store)
        #expect(try f.question(tab)?.rows == [.init(label: "Name", before: "deploy", after: "build-agent")])
        try f.allow(tab)
        #expect(TabTitleFormatter.chipTitle(for: tab) == "build-agent")
    }

    /// An agent's name hides the terminal's description on the server, which a rename also replaces.
    @Test func aHiddenDescriptionHasItsOwnRow() throws {
        let tab = f.remoteTab()
        let store = f.store([f.session([tab])])
        tab.remote?.apply(RemoteTerminalSnapshot(
            terminalID: "t1", connection: .live(.controller), metadata: TerminalMetadata(description: "Runs the iOS build"),
            control: AgentTerminalFixture.control()))
        try f.send(.tabRename, ["title": .string("deploy")], from: tab, to: store)
        #expect(try f.question(tab)?.rows == [.init(label: "Name", before: "ios-build", after: "deploy"),
                                              .init(label: "Description", before: "Runs the iOS build", after: "deploy")])
        try f.offers(tab).withdraw()
        try f.send(.tabRename, ["reset": .bool(true)], from: tab, to: store)
        #expect(try f.question(tab)?.rows == [.init(label: "Description", before: "Runs the iOS build", after: "")])
    }

    @Test func twoTabsWithOneTitleAreTwoQuestions() throws {
        let tab = f.remoteTab()
        let one = f.remoteTab(title: "zsh")
        let two = f.remoteTab(title: "zsh")
        let store = f.store([f.session([tab, one, two])])
        var questions: [RemoteRequestQuestion] = []
        for target in [one, two] {
            try f.send(.tabRename, ["title": .string("deploy"), "tab": .string(target.id.uuidString)], from: tab, to: store)
            questions.append(try #require(try f.question(tab)))
            try f.offers(tab).withdraw()
        }
        #expect(questions[0].title == questions[1].title && questions[0].rows == questions[1].rows)
        #expect(questions[0] != questions[1])
        #expect(!questions[0].asksTheSame(as: questions[1]))
    }
}
