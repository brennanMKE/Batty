// PendingTakeOver.swift

import Foundation

/// Take Over on an agent terminal whose agent asked not to be interrupted
/// (`creatorOnly`): the dialog asks first, every time.
public struct PendingTakeOver: Identifiable, Equatable {
    public let id = UUID()
    public let tabID: UUID
    public let terminalTitle: String
    public let agent: String
    /// The bridge the request was made on; confirm does nothing if the Tab
    /// has another by then.
    let bridge: RemoteTerminalBridge?

    init(tabID: UUID, terminalTitle: String, agent: String, bridge: RemoteTerminalBridge?) {
        self.tabID = tabID
        self.terminalTitle = terminalTitle
        self.agent = agent
        self.bridge = bridge
    }

    public static func == (lhs: PendingTakeOver, rhs: PendingTakeOver) -> Bool {
        lhs.id == rhs.id && lhs.tabID == rhs.tabID && lhs.terminalTitle == rhs.terminalTitle && lhs.agent == rhs.agent
            && lhs.bridge === rhs.bridge
    }

    public var title: String {
        String(localized: "Take over \u{201C}\(terminalTitle)\u{201D} anyway?")
    }

    public var message: String {
        String(localized: "\(agent) asked not to be interrupted. You can hand it back from the Tab\u{2019}s menu.")
    }
}
