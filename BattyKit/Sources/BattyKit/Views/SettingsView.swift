// SettingsView.swift

import AppKit
import BattyCLICore
import OSLog
import SwiftUI
import UniformTypeIdentifiers

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "SettingsView")

public struct SettingsView: View {
    @Environment(\.appStateStore) private var store

    public init() {}

    public var body: some View {
        TabView {
            GeneralSettingsView(store: store, updates: UpdaterController.shared.settings)
                .tabItem { Label("General", systemImage: "gearshape") }

            AppearanceSettingsView(store: store)
                .tabItem { Label("Appearance", systemImage: "paintpalette") }

            ShortcutsSettingsView()
                .tabItem { Label("Shortcuts", systemImage: "keyboard") }

            NotificationsSettingsView()
                .tabItem { Label("Notifications", systemImage: "bell") }

            AdvancedSettingsView(store: store)
                .tabItem { Label("Advanced", systemImage: "terminal") }
        }
        .frame(minWidth: 460, minHeight: 320)
    }
}

struct GeneralSettingsView: View {
    @AppStorage(SettingsPreference.defaultShellKey) private var shellOverride: String = ""
    @AppStorage(SettingsPreference.pasteStrictnessKey) private var pasteStrictness: String = SettingsPreference.defaultPasteStrictness
    @AppStorage(SettingsPreference.clipboardReadKey) private var clipboardRead: String = SettingsPreference.defaultClipboardRead
    @AppStorage(SettingsPreference.confirmQuitKey) private var confirmQuit: Bool = SettingsPreference.defaultConfirmQuit
    @AppStorage(SettingsPreference.cmdNumberTargetKey) private var cmdNumberTarget: String = SettingsPreference.defaultCmdNumberTarget
    @AppStorage(SettingsPreference.autoPromoteSessionsKey) private var autoPromoteSessions: Bool = SettingsPreference.defaultAutoPromoteSessions
    @AppStorage(SettingsPreference.autoNameFromFilesKey) private var autoNameFromFiles: Bool = SettingsPreference.defaultAutoNameFromFiles
    @AppStorage(SettingsPreference.autoNameWithAIKey) private var autoNameWithAI: Bool = SettingsPreference.defaultAutoNameWithAI
    @AppStorage(SettingsPreference.autoSymbolWithAIKey) private var autoSymbolWithAI: Bool = SettingsPreference.defaultAutoSymbolWithAI
    @AppStorage(SettingsPreference.autoAppearanceWithAIKey) private var autoAppearanceWithAI: Bool = SettingsPreference.defaultAutoAppearanceWithAI
    @AppStorage(SettingsPreference.alwaysShowServersKey) private var alwaysShowServers: Bool = SettingsPreference.defaultAlwaysShowServers
    let store: AppStateStore?
    /// Nil in a build without an update feed.
    let updates: UpdateSettingsModel?
    @State private var photonModel: PhotonSettingsModel?

    init(store: AppStateStore?, updates: UpdateSettingsModel?) {
        self.store = store
        self.updates = updates
    }

    private var aiNamingSupported: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    var body: some View {
        Form {
            Section("Default Shell") {
                TextField(
                    "Shell path",
                    text: $shellOverride,
                    prompt: Text(SettingsPreference.detectedShell())
                )
                .textFieldStyle(.roundedBorder)
                Text("Auto-detected: \(SettingsPreference.detectedShell())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Paste Confirmation") {
                Picker("On Cmd-V", selection: $pasteStrictness) {
                    ForEach(PasteStrictness.allCases, id: \.rawValue) { strictness in
                        Text(strictness.displayName).tag(strictness.rawValue)
                    }
                }
                .pickerStyle(.menu)
                Text("Confirms before injecting potentially risky text. Cmd-V to a TextField is unaffected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Clipboard") {
                Picker("Programs can read the clipboard", selection: $clipboardRead) {
                    ForEach(ClipboardReadPolicy.allCases, id: \.rawValue) { policy in
                        Text(policy.displayName).tag(policy.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.clipboardRead")
                Text("A program in a Pane, including one on a remote host over ssh, can ask to read the clipboard (OSC 52), which may hold passwords or tokens. Never denies without asking. Programs can always write to the clipboard.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Quit") {
                Toggle("Confirm quit when terminals are open", isOn: $confirmQuit)
                Text("Counts open tabs across all sessions; the prompt fires only when at least one tab exists.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Session Naming") {
                Toggle("Name sessions from project files", isOn: $autoNameFromFiles)
                Toggle("Use Apple Intelligence to suggest names", isOn: $autoNameWithAI)
                    .disabled(!aiNamingSupported)
                if aiNamingSupported {
                    Text("Applies when the shell changes directory. Manual renames always win.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Requires macOS 26")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("Use Apple Intelligence to choose session symbols", isOn: $autoSymbolWithAI)
                    .disabled(!aiNamingSupported || autoAppearanceWithAI)
                if aiNamingSupported {
                    Text(autoAppearanceWithAI
                        ? "Included in the color and symbol choice below. Turn that off to choose symbols on every directory change."
                        : "Applies when the shell changes directory. Manual renames and chosen symbols always win.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("Use Apple Intelligence to pick a color and symbol for each session", isOn: $autoAppearanceWithAI)
                    .disabled(!aiNamingSupported)
                if aiNamingSupported {
                    Text("Once a session stays in a project folder (a git repository or a folder with a project file) for 10 seconds, picks a color no other open session uses and a symbol that fits the project. Happens once per session. Colors and symbols you choose always win.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Keyboard") {
                Picker("Cmd-1…9 switches", selection: $cmdNumberTarget) {
                    ForEach(CmdNumberTarget.allCases, id: \.rawValue) { target in
                        Text(target.displayName).tag(target.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                Text("Sessions: jump to session 1–9 with Cmd-1…9, tabs with Cmd-Option-1…9. Tabs: reversed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Move sessions you work in into the top 5", isOn: $autoPromoteSessions)
                    .accessibilityIdentifier("settings.autoPromoteSessions")
                Text("When you type in a session below the top 5, or keep it selected for 10 seconds, it takes the place of the top-5 session you used least recently, which moves to 6th. Reach the top 5 with Cmd-1…5, or Cmd-Option-1…5 when Cmd-1…9 switches tabs. Dragging a session still works.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Servers") {
                Toggle("Always show Servers in the toolbar", isOn: $alwaysShowServers)
                    .accessibilityIdentifier("settings-always-show-servers")
                Text("Servers appears in the toolbar while a server started with batty server is running. Turn this on to keep it there.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let photonModel {
                    PhotonSettingsRow(model: photonModel)
                }
            }

            if let updates {
                UpdatesSettingsSection(model: updates)
            }
        }
        .formStyle(.grouped)
        .padding(20)
        .onAppear {
            guard let store else { return }
            let model = photonModel ?? PhotonSettingsModel(store: store)
            if photonModel == nil { photonModel = model }
            Task { await model.refresh() }
        }
    }
}

private struct PhotonSettingsRow: View {
    let model: PhotonSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("PhotonHTTP")
            Text("Optional static server. When it's installed, batty server serve uses it instead of Batty's built-in server.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                status
                    .accessibilityIdentifier("settings.photon.status")
                Spacer()
                Link("Getting Started", destination: PhotonInstall.gettingStartedURL)
                Button("Refresh") {
                    Task { await model.refresh() }
                }
                .accessibilityIdentifier("settings.photon.refresh")
            }
            if model.state == .notInstalled {
                Text("Install runs `\(PhotonInstall.command)` in a new terminal Pane. It downloads PhotonHTTP and builds it from source (needs macOS 15 or later and a Swift 6.4 toolchain from Xcode or swift.org), then installs photon to /usr/local/bin, which may ask for your administrator password.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("Install PhotonHTTP…") {
                    model.install()
                }
                .accessibilityIdentifier("settings.photon.install")
            }
            if let error = model.installError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.photon.row")
    }

    @ViewBuilder private var status: some View {
        switch model.state {
        case .checking:
            ProgressView().controlSize(.small)
        case .installed(let path):
            Label("Installed at \(path)", systemImage: "checkmark.circle.fill")
                .font(.caption)
        case .notInstalled:
            Text("Not installed")
                .font(.caption)
        }
    }
}

private struct AppearanceSettingsView: View {
    let store: AppStateStore?

    @AppStorage(SettingsPreference.fontSizeKey) private var fontSize: Double = SettingsPreference.defaultFontSize
    @AppStorage(SettingsPreference.cursorStyleKey) private var cursorStyle: String = SettingsPreference.defaultCursorStyle
    @AppStorage(SettingsPreference.cursorBlinkKey) private var cursorBlink: Bool = SettingsPreference.defaultCursorBlink
    @AppStorage(ThemePreference.darkDefaultsKey) private var darkThemeName: String = ""
    @AppStorage(ThemePreference.lightDefaultsKey) private var lightThemeName: String = ""
    @State private var background = AppWideBackgroundEditor.Snapshot.off

    var body: some View {
        Form {
            Section("Font") {
                HStack {
                    Stepper(
                        "Size: \(Int(fontSize))pt",
                        value: Binding(get: { fontSize }, set: { fontSize = $0; applyAppearance() }),
                        in: 8...32,
                        step: 1
                    )
                }
            }

            Section("Cursor") {
                Picker("Style", selection: Binding(get: { cursorStyle }, set: { cursorStyle = $0; applyAppearance() })) {
                    Text("Block").tag("block")
                    Text("Bar").tag("bar")
                    Text("Underline").tag("underline")
                }
                .pickerStyle(.segmented)

                Toggle("Blink", isOn: Binding(get: { cursorBlink }, set: { cursorBlink = $0; applyAppearance() }))
            }

            Section("Theme") {
                themePicker("Light", isDark: false)
                themePicker("Dark", isDark: true)
            }

            if let store {
                TerminalBackgroundSettingsSection(store: store, snapshot: $background)
                BackgroundCatalogsSettingsSection(hosted: store.backgroundImages.hosted)
            }
        }
        .formStyle(.grouped)
        .padding(20)
        // On the Form, not the Section: a modifier on a Section can apply per
        // row, and rows can appear as they scroll in, so this could hash the
        // image more than once per appearance of Settings.
        .onAppear {
            guard let store else { return }
            background = AppWideBackgroundEditor(store: store).inspect()
        }
        // `background` is a local copy, refreshed only on appear, so without
        // this it would keep showing an image removed in the window.
        .onReceive(NotificationCenter.default.publisher(for: .battyBackgroundImagesDidChange)) { _ in
            guard let store else { return }
            background = AppWideBackgroundEditor(store: store).inspect()
        }
    }

    /// A per-appearance theme picker. It reads the slot through `@AppStorage`
    /// and writes through `store.setGlobalTheme`, which re-themes live
    /// surfaces only when the slot is the current appearance's. Other
    /// writers of the key just redraw it; nothing here re-applies them.
    @ViewBuilder
    private func themePicker(_ label: String, isDark: Bool) -> some View {
        let selection = Binding<String>(
            get: { isDark ? darkThemeName : lightThemeName },
            set: { name in
                if let store {
                    store.setGlobalTheme(named: name, isDark: isDark)
                } else if isDark {
                    darkThemeName = name
                } else {
                    lightThemeName = name
                }
            }
        )
        Picker(label, selection: selection) {
            Text("Default").tag("")
            ForEach(BattyThemeCatalog.allThemes, id: \.id) { theme in
                Text(theme.name).tag(theme.name)
            }
        }
        .pickerStyle(.menu)
    }

    private func applyAppearance() {
        store?.applyAppearanceToAllSurfaces()
    }
}

/// The app-wide background's edits, apart from the view so they can be tested.
///
/// Inspecting hashes the image on the main actor, so only `inspect`, `pickImage`,
/// `removeImage` and `reset` do it. `update` runs on every slider event and
/// reuses the gate's memo.
@MainActor
struct AppWideBackgroundEditor {
    struct Snapshot: Equatable {
        var settings: TerminalBackgroundSettings
        var imageState: BackgroundImageState

        static let off = Snapshot(settings: .off, imageState: .none)
    }

    let store: AppStateStore

    private var gate: AppWideBackgroundGate { store.backgroundGate }

    var stored: TerminalBackgroundSettings { gate.storedSettings() }

    func inspect() -> Snapshot {
        let imageState = gate.refreshImageState()
        return Snapshot(settings: stored, imageState: imageState)
    }

    @discardableResult
    func update(_ transform: (TerminalBackgroundSettings) -> TerminalBackgroundSettings) -> TerminalBackgroundSettings {
        let current = stored
        let next = transform(current)
        guard next != current else { return current }
        SettingsPreference.writeBackground(next, defaults: gate.defaults)
        store.applyAppWideBackgroundToAllSurfaces()
        return next
    }

    /// Always inspects and pushes: repairing a damaged copy leaves the stored
    /// path unchanged, because the folder is named for the intact bytes.
    @discardableResult
    func pickImage(path: String) -> Snapshot {
        SettingsPreference.writeBackground(stored.pickingImage(path: path), defaults: gate.defaults)
        let snapshot = inspect()
        store.applyAppWideBackgroundToAllSurfaces()
        return snapshot
    }

    @discardableResult
    func removeImage() -> Snapshot {
        update { $0.withImagePath(nil) }
        return inspect()
    }

    @discardableResult
    func reset() -> Snapshot {
        SettingsPreference.clearBackground(defaults: gate.defaults)
        let snapshot = inspect()
        store.applyAppWideBackgroundToAllSurfaces()
        return snapshot
    }
}

/// Every write starts from a control binding, a button or the picker's choice,
/// through `AppWideBackgroundEditor`. There is deliberately no
/// `onChange` and no `@AppStorage` here. `snapshot` is a local copy owned by
/// the parent, refreshed when Settings appears and after each edit, and feeds
/// no AppKit call.
struct TerminalBackgroundSettingsSection: View {
    let store: AppStateStore
    @Binding var snapshot: AppWideBackgroundEditor.Snapshot

    @State private var importError: String?
    @State private var importTask: Task<Void, Never>?

    init(store: AppStateStore, snapshot: Binding<AppWideBackgroundEditor.Snapshot>) {
        self.store = store
        _snapshot = snapshot
    }

    private var editor: AppWideBackgroundEditor { AppWideBackgroundEditor(store: store) }

    private var message: String? {
        if let importError { return importError }
        switch snapshot.imageState {
        case .none, .usable: return nil
        case .missing: return String(localized: "Image not found. Choose it again.")
        case .rejected: return String(localized: "The saved image can't be used. Choose it again.")
        }
    }

    var body: some View {
        Section("Background") {
            TerminalBackgroundControls(
                current: snapshot.settings,
                isImporting: importTask != nil,
                message: message,
                identifierPrefix: "appearance-background",
                update: { transform in
                    snapshot.settings = editor.update(transform)
                },
                images: store.backgroundImages,
                onPickedLibraryImage: startAdopt(ofLibraryPath:),
                onRemoveImage: {
                    cancelImport()
                    snapshot = editor.removeImage()
                }
            )
            Text("Each Tab keeps its own copy of the image in memory. Image opacity is relative to terminal opacity.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Below 100%, the desktop and other windows show through, except in full screen.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Restore Defaults") {
                    cancelImport()
                    snapshot = editor.reset()
                }
                .accessibilityIdentifier("appearance-background.restore-defaults")
            }
        }
    }

    private func cancelImport() {
        importTask?.cancel()
        importTask = nil
        importError = nil
    }

    /// Not cancelled on disappear, so closing Settings doesn't lose the pick.
    private func startAdopt(ofLibraryPath libraryPath: String) {
        cancelImport()
        let importer = store.appWideBackgroundImageImporter
        let editor = editor
        let retaining = editor.stored.imagePath
        let sources = store.backgroundImages.pickSources
        importTask = Task {
            let adopted = await importer.adoptImage(path: libraryPath, from: sources, retaining: retaining)
            guard !Task.isCancelled else { return }
            if let adopted {
                snapshot = editor.pickImage(path: adopted)
            } else {
                importError = String(localized: "That image could not be read.")
            }
            importTask = nil
        }
    }
}

private struct NotificationsSettingsView: View {
    @Environment(\.appStateStore) private var store
    @AppStorage(SettingsPreference.bellSoundKey) private var bellSound: Bool = SettingsPreference.defaultBellSound
    @AppStorage(SettingsPreference.systemNotificationsKey) private var systemNotifications: Bool = SettingsPreference.defaultSystemNotifications
    @AppStorage(SettingsPreference.summarizeNotificationsWithAIKey) private var summarizeWithAI: Bool = SettingsPreference.defaultSummarizeNotificationsWithAI

    private var aiSummarySupported: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    var body: some View {
        Form {
            Section("Bell") {
                Toggle("Play sound", isOn: $bellSound)
                Toggle("Show system notifications", isOn: Binding(
                    get: { systemNotifications },
                    set: { systemNotifications = $0; store?.systemNotificationsSettingChanged() }
                ))
                Toggle("Use Apple Intelligence to summarize notifications", isOn: $summarizeWithAI)
                    .disabled(!aiSummarySupported)
                if aiSummarySupported {
                    Text("Generates a short description of each notification a program sends, so bursts are distinguishable. Plain bells and `batty notify` keep their own text. On-device only.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Requires macOS 26")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text("Per-Session mute lives on the Session row's right-click menu.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
        }
        .formStyle(.grouped)
        .padding(20)
    }
}

// MARK: - Advanced

@Observable
private final class CLIInstallModel {
    enum State {
        case checking
        case installed
        case installedElsewhere(String)
        case notInstalled
        case blockedByFile
        case installing
        case uninstalling
        case failed(String)
    }

    var state: State = .checking

    private let installer = CLIInstaller()

    /// `batty` for Prod, `batty-beta` for Beta (#0277) — drives every
    /// piece of UI copy that names the command, so it never hardcodes
    /// `batty` for a build that actually installs as something else.
    var commandName: String { installer.commandName }
    var installPath: String { installer.installPath }

    func checkInstalled() {
        state = Self.uiState(for: installer.inspectInstallState())
    }

    func install() {
        state = .installing
        do {
            try installer.install()
            state = .installed
        } catch CLIInstallerError.cancelled {
            checkInstalled()
        } catch CLIInstallerError.blockedByFile {
            state = .blockedByFile
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func uninstall() {
        state = .uninstalling
        do {
            try installer.uninstall()
            state = .notInstalled
        } catch CLIInstallerError.cancelled {
            checkInstalled()
        } catch CLIInstallerError.blockedByFile {
            state = .blockedByFile
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private static func uiState(for installState: CLIInstaller.State) -> State {
        switch installState {
        case .installedHere: .installed
        case .installedElsewhere(let target): .installedElsewhere(target)
        case .notInstalled: .notInstalled
        case .blockedByFile: .blockedByFile
        }
    }
}

struct MCPAllToolsRow: View {
    @AppStorage(MCPToolGroupsPreference.loadAllKey) private var loadAll = MCPToolGroupsPreference.defaultLoadAll

    init() {}

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Load every MCP tool at start", isOn: $loadAll)
                .accessibilityIdentifier("settings.agents.mcpAllTools")
            Text("Agents start with the tools for Sessions, Tabs, Panes and notifications, and load servers, Projects and bells when they need them. Claude Code always gets every tool. Turn this on for another agent that doesn't see tools loaded later. Applies the next time the agent starts Batty's MCP server.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct AdvancedSettingsView: View {
    let store: AppStateStore?

    @State private var cliModel = CLIInstallModel()
    @State private var brokerModel = BrokerAgentController()
    @State private var agentModel = AgentIntegrationModel()

    var body: some View {
        Form {
            Section("Command Line and AI Agents") {
                AgentSetupIntro()
                CLIInstallRow(model: cliModel)
                AgentHostRows(model: agentModel)
                MCPAllToolsRow()
            }
            Section("Agent Instructions (optional)") {
                AgentIntegrationRows(model: agentModel)
            }
            Section("Broker Agent") {
                if brokerModel.isEmbedded {
                    BrokerAgentRow(model: brokerModel, cliCommandName: cliModel.commandName)
                } else {
                    Text("Not available in this build.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HostTerminalSettings()
            RemoteTerminalsSettingsGate(flags: store?.featureFlags) { RemoteTerminalsSettings(flags: $0) }
            Section("Memory") {
                FootprintSoftLimitRow()
            }
            Section("Diagnostics") {
                BellDecisionExportRow(store: store)
                BellCaptureRow(store: store)
            }
        }
        .formStyle(.grouped)
        .padding(20)
        .onAppear {
            cliModel.checkInstalled()
            brokerModel.refresh()
        }
    }
}

private struct AgentSetupIntro: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(alignment: .top) {
            Text("Batty works on its own. Set these up only if you want to run Batty from a shell or let AI coding agents open Sessions and Panes. Choose either one, or both.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Learn More") {
                HelpRequest.shared.clear()
                openWindow(id: "help")
            }
            .accessibilityIdentifier("settings.agents.help")
        }
    }
}

struct AgentHostRows: View {
    @Bindable var model: AgentIntegrationModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("MCP server and agent guidance")
            Text("Lets AI coding agents control Batty through its MCP server, with a skill that explains how. Batty keeps what you install up to date after each update.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .task { await model.loadStatus() }
        .sheet(isPresented: Binding(get: { model.isConfirming }, set: { if !$0 { model.cancel() } })) {
            AgentIntegrationConfirmationSheet(model: model)
        }
        ForEach(model.statuses) { status in
            hostRow(status)
        }
        HStack {
            Spacer()
            Button("Install Selected…") {
                let hosts = model.selectedHosts
                Task { await model.beginInstall(hosts: hosts) }
            }
            .disabled(model.isBusy || model.selectedHosts.isEmpty)
            .accessibilityIdentifier("settings.agents.install")
        }
        if case let .finished(report) = model.state {
            resultText(report.render())
        } else if let note = model.setupNote {
            resultText(note, identifier: "settings.agents.setup-note")
        }
    }

    @ViewBuilder
    private func hostRow(_ status: AgentHostStatus) -> some View {
        let slug = AgentGuidanceInstaller.slug(status.host)
        HStack {
            switch status.state {
            case .notFound, .notInstalled:
                Toggle(isOn: Binding(
                    get: { model.selectedHosts.contains(status.host) },
                    set: { on in
                        if on { model.selectedHosts.insert(status.host) } else { model.selectedHosts.remove(status.host) }
                    }
                )) {
                    labels(status)
                }
                .toggleStyle(.checkbox)
                .disabled(status.state == .notFound || model.isBusy)
                .accessibilityIdentifier("settings.agents.host.\(slug).checkbox")
            case .installed, .updateAvailable:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                labels(status)
            }
            Spacer()
            Text(statusText(status.state))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("settings.agents.host.\(slug).status")
            if case .updateAvailable = status.state {
                Button("Update…") {
                    Task { await model.beginInstall(hosts: [status.host]) }
                }
                .disabled(model.isBusy)
            }
            switch status.state {
            case .installed, .updateAvailable:
                Button("Remove…") {
                    Task { await model.beginRemove(host: status.host) }
                }
                .disabled(model.isBusy)
                .accessibilityIdentifier("settings.agents.host.\(slug).remove")
            default:
                EmptyView()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.agents.host.\(slug)")
    }

    private func labels(_ status: AgentHostStatus) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: AgentHostStatus.displayName(status.host))
            Text(status.state == .notFound ? String(localized: "Install \(AgentHostStatus.displayName(status.host)) first.") : status.writes)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func statusText(_ state: AgentHostStatus.State) -> String {
        switch state {
        case .notFound: String(localized: "Not found")
        case .notInstalled: String(localized: "Not installed")
        case let .installed(version): version.map { String(localized: "Installed (\($0))") } ?? String(localized: "Installed")
        case .updateAvailable: String(localized: "Update available")
        }
    }

    private func resultText(_ text: String, identifier: String = "settings.agents.result") -> some View {
        Text(text)
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .accessibilityIdentifier(identifier)
    }
}

private struct AgentIntegrationRows: View {
    let model: AgentIntegrationModel

    var body: some View {
        Text("Agents with the MCP server already know about Batty. To mention Batty in a project's or your agent's own instructions too:")
            .font(.caption)
            .foregroundStyle(.secondary)
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Project instructions")
                Text("Adds a Batty section to a project's AGENTS.md or CLAUDE.md.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Add to Project…") {
                chooseProject()
            }
            .disabled(model.isBusy)
            .accessibilityIdentifier("settings.agents.addToProject")
        }
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Global instructions")
                Text("Copy a prompt for your agent. It adds or updates the Batty section in the agent's own global instructions file; Batty never edits that file.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Copy Prompt") {
                SystemClipboard.general.write(AgentGlobalInstructionsPrompt.text)
            }
            .accessibilityIdentifier("settings.agents.copyGlobalPrompt")
        }
        DisclosureGroup("Show Prompt") {
            ScrollView {
                Text(AgentGlobalInstructionsPrompt.text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("settings.agents.globalPrompt")
            }
            .frame(maxHeight: 260)
        }
        switch model.state {
        case let .snippetWritten(file):
            resultText(String(localized: "Wrote \(file.path(percentEncoded: false))."))
        case let .failed(message):
            resultText(message)
        default:
            EmptyView()
        }
    }

    private func resultText(_ text: String) -> some View {
        Text(text)
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .accessibilityIdentifier("settings.agents.result")
    }

    private func chooseProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose the project folder to add a Batty section to.")
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        Task { await model.beginSnippet(directory: directory) }
    }
}

private struct AgentIntegrationConfirmationSheet: View {
    let model: AgentIntegrationModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.state {
            case let .previewing(plan):
                Text("Install MCP Server and Agent Guidance").font(.headline)
                Text("Batty will make these changes:")
                details(plan.render())
                DialogButtonRow(
                    confirm: DialogButton("Install", identifier: "settings.agents.confirm-install") {
                        Task { await model.confirmInstall() }
                    },
                    cancel: .cancel(identifier: "settings.agents.cancel") { model.cancel() }
                )
            case let .previewingRemoval(plan):
                Text("Remove from \(plan.hosts.map(AgentHostStatus.displayName).joined(separator: ", "))").font(.headline)
                Text("Batty will make these changes. Removed files are moved to a backup folder:")
                details(plan.actions.map { "  - \($0.summary)" }.joined(separator: "\n"))
                DialogButtonRow(
                    confirm: DialogButton("Remove", identifier: "settings.agents.confirm-remove") {
                        Task { await model.confirmRemove() }
                    },
                    cancel: .cancel(identifier: "settings.agents.cancel") { model.cancel() }
                )
            case let .snippetPreview(file, _):
                Text("Add Batty Section").font(.headline)
                Text("Batty will add or replace this section in \(file.path(percentEncoded: false)):")
                details(ProjectAgentSnippet.block)
                DialogButtonRow(
                    confirm: DialogButton("Add", identifier: "settings.agents.confirm-snippet") {
                        Task { await model.confirmSnippet() }
                    },
                    cancel: .cancel(identifier: "settings.agents.cancel") { model.cancel() }
                )
            default:
                EmptyView()
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func details(_ text: String) -> some View {
        ScrollView {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 260)
    }
}

/// #0297: exports `AppStateStore.bellDecisionHistory` — the in-memory
/// ring buffer of the most recent `BellDecisionHistory.capacity` bell/
/// notification decisions — so the user can find out what's generating
/// unwanted notifications. Nothing here is written anywhere until the user
/// presses Copy or Save; see `BellDecisionHistory`'s type doc comment for
/// why collection itself has no on/off toggle.
private struct BellDecisionExportRow: View {
    let store: AppStateStore?

    var body: some View {
        if let store {
            content(for: store.bellDecisionHistory)
        } else {
            Text("Not available.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func content(for history: BellDecisionHistory) -> some View {
        HStack {
            Text("\(history.records.count) of \(BellDecisionHistory.capacity) decisions collected")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Copy") {
                copyToPasteboard(history.records)
            }
            .disabled(history.records.isEmpty)
            Button("Save to File…") {
                saveToFile(history.records)
            }
            .disabled(history.records.isEmpty)
            Button("Clear", role: .destructive) {
                history.clear()
            }
            .disabled(history.records.isEmpty)
        }
        Text("Batty keeps the most recent \(BellDecisionHistory.capacity) bell and notification decisions in memory for this app session — which gate suppressed each one, or that it was submitted — so you can trace unwanted notifications back to their source. Session and tab titles and notification text are included as written. Nothing is written to disk until you choose Save; Copy places the same text on the system pasteboard, where every running app can read it and, with Handoff on, it can sync to your other devices. Clear (or quitting Batty) is the only way to drop what's collected so far.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func copyToPasteboard(_ records: [BellDecisionRecord]) {
        SystemClipboard.general.write(BellDecisionFormat.exportText(records))
    }

    /// Unlike `copyToPasteboard`, a write failure here is silent to the
    /// user by default — the panel just closes — so round-1 review's
    /// finding stands: this is the deliverable path (the whole feature is
    /// "get the data out"), and it needs its own error surface rather than
    /// `try?` swallowing whatever `Data.write` throws (permission denied,
    /// disk full, a volume that went away between panel and write).
    private func saveToFile(_ records: [BellDecisionRecord]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "batty-bell-decisions-\(Self.filenameTimestamp()).txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try BellDecisionFormat.exportText(records).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            logger.error("saveToFile failed: \(error.localizedDescription, privacy: .public)")
            let alert = NSAlert()
            alert.messageText = String(localized: "Couldn't Save Bell Decisions")
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        }
    }

    private static func filenameTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.string(from: Date())
    }
}

/// #0523: opt-in capture log of each Bell event's raw input and the text
/// Batty showed for it. Off by default; the file never leaves this Mac. File
/// existence is checked off the main thread (`BellCaptureWriter`'s queue).
private struct BellCaptureRow: View {
    let store: AppStateStore?

    @AppStorage(SettingsPreference.captureBellFeedDataKey)
    private var capture: Bool = SettingsPreference.defaultCaptureBellFeedData
    @State private var fileExists = false
    @State private var confirmingClear = false

    var body: some View {
        Toggle("Capture Bell Feed data", isOn: $capture)
            .accessibilityIdentifier("settings.bellCapture.toggle")
        Text("Records each bell and notification to a file on this Mac: the notification text, Tab and Session titles, working directory, and the AI summary exchange. Terminal output can contain secrets such as tokens, passwords and keys, so review the file before sharing it. The file stays on this Mac and is never sent anywhere. It keeps about the last 2,000 records.")
            .font(.caption)
            .foregroundStyle(.secondary)
        HStack {
            Button("Reveal Capture File in Finder") {
                if let url = store?.bellCaptureWriter?.currentFileURL {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            .disabled(!fileExists)
            Spacer()
            Button("Clear Capture", role: .destructive) { confirmingClear = true }
                .accessibilityIdentifier("settings.bellCapture.clear")
        }
        .confirmationDialog(
            "Delete all captured records?",
            isPresented: $confirmingClear,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                store?.clearBellCapture()
                Task { await refresh() }
            }
            .accessibilityIdentifier("settings.bellCapture.confirm-clear")
            Button("Cancel", role: .cancel) {}
        }
        .task { await refresh() }
        .onChange(of: capture) { _, _ in Task { await refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            Task { await refresh() }
        }
    }

    private func refresh() async {
        guard let writer = store?.bellCaptureWriter else {
            fileExists = false
            return
        }
        fileExists = await writer.currentFileExists()
    }
}

private struct FootprintSoftLimitRow: View {
    @AppStorage(SettingsPreference.footprintSoftLimitGBKey)
    private var softLimitGB: Double = SettingsPreference.defaultFootprintSoftLimitGB

    var body: some View {
        Stepper(
            "Warn above \(Int(softLimitGB)) GB",
            value: $softLimitGB,
            in: 1...32,
            step: 1
        )
        Text("Batty checks its own memory footprint about once a minute. Crossing this limit posts a warning to the Bell Feed (and a system notification when Batty isn't frontmost) stating the footprint and how many Terminal Sessions are open.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

private struct BrokerAgentRow: View {
    @Bindable var model: BrokerAgentController
    let cliCommandName: String

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("XPC broker")
                Text("Lets `\(cliCommandName)` reach Batty without launching it first. Registration state only — run `\(cliCommandName) ping` to confirm it actually answers.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let lastErrorDescription = model.lastErrorDescription {
                    Text(lastErrorDescription)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            Spacer()
            switch model.state {
            case .unknown, .notRegistered:
                Button("Register") {
                    model.register()
                }
            case .requiresApproval:
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Needs approval")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text("System Settings → General → Login Items & Extensions")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button("Unregister", role: .destructive) {
                    model.unregister()
                }
            case .enabled:
                Button("Unregister", role: .destructive) {
                    model.unregister()
                }
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        }
    }
}

private struct CLIInstallRow: View {
    @Bindable var model: CLIInstallModel

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: model.commandName)
                Text("Symlinks `\(model.commandName)` to \(model.installPath). Lets you and your scripts run Batty commands in any terminal. Not needed for the MCP server.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                switch model.state {
                case .failed(let reason):
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.red)
                case .blockedByFile:
                    Text("\(model.installPath) already exists and isn't a symlink Batty created. Remove it manually, then try installing again.")
                        .font(.caption)
                        .foregroundStyle(.red)
                case .installedElsewhere(let target):
                    Text("A stale link points to \(target). Installing will replace it.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                default:
                    EmptyView()
                }
            }
            Spacer()
            switch model.state {
            case .checking:
                ProgressView().controlSize(.small)
            case .notInstalled, .installedElsewhere, .blockedByFile, .failed:
                Button("Install") {
                    model.install()
                }
            case .installed:
                Button("Uninstall", role: .destructive) {
                    model.uninstall()
                }
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .installing:
                ProgressView().controlSize(.small)
                Text("Installing\u{2026}").foregroundStyle(.secondary)
            case .uninstalling:
                ProgressView().controlSize(.small)
                Text("Uninstalling\u{2026}").foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.cli.row")
    }
}
