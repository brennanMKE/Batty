// TabRuntimeOutputTests.swift

@testable import BattyHostTestSupport
import BattyXPCCore
import Foundation
import GhosttyTerminal
import Testing
@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattyKitTestSupport

/// A screen with no input path, recording which rows were read.
@MainActor
final class FakeTerminalTextSource: TerminalTextSource {
    var hasSurface = true
    var scrollbar: TerminalScrollbar?
    var text: String? = ""
    /// Rows that read as Ghostty reads a row past the screen: empty text.
    var emptyFromRows: Set<Int> = []
    var rejectedRows: Set<Int> = []
    private(set) var readRows: [Int] = []

    func readScreenText(fromRow row: Int) -> String? {
        readRows.append(row)
        if rejectedRows.contains(row) { return nil }
        if emptyFromRows.contains(row) { return "" }
        return text
    }
}

@MainActor
struct TabRuntimeOutputTests {
    private func tab(command: String? = nil, text: String) -> (TabRuntime, FakeTerminalTextSource) {
        let tab = TabRuntime(command: command, commandRunClock: TestClock())
        let source = FakeTerminalTextSource()
        source.text = text
        tab.outputTextSource = source
        return (tab, source)
    }

    private func read(_ tab: TabRuntime, tail: Int = 100) throws -> TabOutputRead {
        try tab.readOutput(tail: tail).get()
    }

    @Test func aPlainTabReadsLive() throws {
        let (tab, source) = tab(text: "$ ls\nfile")
        #expect(try read(tab).lines == ["$ ls", "file"])
        source.text = "$ ls\nfile\n$ pwd\n/tmp"
        #expect(try read(tab, tail: 2).lines == ["$ pwd", "/tmp"])
    }

    @Test func aRunningWrappedTabReadsLive() throws {
        let (tab, _) = tab(command: "make", text: "building\n")
        tab.commandRun.surfaceAttached()
        #expect(try read(tab).lines == ["building"])
    }

    @Test func anExitedWrappedTabDropsTheFooter() throws {
        let (tab, _) = tab(command: "make", text: "error: boom\n\n\(HeldScreenFooter.text)\n")
        let token = try #require(tab.commandExitReport).token
        #expect(tab.commandRun.exitReported(token: token, status: 2))
        #expect(try read(tab).lines == ["error: boom"])
    }

    @Test func anExitedTypedTabKeepsALineMatchingTheFooterText() throws {
        let (tab, _) = tab(text: "echo\n\(HeldScreenFooter.text)")
        tab.commandRun.beginTyped(command: "echo")
        tab.commandRun.willType()
        tab.commandRun.commandFinished(exitCode: 0, durationNanos: 1)
        #expect(try read(tab).lines == ["echo", HeldScreenFooter.text])
    }

    @Test func aTypedTabAfterExitReadsLive() throws {
        let (tab, source) = tab(text: "before")
        tab.commandRun.beginTyped(command: "make")
        tab.commandRun.willType()
        tab.commandRun.commandFinished(exitCode: 0, durationNanos: 1)
        source.text = "before\nafter"
        #expect(try read(tab).lines == ["before", "after"])
    }

    @Test func theReadStartsAtTheComputedRow() throws {
        let (tab, source) = tab(text: "x")
        source.scrollbar = TerminalScrollbar(total: 5_000, offset: 0, len: 50)
        _ = try read(tab, tail: 10)
        #expect(source.readRows == [5_000 - 90])
    }

    @Test func aRejectedReadRetriesFromRowZero() throws {
        let (tab, source) = tab(text: "only")
        source.scrollbar = TerminalScrollbar(total: 5_000, offset: 0, len: 50)
        source.rejectedRows = [4_910]
        #expect(try read(tab, tail: 10).lines == ["only"])
        #expect(source.readRows == [4_910, 0])
    }

    @Test func aStaleRowThatReadsEmptyRetriesFromRowZero() throws {
        let (tab, source) = tab(text: "after clear")
        source.scrollbar = TerminalScrollbar(total: 5_000, offset: 0, len: 50)
        source.emptyFromRows = [4_910]
        #expect(try read(tab, tail: 10).lines == ["after clear"])
        #expect(source.readRows == [4_910, 0])
    }

    /// Nothing runs in it before it has a surface.
    @Test func aNewTabWithoutASurfaceReadsAsEmpty() throws {
        let (tab, source) = tab(text: "x")
        source.hasSurface = false
        #expect(try read(tab) == TabOutputRead(lines: [], truncated: false))
        #expect(source.readRows.isEmpty)
    }

    @Test func aRestoredTabWithoutItsTextHasNotArrived() async throws {
        let transport = FakeTransport()
        let tab = TabRuntime(hostBridgeFactory: HostBridgeFactory { id, inputs in
            HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: transport, mode: .restore)
        })
        let source = FakeTerminalTextSource()
        tab.outputTextSource = source
        source.hasSurface = false
        #expect(tab.readOutput(tail: 10) == .failure(.notShown))
        source.hasSurface = true
        tab.hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        #expect(tab.readOutput(tail: 10) == .failure(.notArrived))
        tab.hostBridge?.resolveRestore(.attach)
        #expect(tab.readOutput(tail: 10) == .failure(.notArrived))
        #expect(source.readRows.isEmpty)
        source.text = "still building"
        transport.emit(.snapshot(Data("still building".utf8)))
        transport.emit(.attached)
        await restoredScreensParsed()
        #expect(try read(tab).lines == ["still building"])
    }

    @Test func aReadRejectedFromRowZeroFails() {
        let (tab, source) = tab(text: "x")
        source.rejectedRows = [0]
        #expect(tab.readOutput(tail: 10) == .failure(.readFailed))
    }

    @Test func aNewTabIsNotOpenedByAgent() {
        #expect(TabRuntime().openedByAgent == false)
        #expect(TabRuntime(command: "make").openedByAgent == false)
    }

    /// `TerminalTextSource` has no input member, so a read cannot type:
    /// the production source forwards only `readScreenText` and
    /// `scrollbar`. A read must not touch delivery state either.
    @Test func readingSendsNoInput() throws {
        let (tab, _) = tab(command: "make", text: "x")
        let before = tab.commandRun.phase
        _ = try read(tab)
        #expect(tab.commandRun.phase == before)
        #expect(tab.startupCommandWaiting == nil)
        #expect(tab.terminal.surface == nil)
    }
}
