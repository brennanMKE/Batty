// ProgramTabCloseTests.swift

@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import GatewayProtocol
import Testing

/// `tab close` in a remote terminal, for any Tab of its server in its Session. The user types in the
/// asking Tab, which has a Tab of this Mac on each side.
@MainActor
struct ProgramTabCloseTests {
    private typealias F = ProgramShowFixture

    private let k = ProgramKeyboardFixture()
    private var f: F { k.f }

    private func ask(_ id: String? = nil, force: Bool = false) throws -> ChannelAnswer {
        var args: [String: ChannelJSON] = [:]
        if let id { args["tab"] = F.ids(id) }
        if force { args["force"] = .bool(true) }
        let count = f.answers.count
        try f.send(ChannelRequest.validate(ChannelRequest(verb: "tab.close", args: args).encoded()))
        try #require(f.answers.count == count + 1)
        return f.answers[count]
    }

    private var tabs: [UUID] { f.session.tree.allPanes.flatMap(\.tabs).map(\.id) }

    /// Only disconnects, also what this terminal opened: ending that is the server's business.
    @Test(arguments: [nil, "asking"])
    func closingEndsNoTerminal(openedFor: String?) throws {
        defer { k.close() }
        let other = k.remoteTab("other", openedFor: openedFor)
        f.pane.tabs.append(other)
        let answer = try ask("other")
        #expect(answer.status == .ok)
        #expect(answer.result(as: ChannelTabClosed.self) == ChannelTabClosed(tabID: other.id, paneClosed: false, sessionClosed: false))
        #expect(tabs == [f.before.id, f.tab.id, f.after.id] && f.pane.activeTabID == f.tab.id)
        #expect(f.calls.received.buffered.allSatisfy { !["terminate", "forceTerminate"].contains($0.kind) })
    }

    @Test func aLocalTabIsTheSameAsAnUnknownOne() throws {
        defer { k.close() }
        let before = tabs
        let unknown = try ask(UUID().uuidString)
        #expect(unknown.status == .invalid && unknown.field == "tab")
        for id in [f.before.id, try #require(f.front.tree.allPanes[0].tabs.first).id] {
            let answer = try ask(id.uuidString, force: true)
            #expect((answer.status, answer.field) == (unknown.status, unknown.field) && answer.message == unknown.message)
        }
        #expect(tabs == before)
    }

    @Test func aTabOfAnotherServerIsInvalid() throws {
        defer { k.close() }
        let (far, elsewhere) = (k.remoteTab("far", server: F.otherServer), k.remoteTab("elsewhere"))
        f.pane.tabs.append(far)
        f.front.tree.allPanes[0].tabs.append(elsewhere)
        for id in ["far", far.id.uuidString, "elsewhere", elsewhere.id.uuidString] {
            let answer = try ask(id, force: true)
            #expect(answer.status == .invalid && answer.field == "tab", "\(id)")
        }
        #expect(tabs.contains(far.id) && f.front.tree.allPanes[0].tabs.count == 2)
    }

    /// The close ends the stream that the answer goes out on.
    @Test func selfIsAnsweredFirst() throws {
        defer { k.close() }
        f.pane.tabs = [k.remoteTab("other"), f.tab]
        var wasThere: Bool?
        f.onAnswer = { [f] in wasThere = f.pane.tabs.contains { $0 === f.tab } }
        let answer = try ask()
        #expect(wasThere == true && answer.status == .ok)
        #expect(answer.result(as: ChannelTabClosed.self)?.tabID == f.tab.id)
        #expect(!tabs.contains(f.tab.id) && tabs.count == 1)
    }

    /// Also one whose Session changed between the answer and the close, and an older helper, which
    /// can't say whether an answer went out.
    @Test func anUnsentAnswerClosesNothing() throws {
        defer { k.close() }
        f.pane.tabs = [k.remoteTab("other"), f.tab]
        f.delivers = false
        #expect(try ask().status == .ok)
        #expect(tabs.contains(f.tab.id))

        f.delivers = nil
        let refused = try ask()
        #expect(refused.status == .failed && refused.message == AppStateStore.programCloseUnconfirmed)
        #expect(tabs.contains(f.tab.id))

        f.delivers = true
        f.onAnswer = { [f] in f.pane.tabs[0] = f.before }
        #expect(try ask().status == .ok)
        #expect(tabs == [f.before.id, f.tab.id], "the next Tab is one of this Mac by now")
    }

    /// Whatever has the focus next, wherever the user types now.
    @Test(arguments: [true, false])
    func theFocusNeverGoesToAnotherComputer(isActive: Bool) throws {
        defer { k.close() }
        k.isActive = isActive
        func refused(_ what: Comment) throws {
            let before = tabs
            let answer = try ask(force: true)
            #expect(answer.status == .failed && answer.message == AppStateStore.programTypingMoves, what)
            #expect(tabs == before, what)
        }
        try refused("the next Tab of the Pane is one of this Mac")
        f.pane.tabs = [k.remoteTab("far", server: F.otherServer), f.tab]
        try refused("the next Tab is on another server")
        f.pane.tabs = [k.remoteTab("next"), f.tab]
        k.holder = .text
        try refused("a text field has the keys")
        k.holder = nil

        f.pane.tabs = [f.tab]
        try refused("the next Session shows a terminal of this Mac")
        let local = try #require(f.session.tree.splitPane(id: f.pane.id, direction: .horizontal, tabs: [k.localTab()], isSessionSelected: false))
        f.session.tree.focusedPaneID = f.session.tree.allPanes[0].id
        try refused("the next Pane shows a terminal of this Mac")

        let other = k.remoteTab("other")
        local.tabs = [other]
        local.activeTabID = other.id
        k.holder = .text
        try refused("a text field has the keys, and a terminal would get them")
        k.holder = .terminal(tabID: f.before.id)
        f.front.tree.allPanes[0].tabs.append(f.before)
        try refused("a terminal of this Mac has the keys")
        k.holder = nil
        #expect(try ask().result(as: ChannelTabClosed.self)?.paneClosed == true)
        #expect(tabs == [other.id])
    }

    /// An agent whose Session the user doesn't look at, beside a Tab of this Mac.
    @Test func inASessionBehindAnotherNoKeysMove() throws {
        defer { k.close() }
        k.window.selectedSessionID = f.front.id
        k.holder = .text
        #expect(try ask().status == .ok)
        #expect(tabs == [f.before.id, f.after.id] && k.window.selectedSessionID == f.front.id)
    }

    /// Behind another Tab nothing gets the focus.
    @Test func aTabBehindAnotherClosesBesideLocalOnes() throws {
        defer { k.close() }
        let other = k.remoteTab("other")
        f.pane.tabs = [f.before, other, f.tab]
        #expect(try ask(other.id.uuidString).status == .ok)
        #expect(tabs == [f.before.id, f.tab.id] && f.pane.activeTabID == f.tab.id)
    }

    @Test func aRunningCommandNeedsForce() throws {
        defer { k.close() }
        let other = k.remoteTab("other")
        other.needsConfirmCloseOverride = true
        f.pane.tabs.append(other)
        #expect(try ask("other").status == .failed)
        #expect(tabs.contains(other.id))
        #expect(try ask("other", force: true).status == .ok)
        #expect(!tabs.contains(other.id))
    }

    @Test func theLastTabStays() throws {
        defer { k.close() }
        f.pane.tabs = [f.tab]
        k.window.removeSession(id: f.front.id)
        let answer = try ask(force: true)
        #expect(answer.status == .failed && answer.message == "refusing to close the app's last tab")
        #expect(tabs == [f.tab.id])
    }
}
