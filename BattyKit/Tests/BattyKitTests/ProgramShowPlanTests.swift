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
        // Fewer are left on Allow than the question counted on.
        #expect(ProgramShowPlan.columns([1, 2], paneCount: 5) == [[1], [2]])
        #expect(ProgramShowPlan.columns([Int](), paneCount: 5) == [])
    }

    private static func found(_ terminal: TerminalInfo = Fixture.terminal()) -> RemoteTerminalLookup.Found {
        let device = DeviceInfo(deviceName: "This Mac", keyHash: Fixture.myKey, permissions: ["controlOwn", "observeOthers"])
        return .init(terminal: terminal, access: RemoteServerAccess(server: nil, device: device, clientName: "batty"), keepsControlOfOthers: true)
    }

    private enum Got: Equatable { case open(ShownAccess), shown, refused(ShowRefusal) }

    private func onAllow(_ item: ProgramShowPlan.Item, now: TerminalInfo?, shown: ProgramShowPlan.Shown? = nil, access: ShownAccess = .type) -> Got {
        switch ProgramShowPlan.onAllow(item, now: now.map(Self.found), shown: shown, access: { _ in access }) {
        case .open(_, let access): .open(access)
        case .shown: .shown
        case .refused(let refusal): .refused(refusal)
        }
    }

    @Test func whatIsSaidIsNeverExceeded() {
        let same = Fixture.terminal()
        for said in Self.accesses {
            for now in Self.accesses {
                #expect(onAllow(.open(Self.found(), said), now: same, access: now) == .open(Self.granted(said, now)), "\(said) \(now)")
            }
            let open = ProgramShowPlan.Item.open(Self.found(), said)
            #expect(onAllow(open, now: nil) == .refused(.notListed))
            #expect(onAllow(open, now: Fixture.terminal(state: .exited(code: 0))) == .refused(.ended))
            #expect(onAllow(open, now: Fixture.terminal(command: "other")) == .refused(.changed))
            let shown = ProgramShowPlan.Shown(tabID: UUID(), paneID: UUID(), role: .observer)
            #expect(onAllow(open, now: same, shown: shown) == .shown)
            #expect(onAllow(.shown(shown), now: same, shown: shown) == .shown)
            #expect(onAllow(.shown(shown), now: same) == .refused(.left))
            // Not even when it could be opened by now.
            #expect(onAllow(.refused(.ended), now: same) == .refused(.ended))
        }
    }

    private static let accesses: [ShownAccess] = [.type, .typeMovingControl] + ShownAccess.WatchReason.allCases.map { .watch($0) }

    /// The table of the plan: what it gets, by what the question said and what is so on Allow.
    private static func granted(_ said: ShownAccess, _ now: ShownAccess) -> ShownAccess {
        switch (said, now) {
        case (.watch, _): said
        case (.type, .typeMovingControl): .watch(.otherTab)
        default: now
        }
    }

    @Test func onlyAWatchThatTheProgramAskedForHasNoReason() {
        for reason in ShownAccess.WatchReason.allCases {
            let words = ShownAccess.watch(reason).words(afterSignIn: false)
            #expect((words == "Only watch it") == (reason == .asked))
            // Watching needs none.
            #expect(ShownAccess.watch(reason).words(afterSignIn: true) == words)
        }
        #expect(ShownAccess.typeMovingControl.words(afterSignIn: true)
            == "Type in it, after you sign in. Control moves here from another Tab on this Mac.")
    }
}
