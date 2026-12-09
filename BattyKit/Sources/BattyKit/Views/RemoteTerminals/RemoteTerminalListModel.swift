// RemoteTerminalListModel.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteTerminalListModel")

/// A remote Tab open in this app, as the list matches it to a row.
struct OpenRemoteTab: Equatable {
    var pin: String
    var terminalID: String
    var tabID: UUID
    var isController: Bool
}

/// Show Remote Terminals…: each paired server's terminals and what this Mac
/// may do with them. Loads when shown and on Refresh; never polls.
@MainActor
@Observable
final class RemoteTerminalListModel {
    enum Action: Equatable, Hashable {
        case showTab, control, observe, closeRemoteSession, forget
    }

    struct Row: Identifiable, Equatable {
        var terminalID: String
        var name: String
        var detail: String?
        var status: String
        var creator: String?
        var isRunning: Bool
        var openTabID: UUID?
        /// Primary first; only what this Mac may do.
        var actions: [Action]
        var id: String { terminalID }

        func title(for action: Action) -> String {
            switch action {
            case .showTab: String(localized: "Show Tab", comment: "Remote Terminals list: go to the Tab already showing this terminal")
            case .control: String(localized: "Control", comment: "Remote Terminals list: open the terminal as its controller")
            case .observe:
                isRunning
                    ? String(localized: "Observe", comment: "Remote Terminals list: open the terminal read-only")
                    : String(localized: "Show Output", comment: "Remote Terminals list: open an ended terminal's output")
            case .closeRemoteSession: String(localized: "Close Remote Session\u{2026}", comment: "Remote Terminals list: end the terminal on its server")
            case .forget: String(localized: "Forget", comment: "Remote Terminals list: remove an ended terminal's record")
            }
        }
    }

    enum SectionState: Equatable {
        case loading
        case loaded([Row])
        case failed(String)
    }

    struct Section: Identifiable, Equatable {
        var server: RemoteServerRef
        var state: SectionState
        var actionError: String?
        var id: String { server.pin }
    }

    private(set) var sections: [Section]

    @ObservationIgnored private let calls: any GatewayCalling
    @ObservationIgnored private let openTabs: @MainActor () -> [OpenRemoteTab]
    @ObservationIgnored private let open: @MainActor (RemoteServerRef, RemoteTerminalRequest) -> Bool
    @ObservationIgnored private let showTab: @MainActor (UUID) -> Void
    @ObservationIgnored private let closeOpenTab: @MainActor (UUID) async -> Result<Void, GatewayCallError>
    @ObservationIgnored private let directory: RemoteServerDirectory?
    @ObservationIgnored private let now: () -> Date

    init(
        servers: [RemoteServerRef],
        calls: any GatewayCalling,
        openTabs: @escaping @MainActor () -> [OpenRemoteTab],
        open: @escaping @MainActor (RemoteServerRef, RemoteTerminalRequest) -> Bool,
        showTab: @escaping @MainActor (UUID) -> Void,
        closeOpenTab: @escaping @MainActor (UUID) async -> Result<Void, GatewayCallError>,
        directory: RemoteServerDirectory?,
        now: @escaping () -> Date = Date.init
    ) {
        sections = servers.map { Section(server: $0, state: .loading) }
        self.calls = calls
        self.openTabs = openTabs
        self.open = open
        self.showTab = showTab
        self.closeOpenTab = closeOpenTab
        self.directory = directory
        self.now = now
    }

    private struct Loaded: Sendable {
        var pin: String
        var terminals: Result<[TerminalInfo], GatewayCallError>
        var device: DeviceInfo?
    }

    func load() async {
        await load(servers: sections.map(\.server))
    }

    func refresh() async { await load() }

    private func load(servers: [RemoteServerRef]) async {
        let calls = calls
        let results = await withTaskGroup(of: Loaded.self) { group in
            for server in servers {
                let target = GatewayServerTarget(pin: server.pin)
                group.addTask {
                    async let terminals = Self.terminals(calls, target)
                    async let device = Self.device(calls, target)
                    return Loaded(pin: server.pin, terminals: await terminals, device: await device)
                }
            }
            var all: [Loaded] = []
            for await result in group { all.append(result) }
            return all
        }
        let open = openTabs()
        for result in results {
            guard let index = sections.firstIndex(where: { $0.server.pin == result.pin }) else { continue }
            let server = sections[index].server
            let access = RemoteServerAccess(server: nil, device: result.device)
            if result.device != nil { directory?.noteAccess(pin: server.pin, access: access) }
            let state: SectionState
            switch result.terminals {
            case .success(let terminals):
                let rows = Self.sorted(terminals).map { Self.row($0, server: server, access: access, open: open, now: now()) }
                state = .loaded(rows)
            case .failure(let error):
                logger.error("terminals failed on \(server.pin.prefix(8), privacy: .public): \(String(describing: error), privacy: .public)")
                state = .failed(RemoteTerminalError(error, operation: .list, serverName: server.name).message)
            }
            if sections[index].state != state { sections[index].state = state }
        }
    }

    private nonisolated static func terminals(_ calls: any GatewayCalling, _ target: GatewayServerTarget) async -> Result<[TerminalInfo], GatewayCallError> {
        do {
            guard case .terminals(let list) = try await calls.call(.terminals(target, labels: [:])) else {
                return .failure(.other("unexpected reply"))
            }
            return .success(list)
        } catch {
            return .failure(error)
        }
    }

    private nonisolated static func device(_ calls: any GatewayCalling, _ target: GatewayServerTarget) async -> DeviceInfo? {
        guard case .device(let info)? = try? await calls.call(.device(target)) else { return nil }
        return info
    }

    /// Running before ended; newest activity first within each.
    nonisolated static func sorted(_ terminals: [TerminalInfo]) -> [TerminalInfo] {
        terminals.sorted { a, b in
            let aRunning = a.state == .running, bRunning = b.state == .running
            if aRunning != bRunning { return aRunning }
            return (a.lastOutputAt ?? a.createdAt) > (b.lastOutputAt ?? b.createdAt)
        }
    }

    static func row(_ terminal: TerminalInfo, server: RemoteServerRef, access: RemoteServerAccess, open: [OpenRemoteTab], now: Date) -> Row {
        let openTab = open.first { $0.pin == server.pin && $0.terminalID == terminal.id }
        let isRunning = terminal.state == .running
        let detail = [terminal.workingDirectory, terminal.command].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
        return Row(
            terminalID: terminal.id,
            name: terminal.labels["batty.name"].flatMap { $0.isEmpty ? nil : $0 } ?? terminal.title,
            detail: detail.isEmpty ? nil : detail,
            status: statusPhrase(terminal, openTab: openTab, now: now),
            creator: creatorLine(terminal.creator, server: server, myKeyHash: access.deviceKeyHash),
            isRunning: isRunning,
            openTabID: openTab?.tabID,
            actions: actions(terminal, access: access, openHere: openTab != nil)
        )
    }

    static func statusPhrase(_ terminal: TerminalInfo, openTab: OpenRemoteTab?, now: Date) -> String {
        if case .exited(let code) = terminal.state {
            return String(localized: "Ended (exit \(code))", comment: "Remote Terminals list: an ended terminal and its exit code")
        }
        var parts: [String] = []
        if openTab?.isController == true {
            parts.append(String(localized: "You control", comment: "Remote Terminals list: this Mac controls the terminal"))
        } else if let controller = terminal.controller, !controller.isEmpty {
            parts.append(String(localized: "Controlled from \(controller)", comment: "Remote Terminals list: another client controls the terminal"))
        } else {
            parts.append(String(localized: "No one in control", comment: "Remote Terminals list: no client controls the terminal"))
        }
        if terminal.observerCount > 0 {
            parts.append(String(localized: "\(terminal.observerCount) observers", comment: "Remote Terminals list: how many clients observe the terminal"))
        }
        let age = RelativeDateTimeFormatter().localizedString(for: terminal.createdAt, relativeTo: now)
        parts.append(String(localized: "started \(age)", comment: "Remote Terminals list: when the terminal started, e.g. 'started 8 min ago'"))
        parts.append("\(terminal.columns)×\(terminal.rows)")
        return parts.joined(separator: " · ")
    }

    static func creatorLine(_ creator: TerminalCreator?, server: RemoteServerRef, myKeyHash: String?) -> String? {
        switch creator {
        case .device(let name, let keyHash) where keyHash != myKeyHash:
            return String(localized: "Started from \(name)", comment: "Remote Terminals list: another paired device started the terminal")
        case .local(let client):
            return String(localized: "Started on \(server.name) (\(client))", comment: "Remote Terminals list: a program on the server started the terminal")
        case .device, nil:
            return nil
        }
    }

    static func actions(_ terminal: TerminalInfo, access: RemoteServerAccess, openHere: Bool) -> [Action] {
        var actions: [Action] = []
        let canEnd = access.offers(.end, on: terminal)
        guard terminal.state == .running else {
            if access.offers(.observe, on: terminal) { actions.append(.observe) }
            if access.offers(.forget, on: terminal) { actions.append(.forget) }
            return actions
        }
        if openHere {
            actions.append(.showTab)
        } else {
            if access.offers(.control, on: terminal) { actions.append(.control) }
            if access.offers(.observe, on: terminal) { actions.append(.observe) }
        }
        if canEnd { actions.append(.closeRemoteSession) }
        return actions
    }

    /// True when the sheet should close (a Tab opened or was shown).
    @discardableResult
    func perform(_ action: Action, row: Row, server: RemoteServerRef) async -> Bool {
        setActionError(nil, pin: server.pin)
        switch action {
        case .control, .observe:
            let role: TerminalRole = action == .control ? .controller : .observer
            return open(server, .attach(terminalID: row.terminalID, role: role))
        case .showTab:
            guard let tabID = row.openTabID else { return false }
            showTab(tabID)
            return true
        case .closeRemoteSession:
            let result: Result<Void, GatewayCallError>
            if let tabID = row.openTabID {
                result = await closeOpenTab(tabID)
            } else {
                result = await Self.run(calls, .terminate(GatewayServerTarget(pin: server.pin), id: row.terminalID))
            }
            if case .failure(let error) = result {
                setActionError(RemoteTerminalError(error, operation: .terminate, serverName: server.name).message, pin: server.pin)
            }
        case .forget:
            if case .failure(let error) = await Self.run(calls, .forget(GatewayServerTarget(pin: server.pin), id: row.terminalID)) {
                let mapped = RemoteTerminalError(error, operation: .forget, serverName: server.name)
                if !mapped.meansSuccess { setActionError(mapped.message, pin: server.pin) }
            }
        }
        await load(servers: [server])
        return false
    }

    private nonisolated static func run(_ calls: any GatewayCalling, _ call: GatewayCall) async -> Result<Void, GatewayCallError> {
        do {
            _ = try await calls.call(call)
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    private func setActionError(_ message: String?, pin: String) {
        guard let index = sections.firstIndex(where: { $0.server.pin == pin }), sections[index].actionError != message else { return }
        sections[index].actionError = message
    }
}

extension RemoteTerminalListModel {
    /// The list wired to the app's store and gateway.
    static func live(store: AppStateStore, servers: [RemoteServerRef]) -> RemoteTerminalListModel {
        RemoteTerminalListModel(
            servers: servers,
            calls: GatewayClient.shared,
            openTabs: {
                store.remoteTabs().compactMap { tab in
                    guard let remote = tab.remote, let terminalID = remote.terminalID else { return nil }
                    let isController = remote.connection == .live(.controller)
                    return OpenRemoteTab(pin: remote.server.pin, terminalID: terminalID, tabID: tab.id, isController: isController)
                }
            },
            open: { server, request in store.openRemoteTerminal(on: server, request) != nil },
            showTab: { tabID in
                for window in store.windows {
                    for session in window.sessions where session.tree.allPanes.contains(where: { $0.tabs.contains { $0.id == tabID } }) {
                        store.jumpToTab(sessionID: session.id, tabID: tabID)
                        return
                    }
                }
            },
            closeOpenTab: { tabID in await store.closeRemoteSession(tabID: tabID) },
            directory: .shared
        )
    }
}
