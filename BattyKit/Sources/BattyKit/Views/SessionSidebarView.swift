// SessionSidebarView.swift

import SwiftUI

public struct SessionSidebarView: View {
    @Bindable public var windowRuntime: WindowRuntime
    public let store: AppStateStore
    @Environment(\.themeChrome) private var themeChrome
    @Environment(\.windowIsSeeThrough) private var windowIsSeeThrough
    @State private var renamingSessionID: UUID?
    @State private var renameDraft: String = ""
    @State private var themingSessionID: UUID?
    @State private var coloringSessionID: UUID?
    @State private var symbolSessionID: UUID?
    @State private var backgroundSettingsPaneID: UUID?
    @State private var backgroundSettingsSessionID: UUID?
    @AppStorage private var separatesTopSessions: Bool

    private var sidebarFill: Color? {
        WindowSeeThrough.sidebarFill(isSeeThrough: windowIsSeeThrough, chromeBackground: themeChrome?.chromeBackground)
    }

    public init(store: AppStateStore, windowRuntime: WindowRuntime) {
        self.store = store
        self.windowRuntime = windowRuntime
        _separatesTopSessions = AppStorage(
            wrappedValue: SettingsPreference.defaultAutoPromoteSessions,
            SettingsPreference.autoPromoteSessionsKey,
            store: store.preferences
        )
    }

    static let rowBackgroundProblemMessage = String(localized: "This Project's background image couldn't be used. Edit the Project to choose it again.")

    /// The Session's title, then the background image warning while the row shows it.
    static func rowAccessibilityLabel(for session: SessionRuntime) -> String {
        guard session.projectBackgroundImageProblem != nil else { return session.title }
        return "\(session.title), \(rowBackgroundProblemMessage)"
    }

    /// "selected" / "unselected", then ", N unseen" while the Session has
    /// unseen bell events, then ", Project, <symbol name> symbol" when the Session is
    /// backed by a Project, ", background image problem" when its Project's
    /// image was left out, and the Reminder state (", reminder pending: ..." or
    /// ", reminder due") last. The row hides its children from accessibility, so
    /// this value is the only place its icon and numeric badge are readable.
    static func rowAccessibilityValue(
        for session: SessionRuntime,
        isSelected: Bool,
        projectSymbol: ProjectSymbol? = nil,
        iconName: String? = nil,
        projectSymbolName: String? = nil,
        reminder: String? = nil,
        tint: String? = nil,
        sessionSymbolName: String? = nil
    ) -> String {
        var value = isSelected ? "selected" : "unselected"
        if session.unseenBellCount > 0 { value += ", \(session.unseenBellCount) unseen" }
        if let projectSymbol { value += ", Project, \(ProjectAppearance.displayName(symbol: projectSymbol, customName: projectSymbolName)) symbol" }
        if projectSymbol == nil, let sessionSymbolName, !sessionSymbolName.isEmpty {
            value += ", symbol \(ProjectAppearance.legacySymbol(forSystemName: sessionSymbolName)?.displayName ?? sessionSymbolName)"
        }
        if let tint { value += ", tint \(tint)" }
        if let iconName { value += ", icon \(iconName)" }
        if session.projectBackgroundImageProblem != nil { value += ", background image problem" }
        if let reminder { value += ", \(reminder)" }
        return value
    }

    /// The symbol whose name the row's value carries: nil for a plain Session.
    static func rowProjectSymbol(projectID: UUID?, symbol: ProjectSymbol?) -> ProjectSymbol? {
        guard projectID != nil else { return nil }
        return symbol ?? .default
    }

    /// The Project part of the row's value names the Project's symbol for
    /// VoiceOver, but not the SF Symbol itself, and says nothing about the
    /// plain Session circle. A UI test that asserts the
    /// drawn SF Symbol reads it from the row's value. Off unless the harness
    /// asks, so VoiceOver never speaks SF Symbol names and tests that compare
    /// the value exactly are unaffected.
    private static let exposesRowIcon = UITestDriver.exposesSidebarIcons()

    fileprivate static func rowIconName(for session: SessionRuntime) -> String? {
        guard exposesRowIcon else { return nil }
        let symbol = session.projectID != nil ? (session.projectSymbol ?? .default) : nil
        return SessionRowIcon.systemName(
            projectSymbol: symbol,
            customName: session.projectSymbolName,
            sessionSymbolName: session.sessionSymbolName
        )
    }

    fileprivate static func rowTint(for session: SessionRuntime) -> String? {
        guard exposesRowIcon, let color = SessionColor(rawValue: session.colorIndex) else { return nil }
        return String(describing: color)
    }

    @ViewBuilder
    private var footerButtons: some View {
        Button {
            windowRuntime.addSession()
            windowRuntime.noteUserSelection()
        } label: {
            Image(systemName: "plus")
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.borderless)
        .help("New Session")
        .accessibilityIdentifier(SidebarFooter.addSessionIdentifier)
        Button {
            store.presentProjectPicker(in: windowRuntime)
        } label: {
            Image(systemName: SidebarFooter.openProjectSystemName)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.borderless)
        .help(SidebarFooter.openProjectHelp)
        .accessibilityLabel(SidebarFooter.openProjectLabel)
        .accessibilityIdentifier(SidebarFooter.openProjectIdentifier)
    }

    public var body: some View {
        SessionSidebarOutline(
            windowRuntime: windowRuntime,
            store: store,
            style: SidebarRowStyle(
                accent: themeChrome?.accent,
                sidebarFill: sidebarFill,
                selectionTint: WindowSeeThrough.sidebarSelectionTint(
                    isSeeThrough: windowIsSeeThrough,
                    themeTint: themeChrome?.sidebarSelectionTint
                ),
                divider: themeChrome?.divider
            ),
            actions: SidebarRowActions(
                onRename: { session in
                    renameDraft = session.title
                    open { renamingSessionID = session.id }
                },
                onTheme: { id in open { themingSessionID = id } },
                onSetColor: { id in open { coloringSessionID = id } },
                onSetSymbol: { id in open { symbolSessionID = id } },
                onBackground: { id in open { backgroundSettingsSessionID = id } },
                onPaneBackground: { id in open { backgroundSettingsPaneID = id } }
            ),
            separatesTopSessions: separatesTopSessions
        )
        .background(sidebarFill ?? Color.clear)
        .navigationTitle(Text(verbatim: "Batty"))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Group {
                if windowRuntime.sidebarStyle == .symbols {
                    VStack(spacing: 4) {
                        footerButtons
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    HStack {
                        footerButtons
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                }
            }
            // The names footer's fixed buttons would otherwise hold the
            // column at ~84 pt, so the style command's `setPosition` to the
            // rail (made before SwiftUI restacks the footer) is clamped.
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipped()
            .padding(.vertical, 6)
            .background {
                if let bg = sidebarFill {
                    bg.overlay(themeChrome?.divider ?? Color.clear, alignment: .top)
                } else {
                    Color.clear.background(.bar)
                }
            }
        }
        .sheet(item: renamingBinding) { session in
            RenameSessionSheet(
                title: $renameDraft,
                onCommit: {
                    guard renamingSessionID != nil else { return }
                    windowRuntime.renameSession(id: session.id, to: renameDraft)
                    renamingSessionID = nil
                },
                onCancel: { renamingSessionID = nil }
            )
        }
        .sheet(item: symbolBinding) { session in
            SymbolPickerSheet(
                selectedName: session.sessionSymbolName ?? "",
                color: session.sessionColor.color,
                identifierPrefix: "session-symbol",
                usesReturnKeyMonitor: false,
                choose: {
                    guard symbolSessionID != nil else { return }
                    windowRuntime.setSessionSymbol(id: session.id, to: $0)
                    symbolSessionID = nil
                },
                cancel: { symbolSessionID = nil }
            )
        }
        .sheet(item: themingBinding, onDismiss: { store.endSessionThemePreviews(in: windowRuntime) }) { session in
            SessionThemeSelectorView(
                isPresented: themingPresentedBinding,
                store: store,
                session: session
            )
        }
        .sheet(item: coloringBinding) { session in
            SessionColorPickerView(
                isPresented: coloringPresentedBinding,
                windowRuntime: windowRuntime,
                sessionID: session.id,
                currentIndex: session.colorIndex,
                isOverride: session.colorOverride
            )
        }
        .sheet(item: backgroundSettingsBinding) { pane in
            BackgroundOverrideSettingsView(
                isPresented: backgroundSettingsPresentedBinding,
                target: pane,
                scope: .pane(pane),
                appWide: store.backgroundGate.settings(),
                importer: store.backgroundImageImporter,
                images: store.backgroundImages
            )
        }
        .sheet(item: sessionBackgroundBinding) { session in
            BackgroundOverrideSettingsView(
                isPresented: sessionBackgroundPresentedBinding,
                target: session,
                scope: .session,
                appWide: store.backgroundGate.settings(),
                importer: store.backgroundImageImporter,
                images: store.backgroundImages
            )
        }
    }

    private func open(_ present: () -> Void) {
        store.sheetOpens(on: windowRuntime.id)
        present()
    }

    private var renamingBinding: Binding<SessionRuntime?> {
        Binding(
            get: { windowRuntime.sessions.first { $0.id == renamingSessionID } },
            set: { renamingSessionID = $0?.id }
        )
    }

    private var symbolBinding: Binding<SessionRuntime?> {
        Binding(
            get: { windowRuntime.sessions.first { $0.id == symbolSessionID } },
            set: { symbolSessionID = $0?.id }
        )
    }

    private var themingBinding: Binding<SessionRuntime?> {
        Binding(
            get: { windowRuntime.sessions.first { $0.id == themingSessionID } },
            set: { themingSessionID = $0?.id }
        )
    }

    private var themingPresentedBinding: Binding<Bool> {
        Binding(
            get: { themingSessionID != nil },
            set: { if !$0 { themingSessionID = nil } }
        )
    }

    /// A closed Pane makes the lookup `nil`, which dismisses the sheet.
    private var backgroundSettingsBinding: Binding<PaneRuntime?> {
        Binding(
            get: {
                guard let backgroundSettingsPaneID else { return nil }
                return windowRuntime.sessions.lazy
                    .flatMap(\.tree.allPanes)
                    .first { $0.id == backgroundSettingsPaneID }
            },
            set: { backgroundSettingsPaneID = $0?.id }
        )
    }

    private var backgroundSettingsPresentedBinding: Binding<Bool> {
        Binding(
            get: { backgroundSettingsPaneID != nil },
            set: { if !$0 { backgroundSettingsPaneID = nil } }
        )
    }

    /// A closed Session makes the lookup `nil`, which dismisses the sheet.
    private var sessionBackgroundBinding: Binding<SessionRuntime?> {
        Binding(
            get: {
                guard let backgroundSettingsSessionID else { return nil }
                return windowRuntime.sessions.first { $0.id == backgroundSettingsSessionID }
            },
            set: { backgroundSettingsSessionID = $0?.id }
        )
    }

    private var sessionBackgroundPresentedBinding: Binding<Bool> {
        Binding(
            get: { backgroundSettingsSessionID != nil },
            set: { if !$0 { backgroundSettingsSessionID = nil } }
        )
    }

    private var coloringBinding: Binding<SessionRuntime?> {
        Binding(
            get: { windowRuntime.sessions.first { $0.id == coloringSessionID } },
            set: { coloringSessionID = $0?.id }
        )
    }

    private var coloringPresentedBinding: Binding<Bool> {
        Binding(
            get: { coloringSessionID != nil },
            set: { if !$0 { coloringSessionID = nil } }
        )
    }

}

extension SessionSidebarView {
    /// A Session cell's SwiftUI root. Each cell is its own hosting root and
    /// inherits nothing from the window's tree, so it gets the store here.
    static func sessionCell(
        session: SessionRuntime,
        store: AppStateStore,
        windowRuntime: WindowRuntime,
        accent: Color?,
        actions: @escaping () -> SidebarRowActions
    ) -> AnyView {
        AnyView(
            SessionSidebarRow(
                session: session,
                store: store,
                windowRuntime: windowRuntime,
                accent: accent,
                onRename: { actions().onRename(session) },
                onTheme: { actions().onTheme(session.id) },
                onSetColor: { actions().onSetColor(session.id) },
                onSetSymbol: { actions().onSetSymbol(session.id) },
                onBackground: { actions().onBackground(session.id) }
            )
            .environment(\.appStateStore, store)
            .padding(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: -4))
        )
    }

    /// The rail's Session cell: the symbol alone, badges on its corners.
    static func railCell(
        session: SessionRuntime,
        store: AppStateStore,
        windowRuntime: WindowRuntime,
        accent: Color?,
        actions: @escaping () -> SidebarRowActions
    ) -> AnyView {
        AnyView(
            SessionRailRow(
                session: session,
                store: store,
                windowRuntime: windowRuntime,
                accent: accent,
                onRename: { actions().onRename(session) },
                onTheme: { actions().onTheme(session.id) },
                onSetColor: { actions().onSetColor(session.id) },
                onSetSymbol: { actions().onSetSymbol(session.id) },
                onBackground: { actions().onBackground(session.id) }
            )
            .environment(\.appStateStore, store)
        )
    }

    static func reminderState(for session: SessionRuntime, store: AppStateStore) -> String? {
        if let reminder = session.reminder {
            let detail = ReminderActions.detail(for: reminder, store: store)
            return detail.map { "reminder pending: \($0)" } ?? "reminder pending"
        }
        if store.firedReminders.unseenSessionIDs.contains(session.id) {
            return "reminder due"
        }
        return nil
    }

    static func paneCell(
        pane: PaneRuntime,
        session: SessionRuntime,
        windowRuntime: WindowRuntime,
        accent: Color?,
        onBackgroundSettings: @escaping () -> Void
    ) -> AnyView {
        AnyView(
            PaneRow(
                pane: pane,
                session: session,
                windowRuntime: windowRuntime,
                accent: accent,
                onBackgroundSettings: onBackgroundSettings
            )
            // Without `.contain`, SwiftUI on macOS folds PaneRow's
            // HStack into a single accessibility leaf and this
            // identifier spreads to every child — including the
            // eye toggle's own `pane-eye-toggle.<uuid>` below,
            // which the outer identifier here would otherwise
            // silently win over. Same mechanism, same fix, as
            // the tab bar's `tab-chip.<title>` vs. its children.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("pane-row.\(pane.id.uuidString)")
            .padding(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 8))
        )
    }
}

/// One Session's Sidebar row, the root of its outline cell. It reads the
/// per-Session `isSelected`, so a switch re-renders only the two rows it
/// crosses (#0604). Pane rows are the outline's children, unselectable
/// through `SessionSidebarCoordinator`'s `shouldSelectItem`.
private struct SessionSidebarRow: View {
    let session: SessionRuntime
    let store: AppStateStore
    let windowRuntime: WindowRuntime
    let accent: Color?
    let onRename: () -> Void
    let onTheme: () -> Void
    let onSetColor: () -> Void
    let onSetSymbol: () -> Void
    let onBackground: () -> Void

    /// The row merges every accessibility child into one element, so the
    /// Reminder badge is hidden from accessibility and its state rides on
    /// the row's value instead: "reminder pending: <time and note>" or
    /// "reminder due".
    private var reminderState: String? {
        SessionSidebarView.reminderState(for: session, store: store)
    }

    var body: some View {
        // Without an element of its own, the row's accessible leaves each
        // inherit the identifier, and folding them joins the copies with
        // "-". So the row, Reminder badge included, hides its children and
        // states its own label and value; the badge's state rides on that
        // value.
        HStack(spacing: 4) {
            SessionRow(
                session: session,
                store: store,
                windowRuntime: windowRuntime,
                accent: accent,
                onRename: onRename,
                onTheme: onTheme,
                onSetColor: onSetColor,
                onSetSymbol: onSetSymbol,
                onBackground: onBackground
            )
            ReminderBadge(session: session, store: store, accent: accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .contextMenu {
            SessionRowMenu(
                session: session,
                store: store,
                windowRuntime: windowRuntime,
                onRename: onRename,
                onTheme: onTheme,
                onSetColor: onSetColor,
                onSetSymbol: onSetSymbol,
                onBackground: onBackground
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SessionSidebarView.rowAccessibilityLabel(for: session))
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("session-row.\(session.title)")
        .accessibilityValue(SessionSidebarView.rowAccessibilityValue(for: session, isSelected: session.isSelected, projectSymbol: SessionSidebarView.rowProjectSymbol(projectID: session.projectID, symbol: session.projectSymbol), iconName: SessionSidebarView.rowIconName(for: session), projectSymbolName: session.projectSymbolName, reminder: reminderState, tint: SessionSidebarView.rowTint(for: session), sessionSymbolName: session.projectID == nil ? session.sessionSymbolName : nil))
    }
}

/// One Session in the symbols-only rail. Same accessibility element,
/// identifier, value and context menu as `SessionSidebarRow`, so VoiceOver
/// and UI-test lookups don't change with the style.
private struct SessionRailRow: View {
    let session: SessionRuntime
    let store: AppStateStore
    let windowRuntime: WindowRuntime
    let accent: Color?
    let onRename: () -> Void
    let onTheme: () -> Void
    let onSetColor: () -> Void
    let onSetSymbol: () -> Void
    let onBackground: () -> Void

    private var cornerGlyph: SessionRailBadge.Glyph? {
        SessionRailBadge.cornerGlyph(
            reminderDue: store.firedReminders.unseenSessionIDs.contains(session.id),
            imageProblem: session.projectBackgroundImageProblem != nil,
            reminderPending: session.reminder != nil
        )
    }

    private func glyphColor(_ glyph: SessionRailBadge.Glyph) -> Color {
        switch glyph {
        case .reminderDue: accent ?? Color.accentColor
        case .imageProblem: .orange
        case .reminderPending: .secondary
        }
    }

    var body: some View {
        SessionRowIconView(
            isProjectBacked: session.projectID != nil,
            projectSymbol: session.projectSymbol,
            projectSymbolName: session.projectSymbolName,
            sessionSymbolName: session.sessionSymbolName,
            color: session.sessionColor
        )
        .imageScale(.large)
        .frame(width: 28, height: 28)
        .overlay(alignment: .topTrailing) {
            if let count = SessionRailBadge.countText(session.unseenBellCount) {
                Text(verbatim: count)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 3)
                    .frame(minWidth: 14, minHeight: 14)
                    .background(Capsule().fill(accent ?? Color.accentColor))
                    .offset(x: 6, y: -5)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let glyph = cornerGlyph {
                Image(systemName: glyph.systemName)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(glyphColor(glyph))
                    .offset(x: 6, y: 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .help(session.title)
        .contextMenu {
            SessionRowMenu(
                session: session,
                store: store,
                windowRuntime: windowRuntime,
                onRename: onRename,
                onTheme: onTheme,
                onSetColor: onSetColor,
                onSetSymbol: onSetSymbol,
                onBackground: onBackground
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SessionSidebarView.rowAccessibilityLabel(for: session))
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("session-row.\(session.title)")
        .accessibilityValue(SessionSidebarView.rowAccessibilityValue(for: session, isSelected: session.isSelected, projectSymbol: SessionSidebarView.rowProjectSymbol(projectID: session.projectID, symbol: session.projectSymbol), iconName: SessionSidebarView.rowIconName(for: session), projectSymbolName: session.projectSymbolName, reminder: SessionSidebarView.reminderState(for: session, store: store), tint: SessionSidebarView.rowTint(for: session), sessionSymbolName: session.projectID == nil ? session.sessionSymbolName : nil))
    }
}

/// The Sidebar footer's buttons. The Open Project button presents the picker
/// on the window that owns the Sidebar through
/// `AppStateStore.presentProjectPicker(in:)`, so no notification and no
/// key-window check is involved.
enum SidebarFooter {
    static let addSessionIdentifier = "session-sidebar.add-session-button"
    static let openProjectIdentifier = "session-sidebar.open-project-button"
    static let openProjectSystemName = "briefcase"
    static let openProjectHelp = "Open Project\u{2026}"
    static let openProjectLabel = "Open Project"
}

/// Which SF Symbol a Sidebar Session row draws. `projectSymbol` is nil for a
/// plain Session.
enum SessionRowIcon {
    static let plainSystemName = "circle.fill"

    static func systemName(projectSymbol: ProjectSymbol?, customName: String? = nil, sessionSymbolName: String? = nil) -> String {
        guard let projectSymbol else {
            if let sessionSymbolName, !sessionSymbolName.isEmpty, ProjectSymbol.exists(sessionSymbolName) {
                return sessionSymbolName
            }
            return plainSystemName
        }
        return ProjectAppearance.systemName(symbol: projectSymbol, customName: customName)
    }
}

private struct SessionRowIconView: View {
    let isProjectBacked: Bool
    let projectSymbol: ProjectSymbol?
    let projectSymbolName: String?
    let sessionSymbolName: String?
    let color: SessionColor

    private static let width: CGFloat = 18

    var body: some View {
        let symbol = isProjectBacked ? (projectSymbol ?? .default) : nil
        let name = SessionRowIcon.systemName(projectSymbol: symbol, customName: projectSymbolName, sessionSymbolName: sessionSymbolName)
        if name != SessionRowIcon.plainSystemName {
            Image(systemName: name)
                .foregroundStyle(color.color)
                .frame(width: Self.width)
        } else {
            Image(systemName: name)
                .imageScale(.small)
                .foregroundStyle(color.color)
                .frame(width: Self.width)
        }
    }
}

/// The Sidebar row's Reminder marker: a plain image with a tooltip, never a
/// button, in a fixed 16 x 16 frame so it never changes the row's height. A
/// pending Reminder shows a clock; a Reminder that has fired and whose feed
/// entry is still unseen shows an accent alarm until the user acknowledges
/// it. Nothing is drawn, and no space reserved, otherwise. Only rows with a
/// fired Reminder track `entries`, for the alarm's tooltip. Any relative
/// time is computed when the tooltip is rendered; no timer writes observed
/// state.
private struct ReminderBadge: View {
    private static let side: CGFloat = 16

    let session: SessionRuntime
    let store: AppStateStore
    let accent: Color?

    var body: some View {
        if let reminder = session.reminder {
            Image(systemName: "clock")
                .imageScale(.small)
                .foregroundStyle(.secondary)
                .frame(width: Self.side, height: Self.side)
                .help(ReminderActions.detail(for: reminder, store: store) ?? "")
                .accessibilityHidden(true)
        } else if store.firedReminders.unseenSessionIDs.contains(session.id) {
            Image(systemName: "alarm.fill")
                .imageScale(.small)
                .foregroundStyle(accent ?? Color.accentColor)
                .frame(width: Self.side, height: Self.side)
                .help(dueHelp)
                .accessibilityHidden(true)
        }
    }

    private var dueHelp: String {
        guard let fired = store.firedReminders.item(forSessionID: session.id) else {
            return String(localized: "Reminder is due")
        }
        let text = fired.displayText(sessionTitle: session.title)
        let time = ReminderFormat.time(fired.dueAt, calendar: store.reminderScheduler.calendar)
        let when = fired.requestedBy.map { "\(time) \($0.phrase)" } ?? time
        return String(localized: "Reminder at \(when) \u{2014} \(text)")
    }
}

private struct SessionRow: View {
    @Bindable var session: SessionRuntime
    let store: AppStateStore
    let windowRuntime: WindowRuntime
    let accent: Color?
    let onRename: () -> Void
    let onTheme: () -> Void
    let onSetColor: () -> Void
    let onSetSymbol: () -> Void
    let onBackground: () -> Void

    var body: some View {
        HStack {
            Label {
                Text(session.title)
                    .lineLimit(1)
            } icon: {
                SessionRowIconView(
                    isProjectBacked: session.projectID != nil,
                    projectSymbol: session.projectSymbol,
                    projectSymbolName: session.projectSymbolName,
                    sessionSymbolName: session.sessionSymbolName,
                    color: session.sessionColor
                )
            }
            Spacer()
            if session.unseenBellCount > 0 {
                Text(verbatim: "\(session.unseenBellCount)")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().stroke(accent ?? Color.accentColor, lineWidth: 1))
                    .help("\(session.unseenBellCount) unseen bell event(s)")
            }
            if session.projectBackgroundImageProblem != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help(SessionSidebarView.rowBackgroundProblemMessage)
            }
        }
        .contentShape(Rectangle())
    }
}

/// The Session row's context menu, attached to the whole row, so a
/// right-click anywhere on the row opens it.
private struct SessionRowMenu: View {
    let session: SessionRuntime
    let store: AppStateStore
    let windowRuntime: WindowRuntime
    let onRename: () -> Void
    let onTheme: () -> Void
    let onSetColor: () -> Void
    let onSetSymbol: () -> Void
    let onBackground: () -> Void

    var body: some View {
        Button("Rename") { onRename() }
        Button("Reset Name") {
            windowRuntime.clearSessionName(id: session.id)
        }
        .disabled(AppStateStore.isDefaultSessionTitle(session.title))
        Divider()
        Button("Set Color\u{2026}") { onSetColor() }
        if session.colorOverride || windowRuntime.hasRememberedColor(forSessionID: session.id) {
            Button("Reset Color") {
                windowRuntime.resetSessionColor(id: session.id)
            }
        }
        if session.projectID == nil {
            Button("Set Symbol\u{2026}") { onSetSymbol() }
                .accessibilityIdentifier("menu.sidebar.setSymbol")
            if session.sessionSymbolName != nil || windowRuntime.hasRememberedSymbol(forSessionID: session.id) {
                Button("Reset Symbol") {
                    windowRuntime.resetSessionSymbol(id: session.id)
                }
                .accessibilityIdentifier("menu.sidebar.resetSymbol")
            }
        }
        Divider()
        Button("Set Session Theme\u{2026}") { onTheme() }
        if session.themeOverride != nil {
            Button("Clear Session Theme") {
                store.clearSessionTheme(session, in: windowRuntime)
            }
        }
        Button("Set Session Background\u{2026}") { onBackground() }
        if session.backgroundOverride != nil {
            Button("Clear Session Background") {
                session.setBackgroundOverride(nil)
            }
        }
        Divider()
        Button(session.notificationsMuted
            ? String(localized: "Unmute Notifications")
            : String(localized: "Mute Notifications")) {
            session.notificationsMuted.toggle()
        }
        ReminderMenuItems(
            store: store,
            hasSession: true,
            hasReminder: session.reminder != nil,
            shortcut: ShortcutsStore.shared.keyboardShortcut(for: .remindMe),
            firstItemIdentifier: "menu.sidebar.remind.\(session.title)",
            target: { (windowRuntime, session) })
        let saveMenu = SaveSessionAsProject.menuModel(store: store, session: session)
        Divider()
        if let target = saveMenu.updateTarget {
            Button("Edit Project\u{2026}") {
                SaveSessionAsProject.editProject(session: session, store: store)
            }
            .accessibilityIdentifier("menu.sidebar.editProject")
            Button(String(localized: "Update \u{201C}\(target.name)\u{201D}\u{2026}", comment: "Sidebar context menu: replace the stored Project's layout and Tabs with this Session")) {
                SaveSessionAsProject.begin(session: session, destination: .update(target.id), store: store)
            }
            Button("Save as New Project\u{2026}") {
                SaveSessionAsProject.begin(session: session, destination: .newProject, store: store)
            }
        } else {
            Button("Save as Project\u{2026}") {
                SaveSessionAsProject.begin(session: session, destination: .newProject, store: store)
            }
        }
        Divider()
        SessionCloseMenuItem(session: session, store: store, windowRuntime: windowRuntime)
    }
}

/// Apart from the menu, so that a remote Tab that connects or ends updates this
/// item and not the whole menu.
private struct SessionCloseMenuItem: View {
    let session: SessionRuntime
    let store: AppStateStore
    let windowRuntime: WindowRuntime

    var body: some View {
        if store.canDetach(session) {
            Button("Detach Project") { store.detachProject(sessionID: session.id) }
                .accessibilityIdentifier("menu.sidebar.detachProject")
            if let server = store.endProjectServer(session) {
                Button(AppStateStore.endProjectTitle(on: server), role: .destructive) { ProjectOpenPresenter.end(sessionID: session.id, in: store) }
                    .accessibilityIdentifier("menu.sidebar.endProject")
            }
        } else {
            if store.canStartAgain(session) {
                Button("Start Project Again") { ProjectOpenPresenter.startAgain(sessionID: session.id, in: store) }
                    .accessibilityIdentifier("menu.sidebar.startProjectAgain")
            }
            Button("Close", role: .destructive) { windowRuntime.requestRemoveSession(id: session.id, endsRemote: true) }
        }
    }
}

struct PaneRow: View {
    @Bindable var pane: PaneRuntime
    @Bindable var session: SessionRuntime
    @Bindable var windowRuntime: WindowRuntime
    let accent: Color?
    let onBackgroundSettings: () -> Void

    /// Column/row position (`1/1`, `2/1`, `1/3`, …) instead of the pane's
    /// path — the path gave no way to tell where a pane sat in the split
    /// layout and went stale on `cd` (#0259) — with the pane's **first**
    /// tab's chip value appended (#0260), so the row and that tab's chip
    /// always agree. "First" means first in tab order, independent of
    /// which tab is active or how tabs get reordered — the row describes
    /// the *pane*, and a pane's identity-bearing tab is its first one, the
    /// same rule ``AppStateStore``'s session anchor-tab naming uses one
    /// level up. Hidden panes keep the same coordinates as their tree slot.
    private var paneLabel: String {
        Self.label(
            position: session.tree.panePositions[pane.id]?.label ?? "?/?",
            firstTab: pane.tabs.first,
            kind: pane.kind
        )
    }

    /// `kind` defaults to `.terminal` so every existing call site (and
    /// `TabAutoNamingTests`' direct calls) keeps compiling and behaving
    /// unchanged. For a non-terminal pane, `firstTab` is a structural
    /// placeholder `PaneView` never renders (`PaneRuntime.kind`'s doc
    /// comment) — labeling the sidebar row from it would render
    /// `"2/1 — Tab"` on a Git Status pane, which looks broken (#0315 review
    /// round 1, finding 3). Label from the kind's display name instead.
    static func label(position: String, firstTab: TabRuntime?, kind: PaneContentKind = .terminal) -> String {
        guard kind == .terminal else { return "\(position) — \(kind.displayName)" }
        guard let firstTab else { return position }
        return "\(position) — \(TabTitleFormatter.chipTitle(for: firstTab))"
    }

    /// Eye can always be toggled to show; can only hide when other visible panes exist.
    private var eyeEnabled: Bool {
        pane.isHidden || session.tree.visiblePanes.count > 1
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(paneLabel)
                .font(.caption)
                .lineLimit(1)
                .foregroundStyle(pane.isHidden ? Color.secondary : Color.primary)

            Spacer()

            if pane.unseenBellCount > 0 {
                Text(verbatim: "\(pane.unseenBellCount)")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().stroke(accent ?? Color.accentColor, lineWidth: 1))
                    .help("\(pane.unseenBellCount) unseen bell event(s)")
            }

            if pane.kind == .terminal {
                Button(action: onBackgroundSettings) {
                    Image(systemName: pane.showsCustomBackground ? "gearshape.fill" : "gearshape")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .help("Pane Background…")
                .accessibilityIdentifier("pane-background-settings.\(pane.id.uuidString)")
                .accessibilityValue(pane.showsCustomBackground ? "custom" : "following")
            }

            // The single visibility control: shows current state
            // (eye = visible, eye.slash = hidden), click toggles.
            Button {
                toggleVisibility()
            } label: {
                Image(systemName: pane.isHidden ? "eye.slash" : "eye")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.borderless)
            .help(pane.isHidden ? "Show pane" : "Hide pane")
            .disabled(!eyeEnabled)
            .accessibilityIdentifier("pane-eye-toggle.\(pane.id.uuidString)")
            .accessibilityValue(pane.isHidden ? "hidden" : "visible")
        }
        .contentShape(Rectangle())
        .onTapGesture {
            activate()
        }
    }

    /// Toggle hide/show through WindowRuntime so every entry point drives
    /// TerminalHostStore and the last-visible guard together. Event-origin
    /// (button tap) — safe per `docs/swiftui-observation-rules.md`.
    private func toggleVisibility() {
        if pane.isHidden {
            windowRuntime.showPane(id: pane.id)
        } else {
            windowRuntime.hidePane(id: pane.id)
        }
    }

    /// Row tap: select the owning session, restore the pane if hidden
    /// (#0256's "selecting a hidden pane's row restores it"), and focus it.
    /// Event-origin writes; the Sidebar outline never selects a pane row, so
    /// this is the row's only activation path (#0258).
    private func activate() {
        windowRuntime.activatePaneFromSidebar(sessionID: session.id, paneID: pane.id)
    }
}

struct RenameSessionSheet: View {
    @Binding var title: String
    let onCommit: () -> Void
    let onCancel: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename Session").font(.headline)
            TextField("Session name", text: $title)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit(onCommit)
                .accessibilityIdentifier("rename-session.field")
            DialogButtonRow(
                confirm: DialogButton(
                    "Rename",
                    isEnabled: !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    action: onCommit
                ),
                cancel: .cancel(action: onCancel)
            )
        }
        .padding(20)
        .frame(width: 320)
        .takesTypeAhead()
        .onAppear { isFocused = true }
    }
}
