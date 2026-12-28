// PendingRemoteEndMessageTests.swift

@testable import BattyKit
import Foundation
import Testing

/// The one question of End Remote Terminal… names every reason to ask.
struct PendingRemoteEndMessageTests {
    private static func message(_ activity: ForegroundActivity, others: Int?, agent: String? = nil) -> String {
        PendingRemoteEnd(tabID: UUID(), terminalTitle: "ios-build", server: "gordon", others: others, activity: activity, agent: agent).message
    }

    @Test(arguments: [
        (ForegroundActivity.running(program: "vim"), 0, nil, "\u{201C}vim\u{201D} is still running."),
        (.running(program: nil), 0, nil, "A process is still running."),
        (.unknown, 0, nil, "Batty couldn't tell whether something is running."),
        (.idle, 1, nil, "1 other viewer will be disconnected."),
        (.idle, 3, nil, "3 other viewers will be disconnected."),
        (.idle, nil, nil, "Other Macs may be viewing it."),
        (.idle, 0, "claude", "claude is working in it."),
        (.running(program: "vim"), 2, "claude", "claude is working in it. \u{201C}vim\u{201D} is still running. 2 other viewers will be disconnected."),
        (.unknown, nil, nil, "Batty couldn't tell whether something is running. Other Macs may be viewing it."),
    ] as [(ForegroundActivity, Int?, String?, String)])
    func itNamesEveryReason(_ activity: ForegroundActivity, _ others: Int?, _ agent: String?, _ reasons: String) {
        #expect(Self.message(activity, others: others, agent: agent) == reasons + " Anything running in it will stop.")
    }

    @Test func zeroViewersAreNeverMentioned() {
        for activity in [ForegroundActivity.idle, .running(program: "vim"), .running(program: nil), .unknown] {
            for agent in [nil, "claude"] { #expect(!Self.message(activity, others: 0, agent: agent).contains("viewer")) }
        }
    }

    @Test func theTitleNamesTheTerminalAndItsServer() {
        #expect(PendingRemoteEnd.title(terminalTitle: "swift build", server: "gordon") == "End \u{201C}swift build\u{201D} on gordon?")
    }
}
