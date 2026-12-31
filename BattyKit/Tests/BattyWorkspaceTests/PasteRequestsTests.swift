// PasteRequestsTests.swift

@testable import BattyHostTestSupport
import AppKit
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// ⌘V while the clipboard's owner hasn't delivered the text yet (#1096).
@MainActor
struct PasteRequestsTests {
    /// A store whose pastes and replayed keys are written down instead of sent.
    @MainActor
    private final class Fixture {
        let testDefaults = TestDefaults()
        let store: AppStateStore
        let clipboard: FakeClipboard
        let clock = TestClock()
        let requests: PasteRequests
        private(set) var log: [String] = []
        private(set) var tabs: [UUID] = []
        private(set) var announced: [String] = []
        /// The terminal that has the keyboard.
        var keyboard: UUID?
        var isComposing = false

        init(clipboard: FakeClipboard = FakeClipboard(), strictness: PasteStrictness = .never) throws {
            testDefaults.defaults.set(strictness.rawValue, forKey: SettingsPreference.pasteStrictnessKey)
            store = AppStateStore(preferences: testDefaults.defaults)
            self.clipboard = clipboard
            requests = PasteRequests(clipboard: clipboard, clock: clock)
            store.pasteRequests = requests
            requests.sendText = { [weak self] tab, text in
                self?.log.append("paste \(text)")
                self?.tabs.append(tab.id)
            }
            requests.replay = { [weak self] tab, event in
                self?.log.append("\(event.type == .keyDown ? "down" : "up") \(event.characters ?? "")")
                self?.tabs.append(tab.id)
            }
            requests.keyTarget = { [weak self] _ in
                self?.keyboard.map { .init(tabID: $0, isComposing: self?.isComposing ?? false) }
            }
            requests.announce = { [weak self] in self?.announced.append($0) }
            keyboard = try tab.id
        }

        deinit { MainActor.assumeIsolated { testDefaults.tearDown() } }

        var tab: TabRuntime {
            get throws { try #require(store.focusedTerminalTab) }
        }

        func paste() -> Task<Void, Never>? { PasteDispatcher.handlePasteRequest(store: store) }

        /// Both ends of a key; whether the press was held.
        @discardableResult
        func type(_ character: String, keyCode: UInt16 = 0) throws -> Bool {
            let held = requests.hold(try key(character, keyCode: keyCode))
            _ = requests.hold(try key(character, keyCode: keyCode, type: .keyUp))
            return held
        }

        func escape() throws -> Bool { try type("\u{1B}", keyCode: 53) }

        func key(
            _ character: String, keyCode: UInt16 = 0, type: NSEvent.EventType = .keyDown,
            modifiers: NSEvent.ModifierFlags = [], isARepeat: Bool = false
        ) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: modifiers, timestamp: 1, windowNumber: 0, context: nil,
                characters: character, charactersIgnoringModifiers: character, isARepeat: isARepeat, keyCode: keyCode
            ))
        }

        /// Moves time to where the waiting notice is up.
        func passTheNoticeDelay() async {
            await clock.waitForSleepers(1)
            await clock.advance(by: PasteRequests.noticeDelay)
            // The next sleep starts after the notice is set.
            await clock.waitForSleepers(1)
        }

        func passTheLimit() async {
            await clock.advance(by: PasteRequests.limit - PasteRequests.noticeDelay)
            // The sleep that hides the result.
            await clock.waitForSleepers(1)
        }
    }

    @Test func pasteReturnsBeforeTheClipboardAnswers() async throws {
        let fixture = try Fixture()
        let task = try #require(fixture.paste())
        #expect(fixture.requests.isWaiting(tabID: try fixture.tab.id))
        #expect(fixture.log.isEmpty)
        #expect(await fixture.clipboard.started.next() == 1)
        #expect(fixture.log.isEmpty)
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(task)
        #expect(fixture.log == ["paste ls"])
        #expect(!fixture.requests.isWaiting(tabID: try fixture.tab.id))
    }

    @Test func textArrivesInTheTabItStartedIn() async throws {
        let fixture = try Fixture()
        let first = try fixture.tab
        let task = fixture.paste()
        let pane = try #require(fixture.store.sessions[0].focusedTerminalPane)
        let other = pane.addTab()
        #expect(try fixture.tab.id == other.id, "test setup: focus moved to the new Tab")
        _ = fixture.store.sessions[0].tree.splitPane(id: pane.id, direction: .horizontal, isSessionSelected: true)
        _ = fixture.store.openWindowRuntime(for: WindowID())
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(task)
        #expect(fixture.log == ["paste ls"])
        #expect(fixture.tabs == [first.id])
    }

    @Test func aClosedTabGetsNothing() async throws {
        let fixture = try Fixture()
        let tab = try fixture.tab
        _ = try #require(fixture.store.sessions[0].focusedTerminalPane).addTab(select: false)
        let task = fixture.paste()
        await fixture.passTheNoticeDelay()
        fixture.store.windows[0].closeTab(id: tab.id)
        #expect(!fixture.requests.isWaiting(tabID: tab.id))
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(task)
        #expect(fixture.log.isEmpty)
        #expect(tab.clipboardNotice == nil)
        #expect(fixture.announced == [PasteRequests.waitingText])
    }

    @Test func keysTypedMeanwhileFollowThePaste() async throws {
        let fixture = try Fixture()
        let task = fixture.paste()
        #expect(try fixture.type("a"))
        #expect(try fixture.type("\r", keyCode: 36))
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(task)
        #expect(fixture.log == ["paste ls", "down a", "up a", "down \r", "up \r"])
        #expect(try !fixture.type("b"), "nothing waits any more")
    }

    @Test func aReleaseWhosePressWasNotHeldPasses() throws {
        let fixture = try Fixture()
        _ = fixture.paste()
        #expect(!fixture.requests.hold(try fixture.key("v", keyCode: 9, type: .keyUp)))
    }

    @Test func aReleaseInAnotherTabStaysWithItsPress() async throws {
        let fixture = try Fixture()
        let task = fixture.paste()
        #expect(fixture.requests.hold(try fixture.key("a")))
        fixture.keyboard = UUID()
        #expect(fixture.requests.hold(try fixture.key("a", type: .keyUp)))
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(task)
        #expect(fixture.log == ["paste ls", "down a", "up a"])
    }

    @Test func keysForAnotherTabAreNotHeld() throws {
        let fixture = try Fixture()
        _ = fixture.paste()
        fixture.keyboard = UUID()
        #expect(try !fixture.type("a"))
        fixture.keyboard = nil
        #expect(try !fixture.type("a"))
    }

    @Test func commandShortcutsAreNotHeld() throws {
        let fixture = try Fixture()
        _ = fixture.paste()
        #expect(!fixture.requests.hold(try fixture.key("c", modifiers: .command)))
    }

    @Test func escapeCancelsAndIsNotSent() async throws {
        let fixture = try Fixture()
        let tab = try fixture.tab
        let task = fixture.paste()
        await fixture.passTheNoticeDelay()
        try fixture.type("a")
        #expect(fixture.requests.hold(try fixture.key("\u{1B}", keyCode: 53)))
        #expect(fixture.requests.hold(try fixture.key("\u{1B}", keyCode: 53, isARepeat: true)), "a repeat of the same press")
        #expect(fixture.requests.hold(try fixture.key("\u{1B}", keyCode: 53, type: .keyUp)))
        #expect(tab.clipboardNotice?.text == PasteRequests.keysIgnored)
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(task)
        #expect(fixture.log.isEmpty)
        #expect(try !fixture.escape(), "the next Escape is the program's")
    }

    @Test func escapeBeforeTheNoticeFollowsThePaste() async throws {
        let fixture = try Fixture()
        let task = fixture.paste()
        #expect(try fixture.escape())
        #expect(fixture.requests.isWaiting(tabID: try fixture.tab.id))
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(task)
        #expect(fixture.log == ["paste ls", "down \u{1B}", "up \u{1B}"])
    }

    @Test func aRepeatingEscapeDoesNotCancel() async throws {
        let fixture = try Fixture()
        let task = fixture.paste()
        #expect(fixture.requests.hold(try fixture.key("\u{1B}", keyCode: 53)))
        await fixture.passTheNoticeDelay()
        #expect(fixture.requests.hold(try fixture.key("\u{1B}", keyCode: 53, isARepeat: true)))
        #expect(fixture.requests.isWaiting(tabID: try fixture.tab.id))
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(task)
        #expect(fixture.log == ["paste ls", "down \u{1B}", "down \u{1B}"])
    }

    @Test func escapeWithoutHeldKeysSaysNothing() async throws {
        let fixture = try Fixture()
        _ = fixture.paste()
        await fixture.passTheNoticeDelay()
        #expect(try fixture.escape())
        #expect(try fixture.tab.clipboardNotice == nil)
        #expect(fixture.announced == [PasteRequests.waitingText])
    }

    @Test func aKeyStillDownWhenItIsThrownAwayDoesNotRepeat() async throws {
        let fixture = try Fixture()
        _ = fixture.paste()
        await fixture.passTheNoticeDelay()
        #expect(fixture.requests.hold(try fixture.key("\r", keyCode: 36)))
        #expect(try fixture.escape())
        #expect(fixture.requests.hold(try fixture.key("\r", keyCode: 36, isARepeat: true)))
        #expect(fixture.requests.hold(try fixture.key("\r", keyCode: 36, type: .keyUp)))
        #expect(try !fixture.type("\r", keyCode: 36))
    }

    @Test func escapeWithNothingWaitingReachesTheTerminal() throws {
        #expect(try !Fixture().escape())
    }

    @Test func escapeDuringCompositionIsNotACancel() async throws {
        let fixture = try Fixture()
        _ = fixture.paste()
        await fixture.passTheNoticeDelay()
        fixture.isComposing = true
        #expect(try !fixture.escape())
        #expect(fixture.requests.isWaiting(tabID: try fixture.tab.id))
    }

    @Test func twoQuickPastesPasteTwice() async throws {
        let fixture = try Fixture()
        let first = fixture.paste()
        try fixture.type(" ", keyCode: 49)
        let second = fixture.paste()
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(first)
        await awaitTaskBounded(second)
        #expect(fixture.log == ["paste ls", "down  ", "up  ", "paste ls"])
        #expect(fixture.clipboard.reads == 1)
    }

    @Test func twoQuickCopiesArePastedInOrder() async throws {
        let fixture = try Fixture()
        let first = fixture.paste()
        #expect(await fixture.clipboard.started.next() == 1)
        fixture.clipboard.copy()
        let second = fixture.paste()
        #expect(await fixture.clipboard.started.next() == 2)
        fixture.clipboard.deliver("two")
        await awaitTaskBounded(second)
        #expect(fixture.log.isEmpty, "the first text isn't there yet")
        fixture.clipboard.deliver("one", for: 1)
        await awaitTaskBounded(first)
        #expect(fixture.log == ["paste one", "paste two"])
    }

    @Test func pasteAgainAfterTheNoticeDoesNothing() async throws {
        let fixture = try Fixture()
        let task = fixture.paste()
        await fixture.passTheNoticeDelay()
        _ = fixture.paste()
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(task)
        #expect(fixture.log == ["paste ls"])
        #expect(fixture.clipboard.reads == 1)
    }

    @Test func pasteAgainAfterANewCopyReplacesTheWaitingOne() async throws {
        let fixture = try Fixture()
        let old = fixture.paste()
        #expect(await fixture.clipboard.started.next() == 1)
        await fixture.passTheNoticeDelay()
        try fixture.type("a")
        fixture.clipboard.copy()
        let new = fixture.paste()
        #expect(try fixture.tab.clipboardNotice?.text == PasteRequests.keysIgnored)
        fixture.clipboard.deliver("old", for: 1)
        fixture.clipboard.deliver("new")
        await awaitTaskBounded(old)
        await awaitTaskBounded(new)
        #expect(fixture.log == ["paste new"])
    }

    @Test func noNoticeWhenTheTextComesInTime() async throws {
        let fixture = try Fixture()
        let task = fixture.paste()
        await fixture.clock.waitForSleepers(1)
        #expect(await fixture.clock.advance(by: .milliseconds(490)) == 0)
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(task)
        #expect(fixture.log == ["paste ls"])
        #expect(try fixture.tab.clipboardNotice == nil)
        #expect(fixture.announced.isEmpty)
        #expect(fixture.clock.pendingCount == 0)
    }

    @Test func noticeAfterHalfASecond() async throws {
        let fixture = try Fixture()
        let task = fixture.paste()
        await fixture.passTheNoticeDelay()
        #expect(try fixture.tab.clipboardNotice?.text == PasteRequests.waitingText)
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(task)
        #expect(try fixture.tab.clipboardNotice == nil)
        #expect(fixture.announced == [PasteRequests.waitingText])
    }

    @Test func limitDropsThePasteAndTheHeldKeys() async throws {
        let fixture = try Fixture()
        let tab = try fixture.tab
        let task = fixture.paste()
        await fixture.passTheNoticeDelay()
        try fixture.type("a")
        await fixture.passTheLimit()
        #expect(tab.clipboardNotice?.text == "\(PasteRequests.notArrived) \(PasteRequests.keysIgnored)")
        #expect(!fixture.requests.isWaiting(tabID: tab.id))
        fixture.clipboard.deliver("ls")
        await awaitTaskBounded(task)
        #expect(fixture.log.isEmpty)
        let hide = fixture.requests.noticeTasks[tab.id]
        await fixture.clock.advance(by: PasteRequests.resultDuration)
        await awaitTaskBounded(hide)
        #expect(tab.clipboardNotice == nil)
    }

    @Test func aBrokenPromiseSaysThatNothingWasPasted() async throws {
        let fixture = try Fixture()
        let task = fixture.paste()
        fixture.clipboard.deliver(nil)
        await awaitTaskBounded(task)
        #expect(fixture.log.isEmpty)
        #expect(try fixture.tab.clipboardNotice?.text == PasteRequests.notArrived)
    }

    @Test func aClipboardWithoutTextStartsNoRead() throws {
        let fixture = try Fixture(clipboard: FakeClipboard(hasContent: false))
        #expect(fixture.paste() == nil)
        #expect(fixture.clipboard.reads == 0)
        #expect(try !fixture.type("a"))
    }

    @Test func aCopiedFilePastesItsQuotedPath() async throws {
        let fixture = try Fixture()
        let task = fixture.paste()
        fixture.clipboard.deliver(content: .files([URL(fileURLWithPath: "/Users/me/it's q3.pdf")], name: "it's q3.pdf"))
        await awaitTaskBounded(task)
        #expect(fixture.log == ["paste '/Users/me/it'\\''s q3.pdf' "])
    }

    @Test func severalFilesPasteAsADropDoes() async throws {
        let fixture = try Fixture()
        let files = ["/z/3 c.txt", "/a/1.txt", "/m/2.txt"].map { URL(fileURLWithPath: $0) }
        let task = fixture.paste()
        fixture.clipboard.deliver(content: .files(files, name: nil))
        await awaitTaskBounded(task)
        #expect(fixture.log == ["paste '/z/3 c.txt' '/a/1.txt' '/m/2.txt' "])
        #expect(fixture.log == ["paste \(FilePathInsertion.dropped(files))"])
    }

    /// The pastes that asked, in `tabID`, while `body` ran.
    private func questions(in tabID: UUID, during body: () async throws -> Void) async rethrows -> [PendingPaste] {
        nonisolated(unsafe) var asked: [PendingPaste] = []
        let observer = NotificationCenter.default.addObserver(forName: .battyRequestPaste, object: nil, queue: nil) { note in
            if let paste = note.userInfo?["paste"] as? PendingPaste { asked.append(paste) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await body()
        return asked.filter { $0.tabID == tabID }
    }

    @Test func aFileNameWithALineEndAsks() async throws {
        let fixture = try Fixture(strictness: .alwaysOnMultiline)
        let asked = try await questions(in: fixture.tab.id) {
            let task = fixture.paste()
            fixture.clipboard.deliver(content: .files([URL(fileURLWithPath: "/tmp/a\nb")], name: "a\nb"))
            await awaitTaskBounded(task)
        }
        #expect(asked.map(\.text) == ["'/tmp/a\nb' "])
        #expect(fixture.log.isEmpty)
    }

    @Test func windowsLineEndsOpenTheQuestion() async throws {
        let fixture = try Fixture(strictness: .alwaysOnMultiline)
        let asked = try await questions(in: fixture.tab.id) {
            let task = fixture.paste()
            fixture.clipboard.deliver("echo a\r\necho b")
            await awaitTaskBounded(task)
        }
        #expect(asked.map(\.lineCount) == [2])
        #expect(asked.map(\.text) == ["echo a\r\necho b"])
        #expect(fixture.log.isEmpty)
    }

    @Test func multiLineTextAsksInTheTabsWindow() async throws {
        let fixture = try Fixture(strictness: .alwaysOnMultiline)
        let tab = try fixture.tab
        let asked = try await questions(in: tab.id) {
            let task = fixture.paste()
            try fixture.type("\r", keyCode: 36)
            fixture.clipboard.deliver("a\nb")
            await awaitTaskBounded(task)
        }.map(\.tabID)
        #expect(asked == [tab.id])
        #expect(fixture.log.isEmpty)
        #expect(tab.clipboardNotice?.text == PasteRequests.keysIgnored)
        #expect(!fixture.requests.isWaiting(tabID: tab.id))
    }

    @Test func confirmGoesToTheStartingTab() throws {
        let fixture = try Fixture()
        let first = try fixture.tab
        let other = try #require(fixture.store.sessions[0].focusedTerminalPane).addTab()
        #expect(try fixture.tab.id == other.id, "test setup: focus moved to the new Tab")
        PasteDispatcher.confirm(PendingPaste(text: "a\nb", tabID: first.id), store: fixture.store)
        #expect(fixture.tabs == [first.id])
        fixture.store.windows[0].closeTab(id: first.id)
        PasteDispatcher.confirm(PendingPaste(text: "a\nb", tabID: first.id), store: fixture.store)
        #expect(fixture.log == ["paste a\nb"])
    }
}
