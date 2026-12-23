// SystemClipboardTests.swift

import AppKit
import Foundation
import Synchronization
import Testing
@testable import BattyKit

/// On private pasteboards only.
nonisolated struct SystemClipboardTests {
    /// A read that waits until the test opens it.
    private final class HeldRead: Sendable {
        let started = AsyncMailbox<Bool>()
        private let opened = DispatchSemaphore(value: 0)

        /// Runs on the clipboard's own queue, so blocking it holds nothing else up.
        func run() -> String? {
            started.put(Thread.isMainThread)
            opened.wait()
            return "late"
        }

        func open(_ count: Int = 1) { for _ in 0..<count { opened.signal() } }
    }

    private final class Promise: NSObject, NSPasteboardItemDataProvider, Sendable {
        let held = HeldRead()

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            item.setString(held.run() ?? "", forType: type)
        }
    }

    /// Not `withUniqueName()`: two threads can get the same name from it.
    private static func privatePasteboard() -> NSPasteboard {
        NSPasteboard(name: .init("batty-test-\(UUID().uuidString)"))
    }

    /// What the read answered. One that never ends fails the test instead of hanging it.
    private static func text(of read: Task<String?, Never>) async -> String? {
        await awaitTaskValueBounded(read) ?? nil
    }

    private static func text(from clipboard: SystemClipboard) async -> String? {
        await text(of: Task { await clipboard.readText() })
    }

    @Test func readsAnOrdinaryString() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let clipboard = SystemClipboard(name: pasteboard.name)
        #expect(!clipboard.hasText)
        let before = clipboard.changeCount
        clipboard.write("ls -la")
        #expect(clipboard.hasText)
        #expect(clipboard.changeCount > before)
        #expect(await Self.text(from: clipboard) == "ls -la")
    }

    @Test func aClipboardWithoutTextReadsAsEmpty() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        #expect(await Self.text(from: SystemClipboard(name: pasteboard.name)) == "")
    }

    @Test func contentsReplacedDuringAReadAreABrokenPromise() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let name = pasteboard.name
        let clipboard = SystemClipboard(name: name) { _ in
            NSPasteboard(name: name).clearContents()
            return nil
        }
        #expect(await Self.text(from: clipboard) == nil)
    }

    /// The pasteboard has no text, so only the types could say false.
    @Test func typesAreNotAskedForWhileAReadWaits() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let held = HeldRead()
        let clipboard = SystemClipboard(name: pasteboard.name) { _ in held.run() }
        #expect(!clipboard.hasText)
        let read = Task { await clipboard.readText() }
        #expect(await held.started.next() == false)
        #expect(clipboard.hasText)
        held.open()
        #expect(await Self.text(of: read) == "late")
        #expect(!clipboard.hasText)
    }

    @Test @MainActor func readTextLeavesTheMainThread() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let held = HeldRead()
        let clipboard = SystemClipboard(name: pasteboard.name) { _ in held.run() }
        let read = Task { await clipboard.readText() }
        #expect(await held.started.next() == false)
        held.open()
        #expect(await Self.text(of: read) == "late")
    }

    @Test func aFifthWaitingReadFailsAtOnce() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let held = HeldRead()
        let clipboard = SystemClipboard(name: pasteboard.name) { _ in held.run() }
        var reads: [Task<String?, Never>] = []
        for _ in 0..<SystemClipboard.maximumWaitingReads {
            pasteboard.clearContents()
            reads.append(Task { await clipboard.readText() })
            #expect(await held.started.next() == false)
        }
        pasteboard.clearContents()
        #expect(await Self.text(from: clipboard) == nil)
        held.open(reads.count)
        for read in reads { #expect(await Self.text(of: read) == "late") }
    }

    @Test func sameChangeCountSharesOneRead() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let held = HeldRead()
        let joined = AsyncMailbox<Bool>()
        let clipboard = SystemClipboard(name: pasteboard.name, readString: { _ in held.run() }, didJoin: { joined.put(true) })
        let first = Task { await clipboard.readText() }
        #expect(await held.started.next() == false)
        let second = Task { await clipboard.readText() }
        let third = Task { await clipboard.readText() }
        for _ in 0..<2 { #expect(await joined.next() == true) }
        held.open()
        #expect(await Self.text(of: first) == "late")
        #expect(await Self.text(of: second) == "late")
        #expect(await Self.text(of: third) == "late")
        #expect(held.started.buffered.isEmpty)
    }

    /// The owner of the promise is this process; the gate stands in for the other Mac.
    @Test @MainActor func mainThreadCanQueryWhileAReadWaits() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let promise = Promise()
        let item = NSPasteboardItem()
        item.setDataProvider(promise, forTypes: [.string])
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        let clipboard = SystemClipboard(name: pasteboard.name)
        let read = Task { await clipboard.readText() }
        #expect(await promise.held.started.next() == false)
        #expect(clipboard.hasText)
        #expect(clipboard.changeCount == pasteboard.changeCount)
        promise.held.open()
        #expect(await Self.text(of: read) == "late")
    }
}
