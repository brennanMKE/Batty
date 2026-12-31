// ProgramSessionCloseTests.swift

@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import GatewayProtocol
import Testing

/// `session close` in a remote terminal: only its own Session, and only if all of it is of its server.
@MainActor
struct ProgramSessionCloseTests {
    private typealias F = ProgramShowFixture

    private let k = ProgramKeyboardFixture()
    private var f: F { k.f }

    /// The asking Tab alone in its Session, and a Session of the same server before it.
    init() {
        k.f.pane.tabs = [k.f.tab]
        let next = k.remoteTab("next")
        k.f.front.tree.allPanes[0].tabs = [next]
        k.f.front.tree.allPanes[0].activeTabID = next.id
    }

    private func ask(_ args: [String: ChannelJSON] = [:]) throws -> ChannelAnswer {
        let count = f.answers.count
        try f.send(ChannelRequest.validate(ChannelRequest(verb: "session.close", args: args).encoded()))
        try #require(f.answers.count == count + 1)
        return f.answers[count]
    }

    private var isOpen: Bool { k.window.sessions.contains { $0 === f.session } }

    private func addView(_ source: PaneSource) throws -> PaneRuntime {
        let made = f.session.tree.splitPane(
            id: f.pane.id, direction: .horizontal, kind: .systemMetrics,
            contentFactory: { _ in RemoteViewUnavailablePaneContent(kind: .systemMetrics, server: F.server) }, source: source,
            movesFocus: false, isSessionSelected: false)
        return try #require(made)
    }

    @Test func closingEndsNoTerminal() throws {
        defer { k.close() }
        let view = try addView(.server(F.server))
        f.pane.tabs.append(k.remoteTab("other", openedFor: "asking"))
        let ids = f.pane.tabs.map(\.id)
        var wasOpen: Bool?
        f.onAnswer = { [k, f] in wasOpen = k.window.sessions.contains { $0 === f.session } }
        let answer = try ask()
        #expect(answer.status == .ok && wasOpen == true && !isOpen)
        #expect(answer.result(as: ChannelSessionClosed.self)
            == ChannelSessionClosed(sessionID: f.session.id, closedPaneIDs: [f.pane.id, view.id], closedTabIDs: ids))
        #expect(k.window.selectedSessionID == f.front.id && k.activated == 0)
        #expect(f.calls.received.buffered.allSatisfy { !["terminate", "forceTerminate"].contains($0.kind) })
    }

    /// It says that there are others, not what they are.
    @Test(arguments: ["local", "server", "hidden"])
    func aMixedSessionIsNotClosed(other: String) throws {
        defer { k.close() }
        switch other {
        case "server": f.pane.tabs.append(k.remoteTab("far", server: F.otherServer))
        case "hidden":
            let pane = try #require(f.session.tree.splitPane(id: f.pane.id, direction: .vertical, tabs: [f.before], isSessionSelected: false))
            f.session.tree.focusedPaneID = f.session.tree.allPanes[0].id
            pane.isHidden = true
        default: f.pane.tabs.append(f.before)
        }
        let answer = try ask(["force": .bool(true)])
        #expect(answer.status == .failed && answer.message == AppStateStore.programSessionIsMixed && isOpen)
    }

    @Test func aSessionWithAViewOfThisMacIsNotClosed() throws {
        defer { k.close() }
        for source in [PaneSource.thisMac, .server(F.otherServer)] {
            let view = try addView(source)
            let answer = try ask(["force": .bool(true)])
            #expect(answer.status == .failed && answer.message == AppStateStore.programSessionIsMixed && isOpen)
            _ = f.session.tree.removePane(id: view.id)
        }
        #expect(try ask().status == .ok)
    }

    @Test func theFocusNeverGoesToAnotherComputer() throws {
        defer { k.close() }
        f.front.tree.allPanes[0].tabs = [f.before]
        let answer = try ask(["force": .bool(true)])
        #expect(answer.status == .failed && answer.message == AppStateStore.programTypingMoves && isOpen)
        f.front.tree.allPanes[0].tabs = [k.remoteTab("next")]
        k.holder = .text
        #expect(try ask().message == AppStateStore.programTypingMoves)
        #expect(isOpen, "a text field has the keys")
        // Behind another Session nothing gets the focus.
        k.window.selectedSessionID = f.front.id
        #expect(try ask().status == .ok)
        #expect(!isOpen && k.window.selectedSessionID == f.front.id)
    }

    /// Its window closes with it, and macOS chooses the next one.
    @Test func aWindowsLastSessionNeedsTheServerInEveryOther() throws {
        defer { k.close() }
        let second = f.store.openWindowRuntime(for: WindowID())
        k.window.removeSession(id: f.front.id)
        #expect(try ask().message == AppStateStore.programTypingMoves)
        #expect(isOpen)
        second.sessions[0].tree.allPanes[0].tabs = [k.remoteTab("there")]
        second.sessions[0].tree.allPanes[0].activeTabID = second.sessions[0].tree.allPanes[0].tabs[0].id
        #expect(try ask().status == .ok)
        #expect(!isOpen)
    }

    @Test func anotherSessionIsInvalid() throws {
        defer { k.close() }
        for id in [f.front.id, UUID()] {
            let answer = try ask(["session": .string(id.uuidString), "force": .bool(true)])
            #expect(answer.status == .invalid && answer.field == "session")
        }
        #expect(k.window.sessions.count == 2)
    }

    @Test func anUnsentAnswerClosesNothing() throws {
        defer { k.close() }
        f.delivers = false
        #expect(try ask().status == .ok)
        f.delivers = nil
        #expect(try ask().message == AppStateStore.programCloseUnconfirmed)
        #expect(isOpen)
    }

    /// The user moved a Tab in, or the asking one to another Session, after the answer.
    @Test(arguments: [true, false])
    func onlyWhatTheAnswerNamesCloses(added: Bool) throws {
        defer { k.close() }
        let front = f.front.tree.allPanes[0]
        f.onAnswer = { [k, f] in
            if added { return f.pane.tabs.append(k.remoteTab("late")) }
            f.pane.tabs = [k.remoteTab("left")]
            front.tabs.append(f.tab)
        }
        #expect(try ask().status == .ok)
        #expect(k.window.sessions.count == 2)
    }

    @Test func theLastSessionStays() throws {
        defer { k.close() }
        k.window.removeSession(id: f.front.id)
        let answer = try ask(["force": .bool(true)])
        #expect(answer.status == .failed && answer.message == "refusing to close the app's last session" && isOpen)
    }
}
