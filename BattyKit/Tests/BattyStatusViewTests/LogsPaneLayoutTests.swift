// LogsPaneLayoutTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct LogsPaneLayoutTests {
    private static let predicate = "subsystem == \"com.example\""
    private static let rowHeight: CGFloat = 30

    // MARK: - Rows

    /// The texts drawn in a row `width` wide, from left to right.
    private func rowTexts(_ width: CGFloat, process: String = "com.apple.WebKit.Networking") async -> [HeaderSnapshot.TextItem] {
        let entry = LogsEntry(
            time: Date(timeIntervalSince1970: 1_700_000_000), level: "default", subsystem: "com.apple.network", category: "connection",
            process: process, pid: 12345,
            message: "nw_connection_report_state_with_handler_on_nw_queue [C12] reporting state ready to the client of this connection, again")
        let row = LogsEntryLine(entry: entry, history: LogsHistoryMenu(state: .hidden) { _ in })
        let snapshot = HeaderSnapshot(row, size: CGSize(width: width, height: Self.rowHeight))
        await snapshot.probe.settleConverged()
        defer { snapshot.probe.tearDown() }
        let rowBottom = snapshot.texts.map(\.frame.minY).min().map { $0 + 14 } ?? 0
        return snapshot.texts.filter { $0.frame.minY < rowBottom }.sorted { $0.frame.minX < $1.frame.minX }
    }

    @Test(arguments: [(390, 0.4), (520, 0.5), (700, 0.48), (1100, 0.5)] as [(CGFloat, CGFloat)])
    func aLogRowShowsItsTimeAndMostOfTheRowIsTheMessage(_ width: CGFloat, _ share: CGFloat) async throws {
        let texts = await rowTexts(width)
        #expect(texts.first?.isTruncated == false, "\(texts)")
        #expect(texts.dropFirst().first?.isTruncated == false, "the level: \(texts)")
        let message = try #require(texts.last)
        #expect(message.frame.width >= width * share, "\(texts)")
        #expect(message.frame.maxX <= width + 1, "\(texts)")
        for (left, right) in zip(texts, texts.dropFirst()) { #expect(left.frame.maxX <= right.frame.minX + 1, "\(texts)") }
    }

    @Test func aShortProcessNameTakesNoExtraSpace() async throws {
        let short = try #require(await rowTexts(520, process: "zsh").last)
        let long = try #require(await rowTexts(520).last)
        #expect(short.frame.minX < long.frame.minX)
        #expect(short.frame.width > long.frame.width)
    }

    @Test func theOriginAppearsFrom640Points() async {
        #expect(await rowTexts(639).count == 4)
        #expect(await rowTexts(640).count == 5)
    }

    // MARK: - Header

    /// A Pane whose stream ended, so that it shows Restart.
    private func endedContent(predicate: String = predicate, server: RemoteServerRef? = nil) -> LogsPaneContent {
        let source = FakeLogsSource()
        let content = LogsPaneContent(settings: LogsStreamSettings(predicate: predicate), source: source, server: server)
        content.setUp(visible: true)
        source.send(.ended(message: "log exited with status 0"))
        return content
    }

    private func withPane(_ content: LogsPaneContent, width: CGFloat, _ read: (HeaderSnapshot) throws -> Void) async rethrows {
        let snapshot = HeaderSnapshot(LogsPaneView(content: content), size: CGSize(width: width, height: 300))
        await snapshot.probe.settleConverged()
        defer { snapshot.probe.tearDown(); content.tearDown() }
        try read(snapshot)
    }

    private func expectUsableHeader(_ snapshot: HeaderSnapshot, width: CGFloat) throws {
        #expect(try snapshot.field(Self.predicate).width >= 100, "\(snapshot.controls)")
        for control in snapshot.controls where !(control.control is NSTableView) {
            #expect(control.frame.minX >= 9 && control.frame.maxX <= width - 9, "\(control)")
        }
        for text in snapshot.texts { #expect(text.frame.minX >= 9 && text.frame.maxX <= width - 9, "\(text)") }
    }

    @Test(arguments: [280, 320, 360, 420, 600] as [CGFloat])
    func theLogsHeaderKeepsItsPredicateField(_ width: CGFloat) async throws {
        try await withPane(endedContent(), width: width) { try expectUsableHeader($0, width: width) }
    }

    @Test(arguments: [280, 420] as [CGFloat])
    func aServersHeaderFitsToo(_ width: CGFloat) async throws {
        let content = endedContent(server: RemoteServerRef(pin: "aa11", name: "harbor"))
        try await withPane(content, width: width) { try expectUsableHeader($0, width: width) }
    }

    /// The level, Presets and the two icon buttons, inside the header's insets.
    @Test func theControlsFitTheNarrowestPane() {
        let content = endedContent()
        defer { content.tearDown() }
        let size = NSHostingController(rootView: LogsPaneView(content: content).controls).sizeThatFits(in: CGSize(width: 2000, height: 100))
        #expect(size.width > 100 && size.width <= 260)
    }

    /// The same field, not a new one with the same text: a replaced field
    /// drops the insertion point.
    @Test func theFieldSurvivesTheSecondLine() async throws {
        let content = endedContent()
        defer { content.tearDown() }
        let probe = LayoutConvergenceProbe(LogsPaneView(content: content), size: CGSize(width: 600, height: 300))
        defer { probe.tearDown() }

        func read() throws -> (field: NSTextField, isBelow: Bool) {
            let views = probe.allViews()
            let field = try #require(views.compactMap { $0 as? NSTextField }.first { $0.stringValue == Self.predicate })
            // Alone on its line, the field takes all of it.
            return (field, field.frame.width >= probe.window.contentLayoutRect.width - 24)
        }

        await probe.settleConverged()
        let wide = try read()
        #expect(!wide.isBelow)
        // No await from here on: windows share one field editor, so another
        // test's field would take it and end the editing here.
        #expect(probe.window.makeFirstResponder(wide.field))
        #expect(wide.field.currentEditor() != nil)
        for (width, isBelow) in [(CGFloat(300), true), (600, false)] {
            probe.resize(to: CGSize(width: width, height: 300))
            probe.window.layoutIfNeeded()
            let now = try read()
            #expect(now.isBelow == isBelow, "at \(width)")
            #expect(now.field === wide.field, "at \(width)")
            #expect(now.field.currentEditor() != nil, "at \(width)")
        }
    }

    @Test(arguments: [300, 600] as [CGFloat])
    func typingALongPredicateMovesNothing(_ width: CGFloat) async throws {
        var frames: [[CGRect]] = []
        for predicate in ["a", String(repeating: "a", count: 300)] {
            try await withPane(endedContent(predicate: predicate), width: width) { snapshot in
                frames.append(try snapshot.texts.map(\.frame) + [snapshot.field(predicate)])
            }
        }
        #expect(frames[0].count > 3)
        #expect(frames[0] == frames[1])
    }

    @Test(arguments: [300, 900] as [CGFloat])
    func restartIsInTheStatusLine(_ width: CGFloat) async throws {
        try await withPane(endedContent(), width: width) { snapshot in
            // In drawing order: the level comes first, Restart last.
            let level = try #require(snapshot.texts.first).frame
            let restart = try #require(snapshot.texts.last)
            #expect(restart.characters == "Restart".count, "\(snapshot.texts)")
            #expect(restart.frame.minY >= level.maxY, "\(snapshot.texts)")
            #expect(restart.frame.maxX >= width - 30, "\(snapshot.texts)")
        }
    }
}
