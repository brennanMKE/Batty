// PendingRemoteEnd.swift

import Foundation

/// End Remote Terminal on a terminal other clients may be viewing: the
/// sheet asks first, since ending it ends their view too.
public struct PendingRemoteEnd: Identifiable, Equatable {
    /// What the confirm ends: a remote Tab's terminal, or a listed terminal
    /// with no Tab here.
    public enum Target: Equatable {
        case tab(UUID)
        case terminal(pin: String, terminalID: String)
    }

    public let id = UUID()
    public let target: Target
    public let terminalTitle: String
    public let server: String
    /// Other attached clients; nil when the lookup failed.
    public let others: Int?
    /// The agent working in it, when one is.
    public let agent: String?
    /// The bridge the lookup ran on; confirm ends nothing if the Tab has
    /// another by then.
    let bridge: RemoteTerminalBridge?
    /// This Mac's access when a listed terminal's sheet asked, for the
    /// confirm's recheck when the device call fails then.
    let access: RemoteServerAccess?

    /// The Tab the sheet asks about; nil for a terminal with no Tab here.
    public var tabID: UUID? {
        if case .tab(let id) = target { id } else { nil }
    }

    public init(tabID: UUID, terminalTitle: String, server: String, others: Int?, agent: String? = nil) {
        self.init(tabID: tabID, terminalTitle: terminalTitle, server: server, others: others, bridge: nil, agent: agent)
    }

    init(tabID: UUID, terminalTitle: String, server: String, others: Int?, bridge: RemoteTerminalBridge?, agent: String? = nil) {
        self.init(target: .tab(tabID), terminalTitle: terminalTitle, server: server, others: others, bridge: bridge, agent: agent)
    }

    init(target: Target, terminalTitle: String, server: String, others: Int?, bridge: RemoteTerminalBridge? = nil,
         access: RemoteServerAccess? = nil, agent: String? = nil) {
        self.target = target
        self.agent = agent
        self.access = access
        self.terminalTitle = terminalTitle
        self.server = server
        self.others = others
        self.bridge = bridge
    }

    public static func == (lhs: PendingRemoteEnd, rhs: PendingRemoteEnd) -> Bool {
        lhs.id == rhs.id && lhs.target == rhs.target && lhs.terminalTitle == rhs.terminalTitle
            && lhs.server == rhs.server && lhs.others == rhs.others && lhs.agent == rhs.agent && lhs.bridge === rhs.bridge
    }

    public var title: String { Self.title(terminalTitle: terminalTitle, server: server) }
    public var message: String {
        guard let agent else { return Self.message(others: others) }
        let rest = others == 0 ? String(localized: "Anything running in it will stop.") : Self.message(others: others)
        return String(localized: "\(agent) is working in it. \(rest)")
    }

    static func title(terminalTitle: String, server: String) -> String {
        String(localized: "End \u{201C}\(terminalTitle)\u{201D} on \(server)?")
    }

    static func message(others: Int?) -> String {
        guard let others else {
            return String(localized: "Other Macs may be viewing it. Anything running in it will stop.")
        }
        return others == 1
            ? String(localized: "1 other viewer will be disconnected, and anything running in it will stop.")
            : String(localized: "\(others) other viewers will be disconnected, and anything running in it will stop.")
    }
}
