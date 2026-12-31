// ProgramShowPlanTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// What one `terminal.show` leads to, without a store (#1330).
@MainActor
struct ProgramShowPlanTests {
    typealias Fixture = ProgramShowFixture

    @Test func aLowPaneGetsFewerPanes() {
        for (rows, count) in [(0, 1), (13, 1), (14, 2), (21, 2), (22, 3), (38, 5), (61, 7), (62, 8), (200, 8)] {
            #expect(ProgramShowPlan.paneCount(terminals: 8, askingRows: rows) == count, "\(rows)")
        }
        #expect(ProgramShowPlan.paneCount(terminals: 2, askingRows: 200) == 2)
    }

    @Test func unknownRowsCountAsEnough() {
        #expect(ProgramShowPlan.paneCount(terminals: 8, askingRows: nil) == 8)
    }

    @Test func theLastPaneTakesTheRest() {
        #expect(ProgramShowPlan.columns([1, 2, 3, 4, 5], paneCount: 3) == [[1], [2], [3, 4, 5]])
        #expect(ProgramShowPlan.columns([1, 2, 3], paneCount: 3) == [[1], [2], [3]])
        #expect(ProgramShowPlan.columns([1, 2, 3], paneCount: 1) == [[1, 2, 3]])
        // Fewer are left at the second look than at the first.
        #expect(ProgramShowPlan.columns([1, 2], paneCount: 5) == [[1], [2]])
        #expect(ProgramShowPlan.columns([Int](), paneCount: 5) == [])
    }

    private static func found(_ terminal: TerminalInfo = Fixture.terminal()) -> RemoteTerminalLookup.Found {
        let device = DeviceInfo(deviceName: "This Mac", keyHash: Fixture.myKey, permissions: ["controlOwn", "observeOthers"])
        return .init(terminal: terminal, access: RemoteServerAccess(server: nil, device: device, clientName: "batty"), keepsControlOfOthers: true)
    }

    private enum Got: Equatable { case open(ShownAccess), shown, refused(ShowRefusal) }

    private func recheck(_ item: ProgramShowPlan.Item, now: TerminalInfo?, shown: ProgramShowPlan.Shown? = nil, access: ShownAccess = .type) -> Got {
        switch ProgramShowPlan.recheck(item, now: now.map(Self.found), shown: shown, access: { _ in access }) {
        case .open(_, let access): .open(access)
        case .shown: .shown
        case .refused(let refusal): .refused(refusal)
        }
    }

    @Test func aSecondLookNeverGivesMore() {
        let same = Fixture.terminal()
        for first in Self.accesses {
            for now in Self.accesses {
                #expect(recheck(.open(Self.found(), first), now: same, access: now) == .open((first.types ? now : first)), "\(first) \(now)")
            }
            let open = ProgramShowPlan.Item.open(Self.found(), first)
            #expect(recheck(open, now: nil) == .refused(.notListed))
            #expect(recheck(open, now: Fixture.terminal(state: .exited(code: 0))) == .refused(.ended))
            for other in Self.replacements { #expect(recheck(open, now: other) == .refused(.changed)) }
            // A title and a folder change by themselves.
            #expect(recheck(open, now: Fixture.terminal(title: "vim", folder: "/tmp", description: "Something else")) == .open(first.types ? .type : first))
            let shown = ProgramShowPlan.Shown(tabID: UUID(), paneID: UUID(), role: .observer)
            #expect(recheck(open, now: same, shown: shown) == .shown)
            #expect(recheck(.shown(shown), now: same, shown: shown) == .shown)
            #expect(recheck(.shown(shown), now: same) == .refused(.left))
            // Not even when it could be opened by now.
            #expect(recheck(.refused(.ended), now: same) == .refused(.ended))
        }
    }

    private static let accesses: [ShownAccess] = [.type] + ShownAccess.WatchReason.allCases.map { .watch($0) }

    /// Each differs in one thing that no program can change on a running terminal.
    private static let replacements: [TerminalInfo] = [
        Fixture.terminal(created: Fixture.created.addingTimeInterval(1)),
        Fixture.terminal(command: "/bin/zsh -lic other"),
        Fixture.terminal(client: "other"),
        Fixture.terminal(parent: "asking"),
        Fixture.terminal(creator: .device(name: "This Mac 2", keyHash: Fixture.myKey)),
    ]
}
