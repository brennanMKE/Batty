// BellFeedViewTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The real Bell Feed list, hosted in a window that is never shown. Texts are
/// told apart by their number of characters.
@MainActor
struct BellFeedViewTests {
    private static let markAllRead = "Mark All Read"
    private static let clearRead = "Clear Read"
    private static let editorTitle = "Suggest Better Text"
    private static let ratingItems = ["Good Summary", "Bad Summary", "Suggest Better Text\u{2026}", "Clear Rating"]

    private let testDefaults = TestDefaults()
    private let store: AppStateStore
    private let tabID: UUID

    init() throws {
        store = AppStateStore(notifier: SpyBellNotifier(), preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { false }
        store.bellCaptureWriter = BellCaptureWriter(
            directory: TestTemporaryDirectory.runRoot.appending(path: "bell-feed-view-\(UUID().uuidString)"))
        let session = try #require(store.addSession(title: "Background"))
        store.selectedSessionID = store.sessions[0].id
        tabID = session.focusedPaneAnyKind.activeTabID
    }

    private func notify(_ title: String) {
        store.recordCLINotification(tabID: tabID, title: title, body: nil, playSound: false)
    }

    private func withFeed(_ body: @MainActor (HeaderSnapshot) async throws -> Void) async throws {
        let feed = HeaderSnapshot(BellFeedView(store: store, windowID: store.windows[0].id), size: CGSize(width: 360, height: 420))
        defer { feed.probe.tearDown() }
        await feed.probe.settleConverged()
        try await body(feed)
    }

    @Test func anEmptyFeedSaysSo() async throws {
        try await withFeed { feed in
            await feed.wait { feed.text("No bell events") != nil }
            #expect(feed.text(Self.markAllRead) == nil && feed.text(Self.clearRead) == nil)
        }
    }

    @Test func markAllReadThenClearReadLeavesALaterRow() async throws {
        notify("one")
        notify("second")
        try await withFeed { feed in
            #expect(feed.text(Self.clearRead) == nil, "opening the feed marks nothing read")
            try await feed.press(Self.markAllRead)
            #expect(store.bellFeed.entries.map(\.seen) == [true, true])
            await feed.wait { feed.text(Self.markAllRead) == nil }

            notify("a later one")
            try await feed.press(Self.clearRead)
            #expect(store.bellFeed.entries.map(\.message) == ["a later one"])
            #expect(store.bellFeed.entries.map(\.seen) == [false])
            await feed.wait { feed.text(Self.clearRead) == nil }
        }
    }

    /// The focus can be on a header button.
    @Test func keysWorkWithoutTheListsFocus() async throws {
        for title in ["one", "two", "three"] { notify(title) }
        var jumps: [UUID] = []
        let entries = store.bellFeed.entries.map(\.id)
        let feed = HeaderSnapshot(
            BellFeedView(store: store, windowID: store.windows[0].id, onJump: { jumps.append($0.id) }), size: CGSize(width: 360, height: 420))
        defer { feed.probe.tearDown() }
        await feed.probe.settleConverged()
        let window = feed.probe.window
        #expect(window.makeFirstResponder(nil))
        for (characters, code) in [("\u{F701}", 125), ("\u{F701}", 125), ("\u{F700}", 126), ("\r", 36), ("\r", 36)] as [(String, UInt16)] {
            window.sendEvent(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
        #expect(jumps == [entries[1]])
    }

    @Test(arguments: [true, false])
    func aRowOffersRatingsOnlyWithCaptureOn(capture: Bool) async throws {
        testDefaults.defaults.set(capture, forKey: SettingsPreference.captureBellFeedDataKey)
        notify("rate this entry")
        try await withFeed { feed in
            let titles = try await feed.rowMenu(at: "rate this entry")?.titles ?? []
            #expect(titles == (capture ? Self.ratingItems : []))
        }
    }

    /// Command-Return is the Save button's key and does nothing while it is disabled.
    @Test func blankTextCannotBeSavedAsASuggestion() async throws {
        testDefaults.defaults.set(true, forKey: SettingsPreference.captureBellFeedDataKey)
        notify("rate this entry")
        try await withFeed { feed in
            let window = feed.probe.window
            @MainActor func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
                try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            }
            let save = try key("\r", 36, .command)
            let menu = try #require(try await feed.rowMenu(at: "rate this entry"))
            try menu.choose(Self.ratingItems[2])
            await feed.wait { feed.text(Self.editorTitle) != nil && SessionPickerViewFixtures.textField(in: feed.probe.root) != nil }
            let field = try #require(SessionPickerViewFixtures.textField(in: feed.probe.root))
            #expect(window.makeFirstResponder(field))

            window.sendEvent(try key(" ", 49))
            #expect(field.stringValue == " ", "the text is selected at first")
            // The view takes the text up in a later turn, and a settle can end before it.
            for _ in 0..<5 { await feed.probe.settleConverged() }
            _ = feed.probe.root.performKeyEquivalent(with: save)
            for _ in 0..<5 { await feed.probe.settleConverged() }
            #expect(feed.text(Self.editorTitle) != nil, "blank text was saved")

            // The window isn't key, so SwiftUI can take the focus away in between.
            #expect(window.makeFirstResponder(field))
            window.sendEvent(try key("x", 7))
            #expect(field.stringValue == "x")
            await feed.wait {
                _ = feed.probe.root.performKeyEquivalent(with: save)
                return feed.text(Self.editorTitle) == nil
            }
        }
    }
}
