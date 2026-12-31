// SystemClipboardTests.swift

import AppKit
import Foundation
import Synchronization
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// On private pasteboards only. One at a time: while a test holds a promise back, the pasteboard
/// server can keep the others waiting, on the few threads that this one needs to go on.
@Suite(.serialized)
nonisolated struct SystemClipboardTests {
    /// A read that waits until the test opens it.
    private final class HeldRead: Sendable {
        let started = AsyncMailbox<Bool>()
        private let opened = DispatchSemaphore(value: 0)

        /// Runs on the clipboard's own queue, so blocking it holds nothing else up.
        func run() -> ClipboardContent? {
            started.put(Thread.isMainThread)
            opened.wait()
            return .text("late")
        }

        func open(_ count: Int = 1) { for _ in 0..<count { opened.signal() } }
    }

    private final class Promise: NSObject, NSPasteboardItemDataProvider, Sendable {
        let held = HeldRead()
        private let string: String

        init(_ string: String = "late") { self.string = string }

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            _ = held.run()
            item.setString(string, forType: type)
        }
    }

    /// Not `withUniqueName()`: two threads can get the same name from it.
    private static func privatePasteboard() -> NSPasteboard {
        NSPasteboard(name: .init("batty-test-\(UUID().uuidString)"))
    }

    /// What the read answered. One that never ends fails the test instead of hanging it.
    private static func content(of read: Task<ClipboardContent?, Never>) async -> ClipboardContent? {
        await awaitTaskValueBounded(read) ?? nil
    }

    private static func content(from clipboard: SystemClipboard) async -> ClipboardContent? {
        await content(of: Task { await clipboard.read() })
    }

    private static func text(of read: Task<ClipboardContent?, Never>) async -> String? {
        guard case .text(let text) = await content(of: read) else { return nil }
        return text
    }

    /// What Finder puts there for each file: its address and its name.
    private static func fileItem(_ path: String, name: String?) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(URL(fileURLWithPath: path).absoluteString, forType: .fileURL)
        if let name { item.setString(name, forType: .string) }
        return item
    }

    private static func text(from clipboard: SystemClipboard) async -> String? {
        await text(of: Task { await clipboard.read() })
    }

    @Test func readsAnOrdinaryString() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let clipboard = SystemClipboard(name: pasteboard.name)
        #expect(!clipboard.hasContent)
        let before = clipboard.changeCount
        clipboard.write("ls -la")
        #expect(clipboard.hasContent)
        #expect(clipboard.changeCount > before)
        #expect(await Self.text(from: clipboard) == "ls -la")
    }

    @Test func aClipboardWithoutTextReadsAsEmpty() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        #expect(await Self.text(from: SystemClipboard(name: pasteboard.name)) == "")
    }

    @Test func aFileCopiedInFinderGivesItsAddress() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects([Self.fileItem("/Users/me/Reports/q3 plan.pdf", name: "q3 plan.pdf")])
        let clipboard = SystemClipboard(name: pasteboard.name)
        #expect(clipboard.hasContent)
        #expect(await Self.content(from: clipboard) == .files([URL(fileURLWithPath: "/Users/me/Reports/q3 plan.pdf")], name: "q3 plan.pdf"))
    }

    /// Finder can give an address by file id, `file:///.file/id=…`.
    @Test func aReferenceToAFileGivesItsPath() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("batty-test-\(UUID().uuidString) a.txt")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let reference = try #require((file as NSURL).fileReferenceURL())
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString(reference.absoluteString, forType: .fileURL)
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        guard case .files(let files, _) = await Self.content(from: SystemClipboard(name: pasteboard.name)) else {
            Issue.record("no file")
            return
        }
        #expect(files.map(\.lastPathComponent) == [file.lastPathComponent])
    }

    @Test func severalFilesKeepTheirOrder() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let paths = ["/z/3.txt", "/a/1.txt", "/m/2.txt"]
        pasteboard.clearContents()
        pasteboard.writeObjects(paths.map { Self.fileItem($0, name: nil) })
        #expect(await Self.content(from: SystemClipboard(name: pasteboard.name)) == .files(paths.map { URL(fileURLWithPath: $0) }, name: nil))
    }

    @Test func aFileWithoutTextCounts() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects([Self.fileItem("/tmp/a.txt", name: nil)])
        #expect(SystemClipboard(name: pasteboard.name).hasContent)
    }

    @Test func aCopiedLinkStaysText() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString("https://example.com/a", forType: .URL)
        item.setString("https://example.com/a", forType: .string)
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        #expect(await Self.content(from: SystemClipboard(name: pasteboard.name)) == .text("https://example.com/a"))
    }

    @Test func textBesideAnImageStaysText() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setData(Data([1, 2, 3]), forType: .png)
        item.setString("a caption", forType: .string)
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        #expect(await Self.content(from: SystemClipboard(name: pasteboard.name)) == .text("a caption"))
    }

    @Test @MainActor func aFilePromiseDoesNotHoldTheMainThread() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let promise = Promise(URL(fileURLWithPath: "/Users/me/late.txt").absoluteString)
        let item = NSPasteboardItem()
        item.setDataProvider(promise, forTypes: [.fileURL])
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        let clipboard = SystemClipboard(name: pasteboard.name)
        let read = Task { await clipboard.read() }
        #expect(await promise.held.started.next() == false)
        #expect(clipboard.hasContent)
        promise.held.open()
        #expect(await Self.content(of: read) == .files([URL(fileURLWithPath: "/Users/me/late.txt")], name: nil))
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
        #expect(!clipboard.hasContent)
        let read = Task { await clipboard.read() }
        #expect(await held.started.next() == false)
        #expect(clipboard.hasContent)
        held.open()
        #expect(await Self.text(of: read) == "late")
        #expect(!clipboard.hasContent)
    }

    @Test @MainActor func readingLeavesTheMainThread() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let held = HeldRead()
        let clipboard = SystemClipboard(name: pasteboard.name) { _ in held.run() }
        let read = Task { await clipboard.read() }
        #expect(await held.started.next() == false)
        held.open()
        #expect(await Self.text(of: read) == "late")
    }

    @Test func aFifthWaitingReadFailsAtOnce() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let held = HeldRead()
        let clipboard = SystemClipboard(name: pasteboard.name, readContent: { _ in held.run() }, afterTurnLimit: { $0() })
        var reads: [Task<ClipboardContent?, Never>] = []
        for _ in 0..<SystemClipboard.maximumWaitingReads {
            pasteboard.clearContents()
            reads.append(Task { await clipboard.read() })
            #expect(await held.started.next() == false)
        }
        pasteboard.clearContents()
        #expect(await Self.text(from: clipboard) == nil)
        held.open(reads.count)
        for read in reads { #expect(await Self.text(of: read) == "late") }
    }

    /// Two reads of one pasteboard at once crash AppKit (#1096).
    @Test func readsOfNewContentTakeTurns() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let held = HeldRead()
        let queued = AsyncMailbox<Bool>()
        let clipboard = SystemClipboard(name: pasteboard.name, readContent: { _ in held.run() }, didJoin: { queued.put(true) }, afterTurnLimit: { _ in })
        let first = Task { await clipboard.read() }
        #expect(await held.started.next() == false)
        var later: [Task<ClipboardContent?, Never>] = []
        for _ in 0..<6 {
            pasteboard.clearContents()
            later.append(Task { await clipboard.read() })
            #expect(await queued.next() == true)
        }
        #expect(held.started.buffered.isEmpty)
        held.open()
        #expect(await Self.text(of: first) == "late")
        #expect(await held.started.next() == false)
        held.open()
        // One read serves them all, and none is refused.
        for read in later { #expect(await Self.text(of: read) == "late") }
        #expect(held.started.buffered.isEmpty)
    }

    @Test func aLateReadLetsTheNextOneStart() async throws {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let held = HeldRead()
        let queued = AsyncMailbox<Bool>()
        let limits = AsyncMailbox<@Sendable () -> Void>()
        let clipboard = SystemClipboard(name: pasteboard.name, readContent: { _ in held.run() }, didJoin: { queued.put(true) }, afterTurnLimit: { limits.put($0) })
        let first = Task { await clipboard.read() }
        #expect(await held.started.next() == false)
        pasteboard.clearContents()
        let second = Task { await clipboard.read() }
        #expect(await queued.next() == true)
        #expect(held.started.buffered.isEmpty)
        let passLimit = try #require(await limits.next())
        passLimit()
        #expect(await held.started.next() == false)
        held.open(2)
        #expect(await Self.text(of: first) == "late")
        #expect(await Self.text(of: second) == "late")
    }

    @Test func sameChangeCountSharesOneRead() async {
        let pasteboard = Self.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let held = HeldRead()
        let joined = AsyncMailbox<Bool>()
        let clipboard = SystemClipboard(name: pasteboard.name, readContent: { _ in held.run() }, didJoin: { joined.put(true) })
        let first = Task { await clipboard.read() }
        #expect(await held.started.next() == false)
        let second = Task { await clipboard.read() }
        let third = Task { await clipboard.read() }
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
        let read = Task { await clipboard.read() }
        #expect(await promise.held.started.next() == false)
        #expect(clipboard.hasContent)
        #expect(clipboard.changeCount == pasteboard.changeCount)
        promise.held.open()
        #expect(await Self.text(of: read) == "late")
    }
}
