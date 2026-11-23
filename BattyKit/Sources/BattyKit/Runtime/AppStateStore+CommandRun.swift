// AppStateStore+CommandRun.swift

import Foundation

/// Why `pane wait` / `pane state` found no Tab to read (#0710).
public enum CommandTabLookupError: Error, Equatable, Sendable {
    case noTarget
    case unknownPane
    case unknownTab
    case notTerminal
    case tabNotInPane(tabID: UUID, paneID: UUID)
    case noCommandTab(paneID: UUID)
    case severalCommandTabs(paneID: UUID, count: Int)

    public var message: String {
        switch self {
        case .noTarget: return "--pane or --tab is required"
        case .unknownPane: return "unknown pane id"
        case .unknownTab: return "unknown tab id"
        case .notTerminal: return "pane is not a terminal pane"
        case let .tabNotInPane(tabID, paneID): return "tab \(tabID.uuidString) is not in pane \(paneID.uuidString)"
        case let .noCommandTab(paneID): return "pane \(paneID.uuidString) has no command tab (start one with pane split -c or tab new -c)"
        case let .severalCommandTabs(paneID, count): return "pane \(paneID.uuidString) has \(count) command tabs; pass --tab"
        }
    }
}

extension AppStateStore {
    /// The Tab whose command `pane wait` / `pane state` reads. `--tab` names
    /// it; `--pane` alone picks the Pane's only Tab with a command. With no
    /// such Tab, `forState` falls back to the Pane's active Tab (reported as
    /// `none`) instead of failing.
    func commandTab(paneID: UUID?, tabID: UUID?, forState: Bool = false) -> Result<(sessionID: UUID, paneID: UUID, tab: TabRuntime), CommandTabLookupError> {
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
        let tracked = pane.tabs.filter { $0.commandRun.phase != .none }
        switch tracked.count {
        case 1:
            return .success((session.id, paneID, tracked[0]))
        case 0:
            guard forState, let active = pane.tabs.first(where: { $0.id == pane.activeTabID }) ?? pane.tabs.first else {
                return .failure(.noCommandTab(paneID: paneID))
            }
            return .success((session.id, paneID, active))
        default:
            return .failure(.severalCommandTabs(paneID: paneID, count: tracked.count))
        }
    }

    private func paneError(_ paneID: UUID) -> CommandTabLookupError? {
        guard let session = locate(paneID: paneID)?.1,
              let pane = session.tree.allPanes.first(where: { $0.id == paneID })
        else { return .unknownPane }
        return pane.kind == .terminal ? nil : .notTerminal
    }
}
