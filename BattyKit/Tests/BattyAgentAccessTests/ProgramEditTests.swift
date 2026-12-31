// ProgramEditTests.swift

@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import GatewayProtocol
import Testing

/// What holds for every verb that changes the asking terminal's own Session, or saves it as a Project
/// (`ProgramProjectCreateTests`, `ProgramProjectEditTests`): it is done at once,
/// as in a local terminal, and nothing asks the user (#1339).
@MainActor
struct ProgramEditTests {
    private let f = ProgramChangeFixture()
    private let tab: TabRuntime
    private let mine: SessionRuntime
    private let other: SessionRuntime
    private let store: AppStateStore

    /// The requesting Tab's Session isn't the selected one, and nothing has its default value.
    init() throws {
        tab = f.remoteTab(title: "zsh")
        mine = f.session([f.localTab(), tab])
        other = f.session([f.localTab()], title: "Other")
        store = f.store([other, mine], notifies: true)
        store.windows[0].selectedSessionID = other.id
        f.dress(mine, in: store)
        f.dress(other, in: store)
        mine.setBackgroundOverride(projectBackgroundValue(path: nil))
        _ = try #require(store.setReminder(.tomorrow(hour: 17, minute: 30), note: "call the bank", forSessionID: mine.id))
    }

    private struct State: Equatable {
        var name: String, color: Int, symbol: String?, theme: ThemePair?, background: TerminalBackgroundSettings?
        var isMuted: Bool, reminder: SessionReminder?, titles: [String?]

        @MainActor init(_ session: SessionRuntime) {
            (name, color, symbol, theme) = (session.title, session.colorIndex, session.sessionSymbolName, session.themeOverride)
            (background, isMuted, reminder) = (session.backgroundOverride, session.notificationsMuted, session.reminder)
            titles = session.tree.allPanes.flatMap(\.tabs).map(\.titleOverride)
        }
    }

    /// These change the layout or the focus and nothing of the Session: `ProgramViewTests`, `ProgramFocusTests`,
    /// `ProgramBellTests`, `ProgramTabCloseTests`, `ProgramSessionCloseTests`, `ProgramProjectOpenTests`.
    private nonisolated static let layout: [ChannelVerb] = [.projectOpen, .paneSplit, .paneFocus, .tabFocus, .sessionFocus, .paneHide, .paneShow,
                                                       .bellClear, .bellJump, .tabClose, .sessionClose]
    private nonisolated static let edits = ChannelVerb.allCases.filter { $0.kind == .edit && !$0.savesProject && !layout.contains($0) }

    /// Something that `verb` changes here.
    private func args(_ verb: ChannelVerb) throws -> [String: ChannelJSON] {
        switch verb {
        case .sessionRename: ["name": .string("Help Desk")]
        case .sessionSet: ["color": .string("orange")]
        case .tabRename: ["title": .string("deploy")]
        case .backgroundApply: ["terminal-opacity": .int(80)]
        case .sessionRemind: ["text": .string("check the build"), "in": .string("30m")]
        case .reminderCancel: ["id": .string(try #require(mine.reminder).id.uuidString)]
        default: [:]
        }
    }

    /// `session.unmute` needs a muted Session.
    private func mute(for verb: ChannelVerb) { mine.notificationsMuted = verb == .sessionUnmute }

    private func rename(_ name: String, from tab: TabRuntime? = nil) throws -> ChannelAnswer {
        try f.answer(.sessionRename, ["name": .string(name)], from: tab ?? self.tab, to: store)
    }

    @Test(arguments: edits)
    func eachVerbIsDoneAtOnce(_ verb: ChannelVerb) throws {
        mute(for: verb)
        let (before, others) = (State(mine), State(other))
        let focused = mine.tree.focusedPaneID
        let answer = try f.answer(verb, try args(verb), from: tab, to: store)
        #expect(answer.status == .ok && answer.message == nil)
        guard case .object(let fields)? = answer.result else {
            Issue.record("no result")
            return
        }
        #expect(fields["changed"] == .bool(true))
        #expect(State(mine) != before && State(other) == others)
        #expect(f.answers.count == 1)
        #expect(tab.remote?.notice == nil && store.bellFeed.entries.isEmpty)
        #expect(store.windows[0].selectedSessionID == other.id && mine.tree.focusedPaneID == focused)
    }

    @Test func aWatchingTabChangesNothing() throws {
        for verb in Self.edits {
            mute(for: verb)
            let before = State(mine)
            tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer)))
            try f.send(verb, try args(verb), from: tab, to: store)
            #expect(State(mine) == before && f.answers.isEmpty, "\(verb)")
        }
    }

    @Test func neverChangesNothing() throws {
        for verb in Self.edits {
            mute(for: verb)
            let before = State(mine)
            let request = try ChannelRequest.validate(try ChannelRequest(verb: verb.rawValue, args: try args(verb)).encoded())
            var answers: [ChannelAnswer] = []
            store.receiveProgramRequest(.success(request), from: tab.id, policy: .never) { data in
                if let answer = try? ChannelAnswer.decode(data) { answers.append(answer) }
            }
            #expect(answers.map(\.status) == [.off] && answers.first?.result == nil, "\(verb)")
            #expect(State(mine) == before, "\(verb)")
        }
    }

    @Test func theLimitIsPerServer() async throws {
        let elsewhere = f.remoteTab(ProgramChangeFixture.otherServer)
        mine.tree.allPanes[0].tabs.append(elsewhere)
        for number in 1...30 { #expect(try rename("Name \(number)").status == .ok) }
        await f.clock.advance(by: .seconds(20))
        for number in 31...60 { #expect(try rename("Name \(number)").status == .ok) }
        let refused = try rename("Name 61")
        #expect(refused.status == .failed && refused.result == nil)
        #expect(refused.message == "too many changes from this server; try again in 40 s")
        #expect(mine.title == "Name 60")

        #expect(try rename("From gordon", from: elsewhere).status == .ok)
        #expect(mine.title == "From gordon")
        await f.clock.advance(by: .seconds(39))
        #expect(try rename("Name 62").message == "too many changes from this server; try again in 1 s")
        await f.clock.advance(by: .seconds(1))
        #expect(try rename("Name 63").status == .ok)
        #expect(mine.title == "Name 63")
    }

    @Test func whatChangesNothingDoesNotCount() throws {
        for _ in 0..<40 {
            #expect(try rename("Client work").result(as: ChannelSessionEdit.self)?.changed == false)
            #expect(try f.answer(.sessionSet, ["theme": .string("No Such Theme")], from: tab, to: store).status == .invalid)
        }
        for number in 1...60 { #expect(try rename("Name \(number)").status == .ok) }
        #expect(try rename("Name 61").status == .failed)
        // Also at the limit, what is already so is answered.
        #expect(try rename("Name 60").status == .ok)
    }
}
