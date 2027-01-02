// AgentContextNoteFixtures.swift

import BattyCLICore
import Foundation

nonisolated enum AgentContextNoteFixtures {
    static let sessionID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    static let tabID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    static let paneID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    static let context = BattyIdentityContext(sessionID: sessionID, paneID: paneID, tabID: tabID)
    static let full: [String: String] = [
        "BATTY_SESSION_ID": sessionID.uuidString,
        "BATTY_TAB_ID": tabID.uuidString,
        "BATTY_PANE_ID": paneID.uuidString,
    ]
    static let belfry: [String: String] = ["TERM_PROGRAM": "Belfry", "BELFRY_TERMINAL_ID": "t-0996abcd", "BELFRY_HOST": "cameron", "BELFRY_SOCKET": "/tmp/x.sock"]
    static let battyPane = full.merging(belfry) { $1 }
}
