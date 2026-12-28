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
    /// The description the Tab's stream last reported; nil when it reported none.
    var terminalDescription: TerminalMetadata.DescriptionChange? = nil
}

/// The Remote Terminals popover's rows, built from the app's registry, and
/// what each row's buttons do. Loads nothing itself: the registry refreshes.
@MainActor
@Observable
final class RemoteTerminalListModel {
    enum Action: Equatable, Hashable {
        case showTab, control, observe, openInBackground, openInSplit, takeControl, observeOnly, disconnect, endRemoteTerminal, forget
    }

    struct Row: Identifiable, Equatable {
        var server: RemoteServerRef
        var terminalID: String
        var name: String
        var detail: String?
        var status: String
        var creator: String?
        var isRunning: Bool
        var openTabID: UUID?
        /// Not confirmed by its server since launch, or the server can't be reached.
        var isStale: Bool
        /// Primary first; only what this Mac may do.
        var actions: [Action]
        var terminal: TerminalInfo
        var access: RemoteServerAccess?
        /// An agent terminal's name and reason.
        var agent: RemoteAgentLabels?
        /// `RemoteNamedAgent.name`; then `agent` is nil, whatever its labels say.
        var agentName: String? = nil
        /// Its server lost it in a restart: only Forget, on this Mac, applies.
        var isLost = false
        /// `RemoteTerminalOwnership.listsAsDisconnected`: its primary button reads Reconnect.
        var isDisconnected = false
        /// A program in one of ours started it. Says so first, since the row
        /// cuts its last line at the end.
        var isStartedFromMine = false
        var needsYou = false
        /// What it asks the user for, where `status` doesn't say it. First, whoever started it.
        var asks: String? = nil
        /// `RemoteTerminalRegistry.Listed.isForgottenWithAll`.
        var isForgottenWithAll = false
        /// Its server's name, when more than one is paired.
        var serverLabel: String? = nil
        var tooltip = ""
        var accessibilityLabel = ""
        var accessibilityValue = ""
        /// Two servers can have the same terminal id.
        var id: String { "\(server.pin)/\(terminalID)" }
        var serverName: String { server.name }
        var isEnded: Bool { !terminal.isLive }
        /// The server first: the row cuts this line in its middle.
        var detailLine: String? {
            let parts = [serverLabel, detail].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
        var statusLine: String { RemoteTerminalListModel.statusLine(status, creator, creatorLeads: isStartedFromMine, asks: asks) }

        var primaryAccessibilityLabel: String? {
            guard let primary = actions.first else { return nil }
            return isDisconnected && primary == .control
                ? RemoteTerminalListStrings.reconnectAccessibilityLabel(name: name, host: serverName)
                : RemoteTerminalListStrings.primaryAccessibilityLabel(title: title(for: primary), name: name, host: serverName)
        }

        func title(for action: Action) -> String {
            switch action {
            case .showTab: String(localized: "Show Tab", comment: "Remote Terminals list: go to the Tab already showing this terminal")
            case .control:
                agent != nil
                    ? RemoteTabControl.Action.takeControl.title(agent: agent)
                    : isDisconnected
                    ? RemoteTerminalListStrings.reconnect
                    : String(localized: "Control", comment: "Remote Terminals list: open the terminal as its controller")
            case .observe:
                isRunning
                    ? String(localized: "Observe", comment: "Remote Terminals list: open the terminal read-only")
                    : String(localized: "Show Output", comment: "Remote Terminals list: open an ended terminal's output")
            case .openInBackground: RemoteTerminalListStrings.openInBackground
            case .openInSplit: String(localized: "Open in Split", comment: "Remote Terminals list: open the terminal in a new split of the focused Pane")
            case .takeControl: RemoteTabControl.Action.takeControl.title(agent: agent)
            case .observeOnly: RemoteTabControl.Action.observeOnly.title(agent: agent)
            case .disconnect: String(localized: "Disconnect", comment: "Remote Terminals list: close the Tab, leaving the terminal running")
            case .endRemoteTerminal: ShortcutAction.endRemoteTerminal.displayName
            case .forget: String(localized: "Forget", comment: "Remote Terminals list: remove an ended terminal's record")
            }
        }
    }

    /// What the popover lists.
    struct Content: Equatable {
        var servers: [ServerLine]
        /// Without those that have no row.
        var sections: [SectionRows]

        var rows: [Row] { sections.flatMap(\.rows) }
        var isEmpty: Bool { servers.isEmpty && sections.isEmpty }
    }

    /// A server that has something to say itself, above the sections.
    struct ServerLine: Identifiable, Equatable {
        var server: RemoteServerRef
        var status: RemoteTerminalRegistry.ServerStatus
        /// An action or an End that failed there.
        var error: String?
        var id: String { server.pin }
    }

    struct SectionRows: Identifiable, Equatable {
        var section: RemoteTerminalSection
        var rows: [Row]
        var id: RemoteTerminalSection { section }
    }

    /// What the rows' buttons call; the app passes the store's actions.
    struct Hooks {
        /// Control or Observe: attaches in the Pane `reattachRemoteTerminal` picks.
        /// The last parameter is the Tab's `RemoteTabSpec.isAgreed`, as in `openInSplit`.
        var open: @MainActor (RemoteServerRef, TerminalInfo, TerminalRole, Bool) -> Bool
        var openInSplit: @MainActor (RemoteServerRef, RemoteTerminalRequest, Bool) -> Bool
        /// Observes in a new Tab without selecting it, for an agent's row.
        var openInBackground: @MainActor (RemoteServerRef, TerminalInfo) -> Void
        var showTab: @MainActor (UUID) -> Void
        var tabOffers: @MainActor (UUID) -> RemoteTabOffers
        var control: @MainActor (RemoteTabControl.Action, UUID) -> Void
        var disconnect: @MainActor (UUID) -> Void
        var endTab: @MainActor (UUID) -> Void
        var endListed: @MainActor (TerminalInfo, RemoteServerRef, RemoteServerAccess?) -> Task<Result<Void, GatewayCallError>?, Never>?
        var forgetTab: @MainActor (UUID) async -> Result<Void, GatewayCallError>
        var forgetListed: @MainActor (RemoteServerRef, String) async -> Result<Void, GatewayCallError>
        /// A Project's name by id; must not build the Project store.
        var projectName: @MainActor (UUID) -> String? = { _ in nil }
    }

    /// Pin → the last failed action's message on that server.
    private(set) var actionErrors: [String: String] = [:]

    @ObservationIgnored let registry: RemoteTerminalRegistry
    @ObservationIgnored private let hooks: Hooks
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let clock: any SchedulingClock
    /// Counts the times the ages were due to be worked out again.
    private var ageTick = 0

    init(registry: RemoteTerminalRegistry, hooks: Hooks, now: @escaping () -> Date = Date.init, clock: any SchedulingClock = SystemClock()) {
        self.registry = registry
        self.hooks = hooks
        self.now = now
        self.clock = clock
    }

    /// For the popover's `.task`: has the rows built again every 15 seconds, so
    /// that "2 minutes ago" goes on without a new list. Asks nothing.
    func keepAgesCurrent() async {
        while true {
            await clock.sleep(for: RemoteTerminalRegistry.openInterval)
            guard !Task.isCancelled else { return }
            ageTick += 1
        }
    }

    /// Read from the popover's body: derived from the registry, writes nothing.
    func content() -> Content {
        _ = ageTick
        let listed = registry.listed()
        let namesServer = registry.hasSeveralServers
        let entries = listed.sorted(by: Self.comesBefore)
        let sections = RemoteTerminalSection.allCases.compactMap { section -> SectionRows? in
            let rows = entries.filter { $0.section == section }.map { row($0, namesServer: namesServer) }
            return rows.isEmpty ? nil : SectionRows(section: section, rows: rows)
        }
        let pinsWithRows = Set(listed.map(\.server.pin))
        let servers = registry.pairedServers().compactMap { server -> ServerLine? in
            let line = ServerLine(server: server, status: registry.snapshots[server.pin]?.status ?? .checking, error: error(for: server.pin))
            if line.error != nil { return line }
            switch line.status {
            case .unreachable, .signInRequired: return line
            // Its rows say "checking…" themselves.
            case .checking: return pinsWithRows.contains(server.pin) ? nil : line
            case .connected: return nil
            }
        }
        return Content(servers: servers, sections: sections)
    }

    /// The order in a section, over all servers.
    private static func comesBefore(_ a: RemoteTerminalRegistry.Listed, _ b: RemoteTerminalRegistry.Listed) -> Bool {
        if a.place != b.place { return a.place < b.place }
        for (one, other) in [(a.sortName, b.sortName), (a.server.name, b.server.name)] {
            let order = one.localizedStandardCompare(other)
            if order != .orderedSame { return order == .orderedAscending }
        }
        return (a.server.pin, a.terminal.id) < (b.server.pin, b.terminal.id)
    }

    private func row(_ entry: RemoteTerminalRegistry.Listed, namesServer: Bool) -> Row {
        Self.row(entry.terminal, server: entry.server, access: entry.access ?? RemoteServerAccess(server: nil, device: nil),
                 open: entry.openTab.map { [$0] } ?? [], tabOffers: entry.openTab.map { hooks.tabOffers($0.tabID) },
                 needsYou: entry.needsYou, isStale: entry.isStale, lostAt: entry.lostAt, disconnected: entry.isDisconnected,
                 isForgottenWithAll: entry.isForgottenWithAll, namesServer: namesServer,
                 projectName: entry.isDisconnected ? Self.projectName(of: entry.terminal, lookup: hooks.projectName) : nil,
                 now: now().addingTimeInterval(entry.clockOffset))
    }

    /// Whether Forget All Ended has something to forget.
    static func offersForgetAllEnded(_ content: Content) -> Bool {
        content.rows.contains(where: \.isForgottenWithAll)
    }

    /// Running before ended; newest activity first within each.
    nonisolated static func sorted(_ terminals: [TerminalInfo]) -> [TerminalInfo] {
        RemoteTerminalOrder().sorted(terminals)
    }

    static func row(_ terminal: TerminalInfo, server: RemoteServerRef, access: RemoteServerAccess, open: [OpenRemoteTab],
                    tabOffers: RemoteTabOffers? = nil, needsYou: Bool = false, isStale: Bool = false,
                    lostAt: Date? = nil, disconnected: Bool = false, isForgottenWithAll: Bool = false, namesServer: Bool = false,
                    projectName: String? = nil, now: Date) -> Row {
        let openTab = open.first { $0.pin == server.pin && $0.terminalID == terminal.id }
        let isRunning = terminal.state == .running
        let agentName = RemoteNamedAgent.name(of: terminal, myKeyHash: access.deviceKeyHash)
        let agent = agentName == nil ? RemoteAgentLabels.of(terminal) : nil
        // An agent keeps its name; its description, when it says more,
        // takes the reason's place, so a later change shows.
        let runs: String? = agentName.map { agentDetail(terminal, name: $0) } ?? terminal.command
        let detail: String = agent.map { agent in
            RemoteTerminalDescription.display(terminal.description).flatMap { $0 == agent.name ? nil : $0 } ?? agent.reason ?? ""
        }
            ?? [terminal.workingDirectory, runs].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
        let isLost = lostAt != nil
        let heldByOtherProgram = RemoteAttachRole.control(of: terminal, myKeyHash: access.deviceKeyHash, myClient: access.clientName) == .otherProgram
        let reported = agentName == nil || isStale ? nil : RemoteAgentStatus.of(terminal, now: now)
        let status = isLost
            ? lostPhrase(serverName: server.name)
            : isStale
            ? String(localized: "checking\u{2026}", comment: "Remote Terminals list: the server hasn't confirmed this terminal yet")
            : disconnected
            ? disconnectedStatus(terminal, projectName: projectName, now: now)
            : agentName != nil
            ? agentStatus(terminal, reported: reported, openTab: openTab, heldByOtherProgram: heldByOtherProgram, now: now)
            : statusPhrase(terminal, openTab: openTab, heldByOtherProgram: heldByOtherProgram, now: now)
        // An agent's status begins with it.
        let asks = needsYou && (agentName == nil || isStale) ? RemoteTerminalListStrings.attention(terminal.attention) : nil
        let name = agentName ?? RemoteTerminalRegistry.name(of: terminal)
        let isStartedFromMine = RemoteTerminalOwnership.isStartedFromMine(terminal, myKeyHash: access.deviceKeyHash)
        let creator = isStartedFromMine
            ? RemoteTerminalListStrings.startedFromAnotherTerminal
            : creatorLine(terminal.creator, server: server, myKeyHash: access.deviceKeyHash)
        let spoken = [name, detail.isEmpty ? nil : detail, RemoteTerminalListStrings.onHost(server.name), asks, status, creator]
            .compactMap { $0?.replacingOccurrences(of: " · ", with: ", ") }
        let fullLine: String? = isStale ? nil : agentName != nil ? status
            : disconnected || asks != nil ? statusLine(status, creator, creatorLeads: isStartedFromMine, asks: asks) : nil
        let started: String? = agentName == nil ? nil : [creator, RemoteTerminalListStrings.started(RemoteTerminalListStrings.relative(terminal.createdAt, to: now))]
            .compactMap { $0 }.joined(separator: " · ")
        return Row(
            server: server,
            terminalID: terminal.id,
            name: name,
            detail: detail.isEmpty ? nil : detail,
            status: status,
            creator: agentName == nil ? creator : nil,
            isRunning: isRunning,
            openTabID: openTab?.tabID,
            isStale: isStale,
            actions: isLost && openTab == nil
                ? [.forget]
                : actions(terminal, access: access, tabOffers: openTab == nil ? nil : (tabOffers ?? RemoteTabOffers.none)),
            terminal: terminal,
            access: access,
            agent: agent,
            agentName: agentName,
            isLost: isLost,
            isDisconnected: disconnected,
            isStartedFromMine: isStartedFromMine,
            needsYou: needsYou,
            asks: asks,
            isForgottenWithAll: isForgottenWithAll,
            serverLabel: namesServer ? server.name : nil,
            tooltip: tooltipLines(terminal, name: name, statusLine: fullLine, reported: reported != nil, started: started, now: now).joined(separator: "\n"),
            accessibilityLabel: spoken.joined(separator: ", "),
            accessibilityValue: identityLines(terminal).joined(separator: ", ")
        )
    }

    /// The row's last line.
    nonisolated static func statusLine(_ status: String, _ creator: String?, creatorLeads: Bool = false, asks: String? = nil) -> String {
        (creatorLeads ? [asks, creator, status] : [asks, status, creator]).compactMap { $0 }.joined(separator: " · ")
    }

    /// Lead with Disconnected and since when: the time its last controller
    /// left, when the server says, else when it started. The row cuts the
    /// line at its end, so what follows (the last output, when known, the
    /// start and the Project it belongs to) may be visible only in the tooltip.
    static func disconnectedStatus(_ terminal: TerminalInfo, projectName: String?, now: Date) -> String {
        let started = RemoteTerminalListStrings.started(RemoteTerminalListStrings.relative(terminal.createdAt, to: now))
        let lastOutput = terminal.lastOutputAt.map { RemoteTerminalListStrings.lastOutput(RemoteTerminalListStrings.relative($0, to: now)) }
        let parts: [String?]
        if let left = terminal.lastControlledAt {
            let lead = now.timeIntervalSince(left) < 60
                ? RemoteTerminalListStrings.disconnectedJustNow
                : RemoteTerminalListStrings.disconnectedSince(RemoteTerminalListStrings.relative(left, to: now))
            parts = [lead, lastOutput, started, projectName]
        } else {
            parts = [RemoteTerminalListStrings.disconnected, started, lastOutput, projectName]
        }
        return parts.compactMap { $0 }.joined(separator: " · ")
    }

    /// Id, tags and client: what tells two terminals apart beyond the name.
    static func identityLines(_ terminal: TerminalInfo) -> [String] {
        var lines = [RemoteTerminalListStrings.tooltipID(terminal.id)]
        if !terminal.tags.isEmpty { lines.append(RemoteTerminalListStrings.tooltipTags(terminal.tags.joined(separator: ", "))) }
        if let client = terminal.client, !client.isEmpty { lines.append(RemoteTerminalListStrings.tooltipClient(client)) }
        return lines
    }

    /// `statusLine`: a disconnected, asking or agent row's line in full, which the row
    /// cuts at its end. `reported`: that line has the agent's own word for how it is.
    /// `started`: who started it and when, if the row doesn't say; only an agent's.
    static func tooltipLines(_ terminal: TerminalInfo, name: String, statusLine: String? = nil, reported: Bool = false, started: String? = nil, now: Date) -> [String] {
        var lines = [statusLine, reported ? RemoteTerminalListStrings.reportedByAgent : nil, started].compactMap { $0 }
        if name != terminal.title, !terminal.title.isEmpty { lines.append(RemoteTerminalListStrings.tooltipTitle(terminal.title)) }
        lines += identityLines(terminal)
        if terminal.columns > 0, terminal.rows > 0 {
            lines.append(RemoteTerminalListStrings.tooltipSize(columns: terminal.columns, rows: terminal.rows))
        }
        // Its row says when it ended instead.
        if started != nil, endedSince(terminal) != nil, let output = terminal.lastOutputAt {
            lines.append(RemoteTerminalListStrings.tooltipLastOutput(RemoteTerminalListStrings.relative(output, to: now)))
        }
        if let input = terminal.lastInputAt {
            lines.append(RemoteTerminalListStrings.tooltipLastInput(RemoteTerminalListStrings.relative(input, to: now)))
        }
        return lines
    }

    /// The Project a terminal was opened for: this Mac's Project by its
    /// `batty.project` label, else the `project.<slug>` tag's slug.
    nonisolated static func projectName(of terminal: TerminalInfo, lookup: (UUID) -> String?) -> String? {
        if let label = terminal.labels[ProjectSlotRequest.projectLabel], let id = UUID(uuidString: label), let name = lookup(id) {
            return name
        }
        let prefix = BelfryTerminalTags.projectPrefix
        guard let tag = terminal.tags.first(where: { $0.hasPrefix(prefix) && $0.count > prefix.count }) else { return nil }
        return String(tag.dropFirst(prefix.count))
    }

    /// A terminal of ours that was running when its server restarted without keeping it.
    static func lostPhrase(serverName: String) -> String {
        String(localized: "Stopped when \(serverName) restarted",
               comment: "Remote Terminals list: a terminal that was running when its server restarted without keeping it")
    }

    /// An agent's description, unless that only repeats its name; else its command.
    private static func agentDetail(_ terminal: TerminalInfo, name: String) -> String {
        RemoteNamedAgent.words(terminal.description).flatMap { $0 == name ? nil : $0 } ?? terminal.command ?? ""
    }

    /// How an agent is, first, since the row cuts the line at its end. Its
    /// program says what it asks for, else whether it is busy or idle
    /// (`reported`); the rest is the server's. One that ended
    /// asks for nothing, though the server keeps what it last asked.
    static func agentStatus(_ terminal: TerminalInfo, reported: RemoteAgentStatus? = nil, openTab: OpenRemoteTab?, heldByOtherProgram: Bool = false, now: Date) -> String {
        let lead: String? = switch terminal.state {
        case .exited(let code): endedPhrase(terminal, code: code, now: now)
        case .running: RemoteTerminalListStrings.attention(terminal.attention) ?? reported.map(RemoteTerminalListStrings.reported) ?? RemoteTerminalListStrings.agentRunning
        case .unknown: RemoteTerminalListStrings.attention(terminal.attention)
        }
        var finished: String?
        var last: String? = terminal.lastOutputAt.map { RemoteTerminalListStrings.lastOutput(RemoteTerminalListStrings.relative($0, to: now)) }
            ?? RemoteTerminalListStrings.started(RemoteTerminalListStrings.relative(terminal.createdAt, to: now))
        if case .idle(let at?)? = reported {
            finished = RemoteTerminalListStrings.finished(RemoteTerminalListStrings.relative(at, to: now))
            // Ending a turn prints too; only later output says something new.
            if (terminal.lastOutputAt ?? at).timeIntervalSince(at) < 60 { last = nil }
        }
        if endedSince(terminal) != nil { last = nil }
        return [lead, finished, last,
                terminal.isLive ? controlPhrase(terminal, openTab: openTab, heldByOtherProgram: heldByOtherProgram) : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// Nil while it runs, whatever `endedAt` says, and from a Belfry before 0.4.5.
    private static func endedSince(_ terminal: TerminalInfo) -> Date? { terminal.isLive ? nil : terminal.endedAt }

    /// With the time, if the server says it.
    private static func endedPhrase(_ terminal: TerminalInfo, code: Int32, now: Date) -> String {
        if let endedAt = endedSince(terminal) {
            return RemoteTerminalListStrings.ended(RemoteTerminalListStrings.relative(endedAt, to: now), code: code)
        }
        return String(localized: "Ended (exit \(code))", comment: "Remote Terminals list: an ended terminal and its exit code")
    }

    /// Who controls it, as the server says; nil for nobody.
    private static func controlPhrase(_ terminal: TerminalInfo, openTab: OpenRemoteTab?, heldByOtherProgram: Bool) -> String? {
        if openTab?.isController == true {
            return String(localized: "You control", comment: "Remote Terminals list: this Mac controls the terminal")
        }
        if heldByOtherProgram {
            return String(localized: "Controlled by another program on this Mac", comment: "Remote Terminals list: a program such as belfry on this Mac controls the terminal")
        }
        guard let controller = terminal.controller, !controller.isEmpty else { return nil }
        return String(localized: "Controlled from \(RunText.client(controller))", comment: "Remote Terminals list: another client controls the terminal")
    }

    static func statusPhrase(_ terminal: TerminalInfo, openTab: OpenRemoteTab?, heldByOtherProgram: Bool = false, now: Date) -> String {
        if case .exited(let code) = terminal.state {
            return endedPhrase(terminal, code: code, now: now)
        }
        let age = RemoteTerminalListStrings.relative(terminal.createdAt, to: now)
        // A program can give any labels to a terminal it makes, so with a
        // `parent` they never say who is in control.
        if terminal.parent == nil, let agent = RemoteAgentLabels.of(terminal),
           terminal.controller?.isEmpty != false || openTab?.isController == true {
            if openTab?.isController == true {
                return String(localized: "You took over from \(agent.agent)", comment: "Remote Terminals list: the person controls an agent's terminal")
            }
            let lead = agent.creatorOnly
                ? String(localized: "\(agent.agent) asked not to be interrupted", comment: "Remote Terminals list: an agent's terminal that only it may control")
                : String(localized: "\(agent.agent) in control", comment: "Remote Terminals list: an agent works in the terminal")
            return [lead, RemoteTerminalListStrings.started(age)]
                .joined(separator: " · ")
        }
        var parts = [controlPhrase(terminal, openTab: openTab, heldByOtherProgram: heldByOtherProgram)
            ?? String(localized: "No one in control", comment: "Remote Terminals list: no client controls the terminal")]
        if openTab == nil {
            parts.append(String(localized: "Not open here", comment: "Remote Terminals list: no Tab here shows the terminal"))
        }
        if terminal.observerCount > 0 {
            parts.append(String(localized: "\(terminal.observerCount) observers", comment: "Remote Terminals list: how many clients observe the terminal"))
        }
        parts.append(RemoteTerminalListStrings.started(age))
        parts.append("\(terminal.columns)×\(terminal.rows)")
        return parts.joined(separator: " · ")
    }

    static func creatorLine(_ creator: TerminalCreator?, server: RemoteServerRef, myKeyHash: String?) -> String? {
        switch creator {
        case .device(let name, let keyHash) where keyHash != myKeyHash:
            return String(localized: "Started from \(RunText.client(name))", comment: "Remote Terminals list: another paired device started the terminal")
        case .local(let client):
            return String(localized: "Started on \(server.name) (\(RunText.client(client)))", comment: "Remote Terminals list: a program on the server started the terminal")
        case .unknown(let type):
            return String(localized: "Started by a \(RunText.title(type) ?? "?") client", comment: "Remote Terminals list: a kind of creator this version doesn't know started the terminal")
        case .device, nil:
            return nil
        }
    }

    /// `tabOffers` nil: no Tab here shows the terminal. With a Tab, its
    /// items are the Tab's own (the chip menu's), so the two agree.
    static func actions(_ terminal: TerminalInfo, access: RemoteServerAccess, tabOffers: RemoteTabOffers?) -> [Action] {
        var actions: [Action] = []
        if let tabOffers {
            actions.append(.showTab)
            switch tabOffers.control {
            case .takeControl?: actions.append(.takeControl)
            case .observeOnly?: actions.append(.observeOnly)
            case nil: break
            }
            if tabOffers.disconnect { actions.append(.disconnect) }
            if tabOffers.end { actions.append(.endRemoteTerminal) }
            if tabOffers.forget { actions.append(.forget) }
            return actions
        }
        guard terminal.state == .running else {
            if access.offers(.observe, on: terminal) { actions.append(.observe) }
            if access.offers(.forget, on: terminal) { actions.append(.forget) }
            return actions
        }
        let canObserve = access.offers(.observe, on: terminal)
        if RemoteNamedAgent.name(of: terminal, myKeyHash: access.deviceKeyHash) != nil {
            // Its button never gives control: Return on a row that asks would
            // type into a question the user hasn't read.
            if canObserve { actions.append(.observe) }
            if offersAgentControl(terminal, access: access) { actions.append(.control) }
            if canObserve { actions += [.openInBackground, .openInSplit] }
            if access.offers(.end, on: terminal) { actions.append(.endRemoteTerminal) }
            return actions
        }
        if let agent = RemoteAgentLabels.of(terminal) {
            // Observe first; Take Over from the list only when it needn't ask.
            let canTakeOver = !agent.creatorOnly && access.offers(.control, on: terminal)
            if canObserve { actions.append(.observe) }
            if canTakeOver { actions.append(.control) }
            if canObserve { actions.append(.openInSplit) }
            if access.offers(.end, on: terminal) { actions.append(.endRemoteTerminal) }
            return actions
        }
        // Another client holds control: an attach would only observe, and
        // taking control needs a Tab, so Control isn't offered here.
        let heldElsewhere = !RemoteAttachRole.control(of: terminal, myKeyHash: access.deviceKeyHash, myClient: access.clientName).countsAsFree
        let canControl = !heldElsewhere && access.offers(.control, on: terminal)
        if canControl { actions.append(.control) }
        if canObserve { actions.append(.observe) }
        if canControl || canObserve { actions.append(.openInSplit) }
        if access.offers(.end, on: terminal) { actions.append(.endRemoteTerminal) }
        return actions
    }

    /// Control for a named agent, which isn't this app's own, so `access.offers`
    /// refuses it: this Mac's key made it, any client may control it and, as the
    /// server says, nobody does.
    private static func offersAgentControl(_ terminal: TerminalInfo, access: RemoteServerAccess) -> Bool {
        access.permissions.contains(.controlOwn) && terminal.isAttachable && terminal.controllerPolicy == .any
            && RemoteAttachRole.control(of: terminal, myKeyHash: access.deviceKeyHash, myClient: access.clientName) == .free
    }

    /// True when the popover should close (a Tab opened or was shown).
    @discardableResult
    func perform(_ action: Action, row: Row, server: RemoteServerRef) async -> Bool {
        setActionError(nil, pin: server.pin)
        registry.clearEndError(pin: server.pin)
        switch action {
        case .control, .observe:
            let role: TerminalRole = action == .control ? .controller : .observer
            guard hooks.open(server, row.terminal, role, Self.agrees(row)) else { return false }
            registry.noteShown(pin: server.pin, terminalID: row.terminalID)
            return true
        case .openInBackground:
            hooks.openInBackground(server, row.terminal)
        case .openInSplit:
            // An agent of either kind is only watched, also when its row offers control.
            let role: TerminalRole = row.actions.contains(.control) && row.agent == nil && row.agentName == nil ? .controller : .observer
            guard hooks.openInSplit(server, .attach(terminalID: row.terminalID, role: role), Self.agrees(row)) else { return false }
            registry.noteShown(pin: server.pin, terminalID: row.terminalID)
            return true
        case .showTab:
            guard let tabID = row.openTabID else { return false }
            hooks.showTab(tabID)
            registry.noteShown(pin: server.pin, terminalID: row.terminalID)
            return true
        case .takeControl, .observeOnly:
            guard let tabID = row.openTabID else { return false }
            hooks.control(action == .takeControl ? .takeControl : .observeOnly, tabID)
        case .disconnect:
            guard let tabID = row.openTabID else { return false }
            hooks.disconnect(tabID)
        case .endRemoteTerminal:
            if let tabID = row.openTabID {
                hooks.endTab(tabID)
            } else if let task = hooks.endListed(row.terminal, server, row.access), case .failure(let error)? = await task.value {
                setActionError(RemoteTerminalError(error, operation: .terminate, serverName: server.name).message, pin: server.pin)
            }
        case .forget:
            if row.isLost && row.openTabID == nil {
                registry.forgetLost(pin: server.pin, terminalID: row.terminalID)
                registry.noteChanged(pin: server.pin)
                return false
            }
            let result = if let tabID = row.openTabID {
                await hooks.forgetTab(tabID)
            } else {
                await hooks.forgetListed(server, row.terminalID)
            }
            if case .failure(let error) = result {
                let mapped = RemoteTerminalError(error, operation: .forget, serverName: server.name)
                if !mapped.meansSuccess { setActionError(mapped.message, pin: server.pin) }
            }
            registry.noteShown(pin: server.pin, terminalID: row.terminalID)
            registry.noteChanged(pin: server.pin)
        }
        return false
    }

    /// Opening a running terminal that a program in one of ours started agrees
    /// to that Tab, so it offers Take Control, and Control on an agent's row asks
    /// for control only where it is free. Never to typing in one that only its
    /// creator may control.
    private static func agrees(_ row: Row) -> Bool {
        row.isRunning && row.isStartedFromMine
    }

    /// The message on `pin`'s line above the sections: this list's last failed
    /// action there, else a failed End confirmed in the End sheet.
    func error(for pin: String) -> String? {
        actionErrors[pin] ?? registry.endErrors[pin]
    }

    private func setActionError(_ message: String?, pin: String) {
        guard actionErrors[pin] != message else { return }
        actionErrors[pin] = message
    }
}

extension RemoteTerminalListModel {
    /// The list wired to the app's store, acting in `window`.
    static func live(store: AppStateStore, window: WindowRuntime) -> RemoteTerminalListModel {
        RemoteTerminalListModel(registry: store.remoteTerminalRegistry, hooks: Hooks(
            open: { server, terminal, role, agreed in
                store.reattachRemoteTerminal(
                    on: server, terminalID: terminal.id, labels: terminal.placementLabels,
                    request: .attach(terminalID: terminal.id, role: role), isAgreed: agreed, in: window) != nil
            },
            openInSplit: { server, request, agreed in store.openRemoteTerminalInSplit(on: server, request, isAgreed: agreed, in: window) != nil },
            openInBackground: { server, terminal in store.openRemoteTerminalInBackground(on: server, terminalID: terminal.id, in: window) },
            showTab: { tabID in store.revealTab(id: tabID, from: window) },
            tabOffers: { tabID in
                store.remoteTabs().first { $0.id == tabID }.map { store.remoteTabOffers(for: $0) } ?? .none
            },
            control: { action, tabID in store.performRemoteControl(action, tabID: tabID) },
            disconnect: { tabID in store.disconnectTab(id: tabID) },
            endTab: { tabID in
                if store.requestEndRemoteTerminal(tabID: tabID) == nil { logger.notice("end from the list did not apply") }
            },
            endListed: { terminal, server, access in
                store.requestEndRemoteTerminal(terminal: terminal, on: server, access: access, in: window)
            },
            forgetTab: { tabID in await store.forgetRemoteTab(tabID: tabID) },
            forgetListed: { server, terminalID in
                do throws(GatewayCallError) {
                    _ = try await store.remoteCalls.call(.forget(server.target, id: terminalID))
                    return .success(())
                } catch {
                    return .failure(error)
                }
            },
            projectName: { id in store.projectStoreIsConstructed ? store.projectStore.project(id: id)?.name : nil }
        ))
    }
}
