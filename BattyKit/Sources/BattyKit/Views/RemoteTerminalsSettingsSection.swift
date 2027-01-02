// RemoteTerminalsSettingsSection.swift

import BattyXPCCore
import GatewayProtocol
import SwiftUI

/// Draws nothing, and builds nothing, while the flag is off.
struct RemoteTerminalsSettingsGate<Content: View>: View {
    let flags: FeatureFlags?
    @ViewBuilder let content: (FeatureFlags) -> Content

    var body: some View {
        if let flags, RemoteTerminalsSettingsModel.sectionVisible(flags: flags) {
            content(flags)
        }
    }
}

/// Owns the model, so nothing gateway-related is built unless the section is
/// shown (flag on).
struct RemoteTerminalsSettings: View {
    @State private var model: RemoteTerminalsSettingsModel
    @State private var servers: RemoteServersModel
    @State private var pairing: RemoteServerPairingModel
    @State private var discovery: RemoteDiscoveryModel
    private let promptAlerts: PromptAlertSettings?

    init(flags: FeatureFlags) {
        promptAlerts = PromptAlertSettings(flags: flags, store: { .shared })
        _model = State(initialValue: RemoteTerminalsSettingsModel(agent: GatewayAgentController(), statusModel: .shared, flags: flags))
        let pairing = RemoteServerPairingModel()
        _pairing = State(initialValue: pairing)
        _servers = State(initialValue: RemoteServersModel(pairing: pairing, onProgramPolicyChange: { pin, policy in
            AppStateStore.shared.programPolicyChanged(pin: pin, policy: policy)
        }))
        _discovery = State(initialValue: RemoteDiscoveryModel(flags: flags))
    }

    var body: some View {
        RemoteTerminalsSettingsSection(model: model, servers: servers, pairing: pairing, discovery: discovery, promptAlerts: promptAlerts)
            .onAppear { model.refresh() }
    }
}

struct RemoteTerminalsSettingsSection: View {
    let model: RemoteTerminalsSettingsModel
    let servers: RemoteServersModel
    let pairing: RemoteServerPairingModel
    let discovery: RemoteDiscoveryModel
    /// nil while the flag is off.
    let promptAlerts: PromptAlertSettings?
    @AppStorage(SettingsPreference.remoteAgentControlKey) private var agentControl = false
    @AppStorage(SettingsPreference.alwaysShowRemoteTerminalsKey) private var alwaysShowToolbar = SettingsPreference.defaultAlwaysShowRemoteTerminals
    @Environment(\.openWindow) private var openWindow

    init(model: RemoteTerminalsSettingsModel, servers: RemoteServersModel, pairing: RemoteServerPairingModel, discovery: RemoteDiscoveryModel,
         promptAlerts: PromptAlertSettings? = nil) {
        self.model = model
        self.servers = servers
        self.pairing = pairing
        self.discovery = discovery
        self.promptAlerts = promptAlerts
    }

    var body: some View {
        Section("Remote Terminals (Preview)") {
            if model.isEmbedded {
                Toggle("Open terminals on other Macs", isOn: Binding(
                    get: { model.isOn },
                    set: { model.setEnabled($0) }
                ))
                .accessibilityIdentifier("settings.remoteTerminals.enabled")
                // On the toggle, a single view, so it loads once: the list is
                // several rows. Runs when the gateway's status flips to
                // connected (an event), never from body.
                .task(id: model.isOn && model.isGatewayConnected) {
                    guard model.isOn && model.isGatewayConnected else { return }
                    await servers.reload()
                    await servers.loadAccess()
                }
                HStack(alignment: .top) {
                    Text("Lets this Mac open terminals on other Macs you pair with. Turning it on starts a background helper, and macOS may show a background item notification.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Learn More") {
                        HelpRequest.shared.open(HelpCatalog.remoteTerminalsSectionID)
                        openWindow(id: "help")
                    }
                    .accessibilityIdentifier("settings.remoteTerminals.help")
                }
                if model.isOn {
                    if model.showsApprovalGuidance {
                        HStack {
                            Text(model.approvalGuidance)
                                .font(.caption)
                            Spacer()
                            Button("Open Login Items") { model.openLoginItems() }
                        }
                    }
                    if let error = model.lastError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    if let line = RemoteTerminalsSettingsModel.keyLine(for: model.statusModel.status) {
                        HStack(alignment: .top) {
                            Text(line)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("settings.remoteTerminals.key")
                            if let fix = model.helperFix {
                                Spacer()
                                Button(fix.title) { model.perform(fix) }
                                    .accessibilityIdentifier("settings.remoteTerminals.helperFix")
                            }
                        }
                    }
                    RemoteServersList(servers: servers, pairing: pairing, discovery: discovery, canLook: model.isGatewayConnected)
                    Toggle("Always show Remote Terminals in the toolbar", isOn: $alwaysShowToolbar)
                        .accessibilityIdentifier("settings.remoteTerminals.alwaysShowToolbar")
                    Text("Remote Terminals appears in the toolbar while a remote terminal you started is running or a remote Tab is open. Turn this on to keep it there.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let promptAlerts {
                        PromptAlertRows(settings: promptAlerts, servers: servers)
                    }
                    Toggle("Let agents open remote terminals as controller", isOn: $agentControl)
                        .accessibilityIdentifier("settings.remoteTerminals.agentControl")
                    Text("Lets batty remote open, and remote attach without --observe, type into a server's terminals. Off, agents can still list, read and observe them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if FeatureFlags.current.projectRuns {
                        Text("It also lets batty remote terminate --project end a running Project without a question in Batty.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("Not available in this build.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// The switch for the servers' permission prompts, and what is missing on them.
private struct PromptAlertRows: View {
    let settings: PromptAlertSettings
    let servers: RemoteServersModel
    @AppStorage(SettingsPreference.promptAlertsKey) private var isOn = false

    var body: some View {
        Toggle("Show permission prompts of servers in the Bell Feed", isOn: Binding(
            get: { isOn },
            set: { isOn = $0; settings.changed() }
        ))
        .accessibilityIdentifier("settings.remoteTerminals.promptAlerts")
        Text("When macOS on a server asks for a permission, Batty says so. The server's Belfry must have this turned on too.")
            .font(.caption)
            .foregroundStyle(.secondary)
        if isOn {
            ForEach(PromptAlertSettings.lines(servers: servers.servers.map { ($0.pin, $0.shortName) }, watchers: settings.watchers())) { line in
                Text(line.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.remoteTerminals.promptAlerts.\(line.id.prefix(8))")
            }
        }
    }
}

private enum RemoteServerSheet: Identifiable {
    case add
    /// Add Server… filled in from a found server.
    case addPrefilled(id: String, RemoteServerDraft)
    case rename(RemoteServersModel.Row)

    var id: String {
        switch self {
        case .add: "add"
        case .addPrefilled(let id, _): "add-\(id)"
        case .rename(let row): "rename-\(row.pin)"
        }
    }
}

/// What restarts the discovery tasks: the gateway coming up, the first
/// Find Nearby press, and each later press.
private struct RemoteDiscoveryTaskID: Hashable {
    var canLook: Bool
    var wantsBrowse: Bool
    var run: Int
}

struct RemoteServersList: View {
    let servers: RemoteServersModel
    let pairing: RemoteServerPairingModel
    let discovery: RemoteDiscoveryModel
    /// The opt-in is on and the gateway is connected.
    let canLook: Bool
    @State private var sheet: RemoteServerSheet?
    @State private var removing: RemoteServersModel.Row?

    var body: some View {
        Text("Paired Servers")
            .font(.headline)
        if let caption = servers.emptyCaption {
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        ForEach(servers.servers) { row in
            RemoteServerRow(
                row: row,
                hint: discovery.hint(pin: row.pin),
                accessLine: servers.accessLine(pin: row.pin),
                signInLine: servers.signInLine(pin: row.pin),
                signInControls: servers.signInControls(pin: row.pin),
                usageLine: servers.usage[row.pin].map { RemoteServersModel.usageLine(name: row.shortName, usage: $0) },
                check: servers.checkResults[row.pin],
                defaultControls: RemoteServersModel.defaultControls(rowPin: row.pin, defaultPin: servers.defaultPin, serverCount: servers.servers.count),
                onMakeDefault: { Task { await servers.setDefault(pin: row.pin) } },
                onClearDefault: { Task { await servers.setDefault(pin: nil) } },
                onRename: { sheet = .rename(row) },
                onCheck: { Task { await servers.check(pin: row.pin) } },
                onSignIn: { Task { await servers.signIn(pin: row.pin) } },
                onSignOut: { Task { await servers.signOut(pin: row.pin) } },
                linkPolicy: RemoteServersModel.offersLinkRequests(row)
                    ? Binding(get: { servers.linkPolicy(pin: row.pin) }, set: { servers.setLinkPolicy($0, pin: row.pin) })
                    : nil,
                programPolicy: RemoteServersModel.offersProgramRequests(row)
                    ? Binding(get: { servers.programPolicy(pin: row.pin) }, set: { servers.setProgramPolicy($0, pin: row.pin) })
                    : nil,
                onRemove: { removing = row }
            )
        }
        if let error = servers.loadError {
            Text(error)
                .font(.caption)
                .foregroundStyle(.red)
        }
        Button("Add Server…") { sheet = .add }
            .disabled(!canLook || !servers.hasLoaded)
            .accessibilityIdentifier("settings.remoteTerminals.addServer")
            // Esc, Cancel, or Settings closing while pairing ends it on the server too.
            .sheet(item: $sheet, onDismiss: { pairing.cancel() }) { sheet in
                switch sheet {
                case .add: RemoteServerAddSheet(servers: servers, pairing: pairing)
                case .addPrefilled(_, let draft): RemoteServerAddSheet(servers: servers, pairing: pairing, draft: draft)
                case .rename(let row): RemoteServerRenameSheet(servers: servers, row: row)
                }
            }
            .confirmationDialog(
                "Remove \(removing?.shortName ?? "server")?",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                presenting: removing
            ) { row in
                Button("Remove", role: .destructive) { Task { await servers.remove(pin: row.pin) } }
                Button("Cancel", role: .cancel) {}
            } message: { row in
                Text("This Mac will no longer be able to open terminals on \(row.shortName). Terminals there keep running.")
            }
        discoverySections
    }

    private var taskID: RemoteDiscoveryTaskID {
        RemoteDiscoveryTaskID(canLook: canLook, wantsBrowse: discovery.wantsBrowse, run: discovery.run)
    }

    private var pairedPins: Set<String> { Set(servers.servers.map(\.pin)) }

    private func add(_ candidate: RemoteDiscoveryModel.Candidate) {
        sheet = .addPrefilled(id: candidate.id, RemoteDiscoveryModel.prefill(candidate.server, localHostName: servers.localHostName, taken: servers.takenNames))
    }

    @ViewBuilder private var discoverySections: some View {
        // On the header, a single view, so the browse runs once. Cancelled
        // when the section leaves the screen, Settings closes, the opt-in
        // goes off or the gateway disconnects, which stops the browse.
        Text("Found Nearby")
            .font(.headline)
            .task(id: taskID) {
                guard taskID.canLook else { return }
                await discovery.browse()
            }
        if !discovery.wantsBrowse {
            HStack(alignment: .top) {
                Text("Looks for Belfry servers on your network and your tailnet. Finding nearby servers may ask for Local Network access.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Find Nearby") { discovery.findNearby() }
                    .disabled(!canLook)
                    .accessibilityIdentifier("settings.remoteTerminals.findNearby")
            }
        } else {
            if let failure = discovery.browseFailure {
                HStack(alignment: .top) {
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Try Again") { discovery.findNearby() }
                        .accessibilityIdentifier("settings.remoteTerminals.findNearby.retry")
                }
            }
            let nearby = discovery.nearby(pairedPins: pairedPins)
            if nearby.isEmpty && discovery.browseFailure == nil {
                Text("No other servers found nearby.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(nearby) { candidate in
                RemoteDiscoveredRow(candidate: candidate, identifier: "settings.remoteTerminals.nearby", onAdd: { add(candidate) })
            }
            HStack {
                Text("On Your Tailnet")
                    .font(.headline)
                    .task(id: taskID) {
                        guard taskID.canLook else { return }
                        await discovery.refreshTailnet()
                    }
                Spacer()
                Button("Refresh") { Task { await discovery.refreshTailnet() } }
                    .disabled(!canLook || discovery.isRefreshingTailnet)
                    .accessibilityIdentifier("settings.remoteTerminals.tailnet.refresh")
            }
            if let line = discovery.tailnetLine {
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(discovery.tailnetPeers(pairedPins: pairedPins)) { candidate in
                RemoteDiscoveredRow(candidate: candidate, identifier: "settings.remoteTerminals.tailnet", onAdd: { add(candidate) })
            }
        }
    }
}

private struct RemoteDiscoveredRow: View {
    let candidate: RemoteDiscoveryModel.Candidate
    let identifier: String
    let onAdd: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.title)
                Group {
                    Text(candidate.hostLine)
                    if case .incompatible(let reason) = candidate.status { Text(reason) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if candidate.status == .addable {
                Button("Add…", action: onAdd)
                    .accessibilityIdentifier("\(identifier).\(candidate.id).add")
            }
        }
    }
}

private struct RemoteServerRow: View {
    let row: RemoteServersModel.Row
    let hint: String?
    let accessLine: String?
    let signInLine: String?
    let signInControls: RemoteServersModel.SignInControls
    let usageLine: String?
    let check: RemoteServersModel.CheckResult?
    let defaultControls: RemoteServersModel.DefaultControls
    let onMakeDefault: () -> Void
    let onClearDefault: () -> Void
    let onRename: () -> Void
    let onCheck: () -> Void
    let onSignIn: () -> Void
    let onSignOut: () -> Void
    /// Set only for a server that lists `open/1`.
    let linkPolicy: Binding<RemoteHostRequestPolicy>?
    /// Set only for a server that lists `client.requests`, once this Batty takes `batty/1`.
    let programPolicy: Binding<RemoteProgramRequestPolicy>?
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(RemoteServerDetailsText.title(shortName: row.shortName, details: row.details))
                        .font(.headline)
                    if defaultControls == .clearDefault {
                        Text("Default", comment: "Settings › Paired Servers: caption on the server quick remote creates use")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Group {
                    if let hostLine = row.hostLine { Text(hostLine) }
                    if let hint { Text(hint) }
                    if let accessLine { Text(accessLine) }
                    if let signInLine { Text(signInLine) }
                    if let usageLine { Text(usageLine) }
                    if let platformLine = RemoteServerDetailsText.platformLine(row.details) { Text(platformLine) }
                    if let servicesLine = RemoteServerDetailsText.servicesLine(row.details) { Text(servicesLine) }
                    if let date = row.lastConnectedAt {
                        Text("Last connected \(date, format: .relative(presentation: .named))")
                    } else {
                        Text("Never connected")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                switch check {
                case .ok(let line):
                    Text(line).font(.caption)
                case .failed(let line):
                    Text(line).font(.caption).foregroundStyle(.red)
                case nil:
                    EmptyView()
                }
                if let linkPolicy {
                    Picker("Links from programs", selection: linkPolicy) {
                        Text("Open Automatically").tag(RemoteHostRequestPolicy.open)
                        Text("Ask First").tag(RemoteHostRequestPolicy.ask)
                        Text("Never").tag(RemoteHostRequestPolicy.never)
                    }
                    .fixedSize()
                    .accessibilityIdentifier("settings.remoteTerminals.server.\(row.pin.prefix(8)).links")
                    Text("When a program in a remote terminal on this server opens a web link, Batty can open it in this Mac's browser.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let programPolicy {
                    Picker("Requests from programs", selection: programPolicy) {
                        Text("Allow").tag(RemoteProgramRequestPolicy.allow)
                        Text("Never").tag(RemoteProgramRequestPolicy.never)
                    }
                    .fixedSize()
                    .accessibilityIdentifier("settings.remoteTerminals.server.\(row.pin.prefix(8)).requests")
                    Text("Programs in terminals on this server can change their own Session, as in a local terminal: its names, color, symbol, Theme, background, Reminder and mute. They can also save it as a Project, change the Project it belongs to, open Panes and Tabs beside theirs, also for other terminals on this server, read their Session's name and layout, and send notifications. They take control of a terminal from nobody. Never declines everything.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Menu("Actions") { actions }
                .fixedSize()
        }
        .contextMenu { actions }
        // Without a container the identifier replaces those of the controls inside.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.remoteTerminals.server.\(row.pin.prefix(8))")
    }

    @ViewBuilder private var actions: some View {
        switch defaultControls {
        case .makeDefault:
            Button("Make Default", action: onMakeDefault)
                .accessibilityIdentifier("settings.remoteTerminals.server.\(row.pin.prefix(8)).makeDefault")
            Divider()
        case .clearDefault:
            Button("Clear Default", action: onClearDefault)
                .accessibilityIdentifier("settings.remoteTerminals.server.\(row.pin.prefix(8)).clearDefault")
            Divider()
        case .none:
            EmptyView()
        }
        switch signInControls {
        case .signIn:
            Button("Sign In\u{2026}", action: onSignIn)
                .accessibilityIdentifier("settings.remoteTerminals.server.\(row.pin.prefix(8)).signIn")
            Divider()
        case .signedIn:
            Button("Sign Out", action: onSignOut)
                .accessibilityIdentifier("settings.remoteTerminals.server.\(row.pin.prefix(8)).signOut")
            Divider()
        case .none:
            EmptyView()
        }
        Button("Rename…", action: onRename)
        Button("Check", action: onCheck)
        Button("Remove…", role: .destructive, action: onRemove)
    }
}

/// One fixed width with the buttons outside the `Form`, so long captions wrap instead of widening the sheet and squeezing the label column.
struct RemoteServerSheetLayout<Content: View, Buttons: View>: View {
    static var width: CGFloat { 460 }

    @ViewBuilder let content: Content
    @ViewBuilder let buttons: Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            content
            HStack {
                Spacer()
                buttons
            }
        }
        .padding(20)
        .frame(width: Self.width)
    }
}

/// A label/control row: a `.columns` `Form` sized its label column narrower than "This Mac's name", so the sheets lay out their own grid.
private struct RemoteServerFieldRow<Control: View>: View {
    let label: String?
    @ViewBuilder let control: Control

    init(_ label: String? = nil, @ViewBuilder control: () -> Control) {
        self.label = label
        self.control = control()
    }

    var body: some View {
        GridRow {
            Text(label ?? "")
                .fixedSize()
                .gridColumnAlignment(.trailing)
                .accessibilityHidden(true)
            control
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct RemoteServerAddSheet: View {
    let servers: RemoteServersModel
    let pairing: RemoteServerPairingModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: RemoteServerDraft
    @State private var error: String?
    @State private var isWorking = false

    init(servers: RemoteServersModel, pairing: RemoteServerPairingModel, draft: RemoteServerDraft? = nil, error: String? = nil) {
        self.servers = servers
        self.pairing = pairing
        _error = State(initialValue: error)
        _draft = State(initialValue: draft ?? RemoteServerDraft(port: String(servers.defaultPort), deviceName: GatewayPairStart.defaultDeviceName(localHostName: servers.localHostName)))
    }

    var body: some View {
        if let offer = pairing.offer {
            RemoteServerPairingPINView(pairing: pairing, offer: offer)
        } else {
            form
        }
    }

    private var form: some View {
        RemoteServerSheetLayout {
            fields
        } buttons: {
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Pair") { add() }
                .keyboardShortcut(.defaultAction)
                .disabled(isWorking || !canAdd)
                .accessibilityIdentifier("settings.remoteTerminals.add.confirm")
        }
    }

    private var fields: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 10) {
            RemoteServerFieldRow("Name") {
                TextField("Name", text: Binding(
                    get: { draft.shortName },
                    set: { text in
                        draft.shortName = text.lowercased()
                        draft.shortNameEdited = true
                    }
                ))
                .accessibilityIdentifier("settings.remoteTerminals.add.name")
            }
            RemoteServerFieldRow("Address") {
                TextField("Address", text: Binding(
                    get: { draft.host },
                    set: { text in
                        draft.host = text
                        refreshName()
                    }
                ), prompt: Text("gordon.tail1234.ts.net or localhost"))
                .accessibilityIdentifier("settings.remoteTerminals.add.host")
            }
            RemoteServerFieldRow("Port") {
                TextField("Port", text: Binding(
                    get: { draft.port },
                    set: { text in
                        draft.port = text
                        refreshName()
                    }
                ))
                .accessibilityIdentifier("settings.remoteTerminals.add.port")
            }
            RemoteServerFieldRow("This Mac's name") {
                TextField("This Mac's name", text: $draft.deviceName)
                    .accessibilityIdentifier("settings.remoteTerminals.add.deviceName")
            }
            RemoteServerFieldRow {
                Text("The server shows this name when you pair. Open pairing on the server first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if pairing.phase == .starting {
                RemoteServerFieldRow {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Starting pairing…").font(.caption)
                    }
                }
            }
            if let error {
                RemoteServerFieldRow {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var canAdd: Bool {
        if case .success = draft.parsedAddress() { return true }
        return false
    }

    /// From a field's setter: the user typed.
    private func refreshName() {
        draft.refreshSuggestedName(localHostName: servers.localHostName, betaPort: RemoteServerDefaults.betaAPIPort, taken: servers.takenNames)
    }

    private func add() {
        isWorking = true
        Task {
            let message = await servers.addServer(draft)
            isWorking = false
            if let message {
                error = message
            } else {
                dismiss()
            }
        }
    }
}

struct RemoteServerRenameSheet: View {
    let servers: RemoteServersModel
    let row: RemoteServersModel.Row
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var error: String?
    @State private var isWorking = false

    init(servers: RemoteServersModel, row: RemoteServersModel.Row, error: String? = nil) {
        self.servers = servers
        self.row = row
        _name = State(initialValue: row.shortName)
        _error = State(initialValue: error)
    }

    var body: some View {
        RemoteServerSheetLayout {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 10) {
                RemoteServerFieldRow("Name") {
                    TextField("Name", text: Binding(get: { name }, set: { name = $0.lowercased() }))
                        .accessibilityIdentifier("settings.remoteTerminals.rename.name")
                }
                if let error {
                    RemoteServerFieldRow {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } buttons: {
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Rename") { rename() }
                .keyboardShortcut(.defaultAction)
                .disabled(isWorking || name.isEmpty)
        }
    }

    private func rename() {
        isWorking = true
        Task {
            let message = await servers.rename(pin: row.pin, to: name)
            isWorking = false
            if let message {
                error = message
            } else {
                dismiss()
            }
        }
    }
}

/// The PIN step of pairing: shown in Add Server… once the server answered.
/// Pair is never sent on the 4th digit, so the name stays editable.
struct RemoteServerPairingPINView: View {
    let pairing: RemoteServerPairingModel
    let offer: GatewayPairingOffer

    private var isSubmitting: Bool {
        if case .submittingPIN = pairing.phase { return true }
        return false
    }

    private var endedMessage: String? {
        if case .pinEnded(_, let message) = pairing.phase { return message }
        return nil
    }

    var body: some View {
        RemoteServerSheetLayout {
            VStack(alignment: .leading, spacing: 12) {
                Text("Enter the PIN shown on \(offer.serverName)")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("PIN", text: Binding(get: { pairing.pin }, set: { pairing.pin = $0 }), prompt: Text(verbatim: "••••"))
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .textContentType(.oneTimeCode)
                    .focused($focus, equals: .pin)
                    .frame(maxWidth: 160)
                    .accessibilityIdentifier("settings.remoteTerminals.pair.pin")
                if offer.alreadyPaired {
                    Text("This Mac is already paired with this server; pairing again keeps its permissions there.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                TextField("Name", text: Binding(get: { pairing.shortName }, set: { pairing.shortName = $0.lowercased() }))
                    .disabled(isSubmitting || endedMessage != nil)
                    .accessibilityIdentifier("settings.remoteTerminals.pairing.name")
                if endedMessage == nil, let problem = pairing.shortNameProblem {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isSubmitting {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Checking…").font(.caption)
                    }
                } else if endedMessage == nil {
                    HStack(spacing: 4) {
                        Text("Time left:")
                        Text(timerInterval: Date.now...max(Date.now, offer.expiresAt), countsDown: true)
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                if let message = endedMessage ?? pairing.message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.remoteTerminals.pair.message")
                }
            }
        } buttons: {
            Button("Cancel", role: .cancel) { pairing.cancel() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("settings.remoteTerminals.pairing.cancel")
            if endedMessage != nil {
                Button("Try Again") { pairing.tryAgain() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("settings.remoteTerminals.pair.tryAgain")
            } else {
                Button("Pair") { pairing.submitPIN() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSubmitting || pairing.pin.count != 4 || pairing.shortNameProblem != nil)
                    .accessibilityIdentifier("settings.remoteTerminals.pair.submit")
            }
        }
        .defaultFocus($focus, .pin)
    }

    private enum Field: Hashable {
        case pin
    }

    @FocusState private var focus: Field?
}
