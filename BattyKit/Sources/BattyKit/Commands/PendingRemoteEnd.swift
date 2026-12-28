// PendingRemoteEnd.swift

import Foundation

/// End Remote Terminal on a terminal in which a program runs, that an agent
/// controls or that other clients may be viewing: the sheet asks first and
/// names every reason.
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
    /// The program in front when the sheet asked.
    let activity: ForegroundActivity
    /// The Tab's terminal then; confirm ends no other.
    let terminalID: String?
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

    init(tabID: UUID, terminalTitle: String, server: String, others: Int?, activity: ForegroundActivity, bridge: RemoteTerminalBridge? = nil,
         terminalID: String? = nil, agent: String? = nil) {
        self.init(target: .tab(tabID), terminalTitle: terminalTitle, server: server, others: others, activity: activity, bridge: bridge,
                  terminalID: terminalID, agent: agent)
    }

    init(target: Target, terminalTitle: String, server: String, others: Int?, activity: ForegroundActivity, bridge: RemoteTerminalBridge? = nil,
         terminalID: String? = nil, access: RemoteServerAccess? = nil, agent: String? = nil) {
        self.target = target
        self.agent = agent
        self.access = access
        self.terminalTitle = terminalTitle
        self.server = server
        self.others = others
        self.activity = activity
        self.bridge = bridge
        self.terminalID = terminalID
    }

    /// The same question with who uses the terminal by now.
    func asking(others: Int?, agent: String?) -> PendingRemoteEnd {
        PendingRemoteEnd(target: target, terminalTitle: terminalTitle, server: server, others: others, activity: activity, bridge: bridge,
                         terminalID: terminalID, access: access, agent: agent)
    }

    public static func == (lhs: PendingRemoteEnd, rhs: PendingRemoteEnd) -> Bool {
        lhs.id == rhs.id && lhs.target == rhs.target && lhs.terminalTitle == rhs.terminalTitle
            && lhs.server == rhs.server && lhs.others == rhs.others && lhs.agent == rhs.agent
            && lhs.activity == rhs.activity && lhs.terminalID == rhs.terminalID && lhs.bridge === rhs.bridge
    }

    public var title: String { Self.title(terminalTitle: terminalTitle, server: server) }

    /// Every reason to ask, then what ending does.
    public var message: String {
        let program: String? = switch activity {
        case .idle: nil
        case .running(let program?): String(localized: "“\(program)” is still running.")
        case .running(nil): String(localized: "A process is still running.")
        case .unknown: String(localized: "Batty couldn't tell whether something is running.")
        }
        let viewers: String? = switch others {
        case nil: String(localized: "Other Macs may be viewing it.")
        case 0?: nil
        case 1?: String(localized: "1 other viewer will be disconnected.")
        case let count?: String(localized: "\(count) other viewers will be disconnected.")
        }
        return [agent.map { String(localized: "\($0) is working in it.") }, program, viewers, String(localized: "Anything running in it will stop.")]
            .compactMap(\.self).joined(separator: " ")
    }

    static func title(terminalTitle: String, server: String) -> String {
        String(localized: "End \u{201C}\(terminalTitle)\u{201D} on \(server)?")
    }
}
