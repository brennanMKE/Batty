// ProgramClipboardTests.swift

import AppKit
@testable import BattyKit
import Foundation
import GhosttyTerminal
import Testing

/// A program's OSC 52 read, through the real libghostty and Batty's own
/// wiring, from a clipboard that answers when the test says so (#1096).
@MainActor
@Suite(.serialized)
final class ProgramClipboardTests {
    private let testDefaults = TestDefaults()

    @MainActor deinit { testDefaults.tearDown() }

    private nonisolated static let query = "\u{1B}]52;c;?\u{1B}\\"
    /// The terminal answers this at once, so its answer ends each wait.
    private nonisolated static let probe = "\u{1B}[5n"
    private nonisolated static let probeAnswer = "\u{1B}[0n"

    private nonisolated static func reply(_ text: String) -> String {
        "\u{1B}]52;c;\(Data(text.utf8).base64EncodedString())\u{1B}\\"
    }

    private final class Rig {
        let store: AppStateStore
        let session: SessionRuntime
        let tab: TabRuntime
        let clipboard = FakeClipboard()
        let program: InMemoryTerminalSession
        private let sent: AsyncMailbox<Data>
        private let view: AppTerminalView
        private let window: NSWindow

        init(policy: String?, defaults: TestDefaults) async throws {
            if let policy { defaults.defaults.set(policy, forKey: SettingsPreference.clipboardReadKey) }
            store = AppStateStore(preferences: defaults.defaults)
            store.pasteRequests = PasteRequests(clipboard: clipboard, clock: TestClock())
            session = try #require(store.addSession(title: "Clipboard"))
            tab = try #require(session.focusedPaneAnyKind.activeTab)
            let sent = AsyncMailbox<Data>()
            self.sent = sent
            program = InMemoryTerminalSession(write: { sent.put($0) }, resize: { _ in })
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = NSView(frame: window.contentLayoutRect)
            view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
            view.delegate = tab.terminalDelegate
            view.configuration = TerminalSurfaceOptions(backend: .inMemory(program))
            view.controller = tab.terminal.controller
            window.contentView?.addSubview(view)
            let terminal = tab.terminal
            await awaitTerminalStatePublish(maxTurns: 200) { terminal.surfaceSize != nil }
            try #require(tab.terminal.surfaceSize != nil, "no surface in the unit host")
            store.wireClipboardConfirmation(for: tab)
        }

        /// Program output, parsed, with the requests in it handed to Batty.
        func output(_ text: String) {
            program.receive(Data(text.utf8))
            #expect(program.waitForPendingOutput())
            tab.terminal.controller.tick()
        }

        /// What the terminal sent to its program since the last call.
        func answers() async throws -> String {
            output(ProgramClipboardTests.probe)
            return try await String(next(upTo: ProgramClipboardTests.probeAnswer).dropLast(ProgramClipboardTests.probeAnswer.count))
        }

        func next(upTo end: String) async throws -> String {
            var data = Data()
            while !String(decoding: data, as: UTF8.self).hasSuffix(end) {
                data.append(try #require(await sent.next(), "the terminal sent only \(String(decoding: data, as: UTF8.self).debugDescription)"))
            }
            return String(decoding: data, as: UTF8.self)
        }

        /// What was sent and not taken yet.
        var sentText: String { String(decoding: sent.buffered.reduce(Data(), +), as: UTF8.self) }

        func replaceSurface() async throws {
            view.controller = nil
            let old = tab.terminal.surfaceSize
            view.controller = tab.terminal.controller
            let terminal = tab.terminal
            await awaitTerminalStatePublish(maxTurns: 200) { terminal.surfaceSize != nil }
            try #require(terminal.surfaceSize != nil, "no new surface, before it \(String(describing: old))")
        }

        func closeSurface() {
            view.controller = nil
            view.removeFromSuperview()
            window.contentView = nil
        }
    }

    /// What the program gets once the clipboard's owner has delivered. The
    /// answer itself is the signal.
    private func delivered(_ rig: Rig, _ content: ClipboardContent?) async throws -> String {
        rig.clipboard.deliver(content: content)
        return try await rig.next(upTo: "\u{1B}\\")
    }

    @Test func neverRefusesWithoutTouchingTheClipboard() async throws {
        let rig = try await Rig(policy: nil, defaults: testDefaults)
        defer { rig.closeSurface() }

        rig.output(Self.query)
        #expect(try await rig.answers() == Self.reply(""))
        #expect(rig.clipboard.isUntouched)
        #expect(rig.session.pendingClipboardConfirmation == nil)
    }

    @Test func askTouchesTheClipboardOnlyAfterAllow() async throws {
        let rig = try await Rig(policy: "ask", defaults: testDefaults)
        defer { rig.closeSurface() }

        rig.output(Self.query)
        let question = try #require(rig.session.pendingClipboardConfirmation)
        #expect(try await rig.answers() == "")
        #expect(rig.clipboard.isUntouched)

        rig.session.answerPendingClipboardConfirmation(question, allow: true)
        try #require(await rig.clipboard.started.next() == 1, "the clipboard was never read")
        #expect(try await delivered(rig, .text("copied")) == Self.reply("copied"))
        #expect(rig.clipboard.reads == 1)
    }

    /// The terminal goes on while the other Mac hasn't sent the text.
    @Test func anAllowedReadWaitsOffTheMainThread() async throws {
        let rig = try await Rig(policy: "allow", defaults: testDefaults)
        defer { rig.closeSurface() }

        rig.output(Self.query)
        try #require(await rig.clipboard.started.next() == 1, "the clipboard was never read")
        #expect(try await rig.answers() == "")
        #expect(try await delivered(rig, .text("from the other Mac")) == Self.reply("from the other Mac"))
    }

    @Test func aBrokenPromiseGivesTheProgramAnEmptyAnswer() async throws {
        let rig = try await Rig(policy: "allow", defaults: testDefaults)
        defer { rig.closeSurface() }

        rig.output(Self.query)
        try #require(await rig.clipboard.started.next() == 1, "the clipboard was never read")
        #expect(try await delivered(rig, nil) == Self.reply(""))
    }

    @Test func copiedFilesGiveTheSameTextAsAPaste() async throws {
        let rig = try await Rig(policy: "allow", defaults: testDefaults)
        defer { rig.closeSurface() }
        let file = URL(fileURLWithPath: "/tmp/q3 plan.pdf")

        rig.output(Self.query)
        try #require(await rig.clipboard.started.next() == 1, "the clipboard was never read")
        #expect(try await delivered(rig, .files([file], name: "q3 plan.pdf")) == Self.reply(FilePathInsertion.dropped([file])))
    }

    @Test func aRemoteProgramGetsAFilesName() async {
        let clipboard = FakeClipboard()
        let file = URL(fileURLWithPath: "/tmp/q3 plan.pdf")
        clipboard.deliver(content: .files([file], name: "q3 plan.pdf"))
        let texts = AsyncMailbox<String?>()
        ProgramClipboard(clipboard: clipboard, isRemote: true).readText { texts.put($0) }
        #expect(await texts.next() == "q3 plan.pdf")
    }

    /// The question was for a terminal that is gone, and so is its request.
    @Test func aYesForAReplacedSurfaceReadsNothing() async throws {
        let rig = try await Rig(policy: "ask", defaults: testDefaults)
        defer { rig.closeSurface() }

        rig.output(Self.query)
        let question = try #require(rig.session.pendingClipboardConfirmation)
        try await rig.replaceSurface()
        _ = try await rig.answers()
        question.decide(true)
        #expect(try await rig.answers() == "")
        #expect(rig.clipboard.isUntouched)

        // The new surface asks for itself.
        rig.session.cancelPendingClipboardConfirmation(question)
        rig.output(Self.query)
        let next = try #require(rig.session.pendingClipboardConfirmation)
        rig.session.answerPendingClipboardConfirmation(next, allow: true)
        try #require(await rig.clipboard.started.next() == 1, "the clipboard was never read")
        #expect(try await delivered(rig, .text("copied")) == Self.reply("copied"))
    }

    /// The Tab's surface is gone when the text comes: its program's terminal
    /// gets nothing, and libghostty isn't called with the freed request.
    @Test func textForAClosedTabGoesNowhere() async throws {
        let rig = try await Rig(policy: "allow", defaults: testDefaults)
        rig.output(Self.query)
        try #require(await rig.clipboard.started.next() == 1, "the clipboard was never read")
        rig.closeSurface()

        let texts = AsyncMailbox<String?>()
        ProgramClipboard(clipboard: rig.clipboard, isRemote: false).readText { texts.put($0) }
        try #require(await rig.clipboard.started.next() == 1, "the clipboard was never read")
        rig.clipboard.deliver("SECRET")
        // Both reads resume on the main actor, the Tab's first.
        #expect(await texts.next() == "SECRET")
        #expect(!rig.sentText.contains(Data("SECRET".utf8).base64EncodedString()))
    }
}
