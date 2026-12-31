// RemoteTerminalRowLayoutTests.swift

import AppKit
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import SwiftUI
import Testing

/// A Disconnected row at the width the Remote Terminals popover gives it.
@MainActor
struct RemoteTerminalRowLayoutTests {
    private static let width: CGFloat = 420 - 2 * 14
    private static let now = RemoteTerminalListModelFixtures.now
    private static let longName = "Nightly build of the customer support website for the northern region"

    private static func row(name: String, disconnected: TimeInterval?, created: TimeInterval = -500 * 86_400, lastOutput: TimeInterval = -400 * 86_400,
                            server: RemoteServerRef = RemoteTerminalListModelFixtures.gordon, folder: String = "/src", namesServer: Bool = false) -> RemoteTerminalListModel.Row {
        var terminal = RemoteTerminalListModelFixtures.terminal("t1", created: created, lastOutput: lastOutput)
        terminal.description = name
        terminal.workingDirectory = folder
        terminal.lastControlledAt = disconnected.map { now.addingTimeInterval($0) }
        return RemoteTerminalListModel.row(
            terminal, server: server,
            access: RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: RemoteTerminalListModelFixtures.me, permissions: ["controlOwn"]), clientName: "batty"),
            open: [], disconnected: true, namesServer: namesServer,
            projectName: "Customer support website for the northern region", now: now)
    }

    private func withRow(_ row: RemoteTerminalListModel.Row, _ read: (HeaderSnapshot) throws -> Void) async rethrows {
        let snapshot = HeaderSnapshot(
            RemoteTerminalRow(row: row, isSelected: false, run: { _ in }).fixedSize(horizontal: false, vertical: true),
            size: CGSize(width: Self.width, height: 120))
        await snapshot.probe.settleConverged()
        defer { snapshot.probe.tearDown() }
        try read(snapshot)
    }

    /// Name, folder and status, top to bottom; the button's own text is right of them.
    /// The name of one that asks stands behind the mark.
    private func lines(_ snapshot: HeaderSnapshot) -> [HeaderSnapshot.TextItem] {
        snapshot.texts.filter { $0.frame.minX < 40 }.sorted { $0.frame.minY < $1.frame.minY }
    }

    @Test func theDisconnectedTimeIsNeverCut() async throws {
        let row = Self.row(name: Self.longName, disconnected: -345 * 86_400)
        let lead = try #require(row.status.components(separatedBy: " · ").first)
        #expect(lead.hasPrefix("Disconnected 11 months"))
        try await withRow(row) { snapshot in
            let status = try #require(lines(snapshot).last)
            #expect(status.isTruncated, "the rest of the line is cut, so the lead is what must fit")
            #expect(status.characters > lead.count, "\(status) for \(lead)")
        }
    }

    @Test func theStartIsNeverCutWithoutADisconnectedTime() async throws {
        let row = Self.row(name: Self.longName, disconnected: nil, created: -345 * 86_400, lastOutput: -340 * 86_400)
        let lead = "Disconnected · started 11 months ago"
        #expect(row.status.hasPrefix(lead + " · last output "))
        try await withRow(row) { snapshot in
            let status = try #require(lines(snapshot).last)
            #expect(status.isTruncated)
            #expect(status.characters > lead.count, "\(status) for \(lead)")
        }
    }

    @Test func whoStartedItIsNeverCut() async throws {
        var child = RemoteTerminalStartedFromMineGroupFixtures.child()
        child.description = Self.longName
        let row = RemoteTerminalListModel.row(
            child, server: RemoteTerminalListModelFixtures.gordon,
            access: RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: RemoteTerminalListModelFixtures.me, permissions: ["controlOwn"]), clientName: "batty"),
            open: [], needsYou: true, now: Self.now)
        let lead = "Needs an answer · Started from another terminal"
        #expect(row.statusLine.hasPrefix(lead + " · "))
        try await withRow(row) { snapshot in
            let status = try #require(lines(snapshot).last)
            #expect(status.characters > lead.count, "\(status) for \(lead)")
        }
    }

    @Test func anAgentsStatusIsNeverCut() async throws {
        let info = RemoteNamedAgentFixtures.agent(name: Self.longName, attention: TerminalAttention(level: .approval, reason: Self.longName), controller: "MacBook Pro")
        let row = RemoteTerminalListModel.row(
            info, server: RemoteTerminalListModelFixtures.gordon,
            access: RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: RemoteTerminalListModelFixtures.me, permissions: ["controlOwn"]), clientName: "batty"),
            open: [], needsYou: true, now: Self.now)
        let lead = "Needs approval: "
        #expect(row.statusLine.hasPrefix(lead))
        try await withRow(row) { snapshot in
            let lines = lines(snapshot)
            #expect(lines.count == 3)
            #expect(lines.allSatisfy { $0.lines == 1 }, "\(lines)")
            let status = try #require(lines.last)
            #expect(status.characters > lead.count, "\(status) for \(lead)")
        }
    }

    @Test func theStatusStaysOnOneLine() async {
        await withRow(Self.row(name: Self.longName, disconnected: -345 * 86_400)) { snapshot in
            let lines = lines(snapshot)
            #expect(lines.count == 3)
            #expect(lines.allSatisfy { $0.lines == 1 }, "\(lines)")
        }
    }

    /// Cut in the middle, so the server's name, which leads, and the command's end stay.
    @Test func aLongServerAndFolderStayOnOneLine() async throws {
        let server = RemoteServerRef(pin: "aa11", name: "Build server of the northern region")
        let row = Self.row(name: Self.longName, disconnected: -60, server: server, folder: "/Users/somebody/Developer/customers/north/website/frontend", namesServer: true)
        #expect(row.detailLine?.hasPrefix(server.name + " · /Users") == true)
        try await withRow(row) { snapshot in
            let lines = lines(snapshot)
            #expect(lines.count == 3 && lines.allSatisfy { $0.lines == 1 }, "\(lines)")
            let detail = try #require(lines.dropFirst().first)
            #expect(detail.isTruncated)
            #expect(detail.frame.maxX <= Self.width)
        }
    }

    @Test func reconnectKeepsItsSize() async {
        func trailing(_ name: String) async -> [CGRect] {
            var frames: [CGRect] = []
            await withRow(Self.row(name: name, disconnected: -345 * 86_400)) { snapshot in
                frames = (snapshot.controls.map(\.frame) + snapshot.texts.map(\.frame))
                    .filter { $0.minX > Self.width / 2 }
                    .sorted { ($0.minX, $0.width) < ($1.minX, $1.width) }
                #expect(snapshot.texts.filter { $0.frame.minX > Self.width / 2 }.allSatisfy { !$0.isTruncated && $0.lines == 1 })
            }
            return frames
        }
        let short = await trailing("api")
        #expect(!short.isEmpty)
        #expect(await trailing(Self.longName) == short)
        #expect(short.allSatisfy { $0.maxX <= Self.width })
    }
}
