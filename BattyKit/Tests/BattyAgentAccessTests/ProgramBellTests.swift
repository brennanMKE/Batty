// ProgramBellTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BattyXPCCore
import Foundation
import GatewayProtocol
import Testing

/// `bell list`, `bell clear` and `bell jump` in a remote terminal.
@MainActor
struct ProgramBellTests {
    private typealias F = ProgramShowFixture

    private let k = ProgramKeyboardFixture()
    private let other: TabRuntime
    private var f: F { k.f }

    /// A second Tab of the server, and one of another server.
    init() {
        other = k.remoteTab("other")
        k.f.pane.tabs += [other, k.remoteTab("far", server: F.otherServer)]
        // Else a row of the Tab in front counts as seen.
        k.window.setWindowVisible(false)
    }

    private func ask(_ verb: ChannelVerb, _ args: [String: ChannelJSON] = [:]) throws -> ChannelAnswer {
        let count = f.answers.count
        try f.send(ChannelRequest.validate(ChannelRequest(verb: verb.rawValue, args: args).encoded()))
        try #require(f.answers.count == count + 1)
        return f.answers[count]
    }

    private func list(_ args: [String: ChannelJSON] = [:]) throws -> ChannelBellFeed {
        try #require(try ask(.bellList, args).result(as: ChannelBellFeed.self))
    }

    /// Later calls are newer.
    private func ring(_ tab: TabRuntime, _ text: String?, at seconds: TimeInterval) {
        let at = Date(timeIntervalSince1970: 1_800_000_000 + seconds)
        if let text { f.store.recordDesktopNotification(forTabID: tab.id, message: text, at: at) } else { f.store.recordBell(forTabID: tab.id, count: 1, at: at) }
    }

    private func isSeen(_ tab: TabRuntime) -> [Bool] { f.store.bellFeed.entries.filter { $0.tabID == tab.id }.map(\.seen) }

    @Test func onlyThisServersRowsAreListed() throws {
        defer { k.close() }
        let front = f.front.tree.allPanes[0]
        let elsewhere = k.remoteTab("elsewhere")
        front.tabs.append(elsewhere)
        ring(f.tab, "Build: 0 errors", at: 1)
        ring(other, nil, at: 2)
        ring(f.before, "SECRET-LOCAL", at: 3)
        ring(f.pane.tabs[4], "SECRET-FAR", at: 4)
        ring(elsewhere, "SECRET-SESSION", at: 5)
        let answer = try ask(.bellList)
        let feed = try #require(answer.result(as: ChannelBellFeed.self))
        #expect(feed.entries.map(\.tabID) == [other.id, f.tab.id])
        #expect(feed.entries.map(\.source) == ["bell", "osc"] && feed.entries.allSatisfy { !$0.seen && $0.paneID == f.pane.id })
        #expect(feed.entries[0].title == nil && feed.entries[1].textWithheld == nil)
        #expect([feed.entries[1].title, feed.entries[1].body].compactMap(\.self).joined(separator: ": ") == "Build: 0 errors")
        #expect(feed.sessionID == f.session.id && feed.omitted == nil)
        #expect(!String(decoding: try #require(f.bytes.last), as: UTF8.self).contains("SECRET"))
        #expect(try ask(.bellList, ["session": .string(f.front.id.uuidString)]).status == .invalid)
    }

    @Test func othersAreOnlyCounted() throws {
        defer { k.close() }
        ring(f.before, "one", at: 1)
        ring(f.after, nil, at: 2)
        #expect(try list() == ChannelBellFeed(entries: [], sessionID: f.session.id, unreadOnly: false, others: 2))
        f.store.markBellSeen(id: try #require(f.store.bellFeed.entries.first).id)
        #expect(try list(["unread": .bool(true)]).others == 1)
    }

    /// A program on this Mac can ring for a Tab of the server. Its text is this Mac's.
    @Test func aTextOfThisMacIsWithheld() throws {
        defer { k.close() }
        _ = f.store.recordCLINotification(tabID: f.tab.id, title: "SECRET", body: "from this Mac", playSound: false)
        let withheld = try list()
        #expect(withheld.entries.map(\.textWithheld) == [true] && withheld.entries[0].title == nil && withheld.entries[0].body == nil)
        let notify = try #require(try ask(.notify, ["title": .string("Tests passed"), "body": .string("12 of 12")]).result(as: NotifyReply.self))
        let given = try #require(try list().entries.first { $0.id == notify.bellID })
        #expect((given.title, given.body) == ("Tests passed", "12 of 12") && given.textWithheld == nil)
    }

    @Test func aPromptsTextIsWithheld() throws {
        defer { k.close() }
        let prompt = PromptRef(pin: "aa11", id: "p-1", serverName: "studio")
        f.store.bellFeed.record(BellFeedEntry(
            id: prompt.entryID, timestamp: Date(timeIntervalSince1970: 1_800_000_000), windowID: k.window.id.value, sessionID: f.session.id,
            paneID: f.pane.id, tabID: f.tab.id, surfaceID: f.tab.id, message: "macOS on studio asks for access to the camera.",
            source: .remote, prompt: prompt))
        let listed = try list().entries
        #expect(listed.map(\.id) == [prompt.entryID])
        #expect(listed.map(\.textWithheld) == [true] && listed.allSatisfy { $0.title == nil && $0.body == nil })
        #expect(!String(decoding: try #require(f.bytes.last), as: UTF8.self).contains("camera"))
    }

    @Test func noFolderOfThisMacIsListed() throws {
        defer { k.close() }
        f.session.titleOverride = false
        f.session.title = "/Users/me/SECRET"
        ring(f.tab, "Done", at: 1)
        #expect(try list().entries.count == 1)
        #expect(!String(decoding: try #require(f.bytes.last), as: UTF8.self).contains("SECRET"))
    }

    /// The oldest rows are left out, and counted.
    @Test func aLongListFits() throws {
        defer { k.close() }
        for number in 1...120 { ring(f.tab, "\(number) " + String(repeating: "\"\u{1F600}", count: 400), at: Double(number)) }
        let answer = try ask(.bellList)
        let feed = try #require(answer.result(as: ChannelBellFeed.self))
        let all = f.store.bellFeed.entries
        #expect(answer.status == .ok && !feed.entries.isEmpty && feed.entries.count < all.count)
        #expect(feed.omitted == all.count - feed.entries.count)
        #expect(feed.entries.map(\.id) == all.prefix(feed.entries.count).map(\.id))
    }

    @Test func clearLeavesOtherRows() throws {
        defer { k.close() }
        for (index, tab) in [f.tab, other, f.before, f.pane.tabs[4]].enumerated() { ring(tab, "row \(index)", at: Double(index)) }
        let one = try ask(.bellClear, ["tab": .string(other.id.uuidString)])
        #expect(one.result(as: ChannelBellsCleared.self) == ChannelBellsCleared(marked: 1, sessionID: f.session.id, tabID: other.id))
        #expect(isSeen(other) == [true] && isSeen(f.tab) == [false])
        #expect(try ask(.bellClear, ["tab": .string(f.before.id.uuidString)]).status == .invalid)
        #expect(try ask(.bellClear).result(as: ChannelBellsCleared.self)?.marked == 1)
        #expect(isSeen(f.tab) == [true] && isSeen(f.before) == [false] && isSeen(f.pane.tabs[4]) == [false])
        #expect(try ask(.bellClear).result(as: ChannelBellsCleared.self)?.marked == 0)
    }

    @Test func jumpFollowsTheFocusRule() throws {
        defer { k.close() }
        ring(other, "Done", at: 1)
        ring(f.before, "newer, of this Mac", at: 2)
        k.holder = .text
        let refused = try ask(.bellJump)
        #expect(refused.status == .failed && f.pane.activeTabID == f.tab.id && isSeen(other) == [false])
        k.holder = nil
        let jump = try #require(try ask(.bellJump).result(as: ChannelBellJump.self))
        #expect(jump.jumped && jump.tabID == other.id && jump.paneID == f.pane.id && jump.sessionID == f.session.id)
        #expect(f.pane.activeTabID == other.id && k.activated == 0)
        #expect(try ask(.bellJump).result(as: ChannelBellJump.self) == ChannelBellJump(jumped: false))
    }

    @Test func jumpMarksOnlyItsOwnTab() throws {
        defer { k.close() }
        ring(f.tab, "first", at: 1)
        ring(f.before, "local", at: 2)
        ring(other, "one", at: 3)
        ring(other, "two", at: 4)
        let newest = f.store.bellFeed.entries[0].id
        #expect(try ask(.bellJump).result(as: ChannelBellJump.self)?.id == newest)
        #expect(isSeen(other) == [true, true] && isSeen(f.tab) == [false] && isSeen(f.before) == [false])
    }

    @Test func jumpCountsAsAFocus() throws {
        defer { k.close() }
        for number in 1...7 {
            f.pane.activeTabID = f.tab.id
            ring(other, "row \(number)", at: Double(number))
            let answer = try ask(.bellJump)
            #expect(answer.status == (number <= 6 ? .ok : .failed), "\(number): \(answer.message ?? "")")
        }
        #expect(isSeen(other).first == false && f.pane.activeTabID == f.tab.id)
    }
}
