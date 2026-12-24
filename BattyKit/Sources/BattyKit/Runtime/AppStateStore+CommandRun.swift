// AppStateStore+CommandRun.swift

import Foundation

/// Why `pane wait` / `pane state` / `pane output` found no Tab to read.
public enum CommandTabLookupError: Error, Equatable, Sendable {
    case noTarget
    case unknownPane
    case unknownTab
    case notTerminal
    case tabNotInPane(tabID: UUID, paneID: UUID)
    case noCommandTab(paneID: UUID)
    case severalCommandTabs(paneID: UUID, count: Int)
    case notAgentTab(tabID: UUID)
    case noAgentTab(paneID: UUID)
    case severalAgentTabs(paneID: UUID, count: Int)

    public var message: String {
        switch self {
        case .noTarget: return "--pane or --tab is required"
        case .unknownPane: return "unknown pane id"
        case .unknownTab: return "unknown tab id"
        case .notTerminal: return "pane is not a terminal pane"
        case let .tabNotInPane(tabID, paneID): return "tab \(tabID.uuidString) is not in pane \(paneID.uuidString)"
        case let .noCommandTab(paneID): return "pane \(paneID.uuidString) has no command tab (start one with pane split -c or tab new -c); Batty forgets a tab's command when it is reopened"
        case let .severalCommandTabs(paneID, count): return "pane \(paneID.uuidString) has \(count) command tabs; pass --tab"
        case let .notAgentTab(tabID): return "tab \(tabID.uuidString) isn't known to be opened with batty pane split, tab new, remote open or remote attach; pane output reads only those"
        case let .noAgentTab(paneID): return "pane \(paneID.uuidString) has no tab known to be opened with batty pane split, tab new, remote open or remote attach; pane output reads only those"
        case let .severalAgentTabs(paneID, count): return "pane \(paneID.uuidString) has \(count) tabs opened by batty; pass --tab"
        }
    }
}

extension AppStateStore {
    /// The Tab whose command `pane wait` / `pane state` reads. `--tab` names
    /// it; `--pane` alone picks the Pane's only Tab with a command. With no
    /// such Tab, `forState` falls back to the Pane's active Tab (reported as
    /// `none`) instead of failing.
    func commandTab(paneID: UUID?, tabID: UUID?, forState: Bool = false) -> Result<(sessionID: UUID, paneID: UUID, tab: TabRuntime), CommandTabLookupError> {
        targetTab(paneID: paneID, tabID: tabID, eligible: { $0.commandRun.phase != .none }) { pane, paneID, count in
            guard count == 0 else { return .failure(.severalCommandTabs(paneID: paneID, count: count)) }
            guard forState, let active = pane.tabs.first(where: { $0.id == pane.activeTabID }) ?? pane.tabs.first else {
                return .failure(.noCommandTab(paneID: paneID))
            }
            return .success(active)
        }
    }

    /// The Tab `pane output` reads: one known to be opened by an agent
    /// (``TabRuntime/openedByAgent``). `--pane` alone picks the Pane's only
    /// such Tab; any other Tab is refused.
    func agentTab(paneID: UUID?, tabID: UUID?) -> Result<(sessionID: UUID, paneID: UUID, tab: TabRuntime), CommandTabLookupError> {
        let found = targetTab(paneID: paneID, tabID: tabID, eligible: \.openedByAgent) { _, paneID, count in
            .failure(count == 0 ? .noAgentTab(paneID: paneID) : .severalAgentTabs(paneID: paneID, count: count))
        }
        if case let .success(hit) = found, !hit.tab.openedByAgent {
            return .failure(.notAgentTab(tabID: hit.tab.id))
        }
        return found
    }

    /// `--tab` names the Tab (checked against `--pane` when both are given);
    /// `--pane` alone takes its only `eligible` Tab, or asks `otherwise` with
    /// the eligible count when there isn't exactly one.
    private func targetTab(
        paneID: UUID?,
        tabID: UUID?,
        eligible: (TabRuntime) -> Bool,
        otherwise: (PaneRuntime, UUID, Int) -> Result<TabRuntime, CommandTabLookupError>
    ) -> Result<(sessionID: UUID, paneID: UUID, tab: TabRuntime), CommandTabLookupError> {
        if let tabID {
            guard let holder = self.paneID(holdingTab: tabID),
                  let tab = tabRuntime(id: tabID),
                  let session = locate(paneID: holder)?.1
            else {
                if let paneID, let error = paneError(paneID) { return .failure(error) }
                return .failure(.unknownTab)
            }
            if let paneID, paneID != holder {
                if let error = paneError(paneID) { return .failure(error) }
                return .failure(.tabNotInPane(tabID: tabID, paneID: paneID))
            }
            return .success((session.id, holder, tab))
        }
        guard let paneID else { return .failure(.noTarget) }
        if let error = paneError(paneID) { return .failure(error) }
        guard let pane = terminalPane(id: paneID), let session = locate(paneID: paneID)?.1 else {
            return .failure(.unknownPane)
        }
        let tracked = pane.tabs.filter(eligible)
        if tracked.count == 1 { return .success((session.id, paneID, tracked[0])) }
        return otherwise(pane, paneID, tracked.count).map { (session.id, paneID, $0) }
    }

    private func paneError(_ paneID: UUID) -> CommandTabLookupError? {
        guard let session = locate(paneID: paneID)?.1,
              let pane = session.tree.allPanes.first(where: { $0.id == paneID })
        else { return .unknownPane }
        return pane.kind == .terminal ? nil : .notTerminal
    }
}
