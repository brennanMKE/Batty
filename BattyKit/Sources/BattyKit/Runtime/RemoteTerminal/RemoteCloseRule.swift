// RemoteCloseRule.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

/// What ⌘W, the close button and Close Tab do with a remote Tab, as far as
/// Batty knows without asking its server.
nonisolated enum RemoteCloseEffect: Equatable, Sendable {
    /// The terminal seems to be the user's alone. The server is asked, and then
    /// the terminal ends, the user is asked, or the Tab only closes.
    case ends
    /// The Tab closes, and its terminal keeps running.
    case disconnects
    /// The Tab shows no running terminal.
    case onlyCloses
}

/// Whether a remote terminal is the user's alone, so that closing its Tab may
/// end it. Anything that isn't known counts against it.
nonisolated enum RemoteCloseRule {
    /// What the Tab itself knows, now.
    struct Tab: Equatable, Sendable {
        var terminalID: String?
        /// `.live(.controller)`, and its server answers.
        var isInControl: Bool
        /// Another Tab here, in any Window, has the same terminal.
        var isShownTwice: Bool
        /// It was opened by a program's request that the user allowed.
        var isAgreed: Bool
        /// It has a place in a running Project.
        var isRunMember: Bool
    }

    static func isAlone(info: TerminalInfo, tab: Tab, access: RemoteServerAccess, myClient: String) -> Bool {
        guard let terminalID = tab.terminalID, terminalID == info.id,
              tab.isInControl, !tab.isShownTwice, !tab.isAgreed, !tab.isRunMember,
              info.state == .running, info.purpose == .interactive,
              !RemoteTerminalGroups.isAgent(info), RemoteAgentLabels.of(info) == nil,
              info.labels[ProjectRuns.runLabel] == nil,
              info.observerCount == 0,
              RemoteTerminalOwnership.isOwn(info, myKeyHash: access.deviceKeyHash, myClient: myClient),
              access.offers(.end, on: info) else { return false }
        return switch RemoteAttachRole.control(of: info, myKeyHash: access.deviceKeyHash, myClient: myClient) {
        case .own, .mine: true
        case .free, .otherProgram, .held: false
        }
    }
}
