// AppStateStore+EditVerbsXPC.swift

import BattyXPCCore
import Foundation

enum TabCloseOutcome: Equatable {
    case closed(paneClosed: Bool, sessionClosed: Bool)
    case unknownTab
    /// The Tab runs a command Batty tracks (`-c` / `--wait`) and the close
    /// wasn't forced (#0779).
    case needsConfirmation
    case refusedLastTab
}

/// The `session rename/set`, `tab rename/close`, `reminder list/cancel` and
/// `background apply` verbs. Each runs from an XPC request, so its writes
/// are event-origin and go through the same mutators the GUI uses.
extension AppStateStore {
    func sessionRenameForXPC(_ request: SessionRenameRequest) async -> CLIOutcome<SessionEditReply> {
        guard let id = request.sessionID ?? focusedSessionIDFallback(), let session = session(id: id) else {
            return .failure("unknown session id")
        }
        if let name = request.name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .failure("the name can't be empty") }
            renameSession(id: id, to: trimmed)
        } else {
            // The reply names the Session, so it waits for the folder.
            await clearSessionName(id: id)?.value
        }
        return .success(editReply(for: session))
    }

    func sessionSetForXPC(_ request: SessionSetRequest) -> CLIOutcome<SessionEditReply> {
        guard let id = request.sessionID ?? focusedSessionIDFallback(),
              let session = session(id: id), let window = windowOwning(sessionID: id)
        else { return .failure("unknown session id") }

        var colorIndex: Int?
        if let name = request.color {
            guard let index = SessionColor.allCases.firstIndex(where: { "\($0)" == name.lowercased() }) else {
                return .failure("unknown color \"\(name)\"; use one of \(ProjectVocabulary.colorNames.joined(separator: ", "))")
            }
            colorIndex = index
        }
        var symbolName: String?
        if let curated = request.symbol {
            guard let symbol = ProjectSymbol(rawValue: curated) else {
                return .failure("unknown symbol \"\(curated)\"; use one of \(ProjectVocabulary.symbolNames.joined(separator: ", "))")
            }
            symbolName = symbol.systemName
        } else if let name = request.symbolName {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, ProjectSymbol.exists(trimmed) else {
                return .failure("unknown SF Symbol \"\(name)\"")
            }
            symbolName = trimmed
        }
        if symbolName != nil || request.resetSymbol, session.projectID != nil {
            return .failure("this session is opened from a Project; change its symbol with batty project edit")
        }
        var both: GhosttyThemeDefinition?
        var dark: String?
        var light: String?
        do {
            both = try request.theme.map(Self.themeForCLI)
            dark = try request.darkTheme.map(Self.themeForCLI)?.name
            light = try request.lightTheme.map(Self.themeForCLI)?.name
        } catch {
            return .failure(error.message)
        }

        if let colorIndex {
            window.setSessionColor(id: id, to: colorIndex)
        } else if request.resetColor {
            window.resetSessionColor(id: id)
        }
        if let symbolName {
            window.setSessionSymbol(id: id, to: symbolName)
        } else if request.resetSymbol {
            window.resetSessionSymbol(id: id)
        }
        if let both {
            setSessionTheme(both, for: session)
        } else if dark != nil || light != nil {
            let current = session.themeOverride
            setSessionThemePair(ThemePair(dark: dark ?? current?.dark, light: light ?? current?.light), for: session)
        } else if request.clearTheme {
            clearSessionTheme(session, in: window)
        }
        return .success(editReply(for: session))
    }

    private struct UnknownTheme: Error {
        let message: String
    }

    /// Case-insensitive, returning the catalog's spelling.
    private static func themeForCLI(_ name: String) throws(UnknownTheme) -> GhosttyThemeDefinition {
        guard let theme = catalogTheme(named: name) else { throw UnknownTheme(message: "unknown Theme \"\(name)\"") }
        return theme
    }

    static func catalogTheme(named name: String) -> GhosttyThemeDefinition? {
        let wanted = name.lowercased()
        return BattyThemeCatalog.allThemes.first { $0.name.lowercased() == wanted }
    }

    private func editReply(for session: SessionRuntime) -> SessionEditReply {
        let colors = SessionColor.allCases
        let color = colors.indices.contains(session.colorIndex) ? "\(colors[session.colorIndex])" : "\(colors[0])"
        let drawn = Self.drawnSymbolName(of: session)
        return SessionEditReply(
            sessionID: session.id, title: session.title, color: color,
            themeDark: session.themeOverride?.dark, themeLight: session.themeOverride?.light,
            symbol: drawn.flatMap(ProjectSymbol.curated(systemName:))?.rawValue, symbolName: drawn)
    }

    /// The row's glyph: the Project's for a Project-backed Session, the
    /// Session's own otherwise, nil for the plain dot.
    static func drawnSymbolName(of session: SessionRuntime) -> String? {
        if session.projectID != nil {
            return ProjectAppearance.systemName(symbol: session.projectSymbol ?? .default, customName: session.projectSymbolName)
        }
        let name = SessionRowIcon.systemName(projectSymbol: nil, sessionSymbolName: session.sessionSymbolName)
        return name == SessionRowIcon.plainSystemName ? nil : name
    }

    func tabRenameForXPC(_ request: TabRenameRequest) -> CLIOutcome<TabRenameReply> {
        guard let id = request.tabID ?? focusedTabIDFallback() else {
            return .failure("no tab to target")
        }
        guard let tab = tabRuntime(id: id) else {
            return .failure("unknown tab id")
        }
        renameTab(tab, to: request.title)
        return .success(TabRenameReply(tabID: id, title: TabTitleFormatter.chipTitle(for: tab)))
    }

    /// The reply to a cleared title, sent once the folder has named the Tab.
    func settledTabRename(_ reply: TabRenameReply) async -> TabRenameReply {
        await settleFolderTitles()
        guard let tab = tabRuntime(id: reply.tabID) else { return reply }
        return TabRenameReply(tabID: reply.tabID, title: TabTitleFormatter.chipTitle(for: tab))
    }

    func closeTabForXPC(id: UUID, force: Bool = false) -> TabCloseOutcome {
        let totalTabs = windows.flatMap(\.sessions).flatMap { $0.tree.allPanes }.reduce(0) { $0 + $1.tabs.count }
        for window in windows {
            for session in window.sessions {
                for pane in session.tree.allPanes {
                    guard let tab = pane.tabs.first(where: { $0.id == id }) else { continue }
                    if !force, tab.needsConfirmClose { return .needsConfirmation }
                    if totalTabs == 1 { return .refusedLastTab }
                    let paneID = pane.id
                    window.closeTab(id: id, fromCli: true)
                    let sessionClosed = !window.sessions.contains { $0.id == session.id }
                    let paneClosed = sessionClosed || !session.tree.allPanes.contains { $0.id == paneID }
                    return .closed(paneClosed: paneClosed, sessionClosed: sessionClosed)
                }
            }
        }
        return .unknownTab
    }

    func reminderListForXPC(_ request: ReminderListRequest) -> CLIOutcome<ReminderListReply> {
        if let id = request.sessionID, session(id: id) == nil {
            return .failure("unknown session id")
        }
        let model = RemindersListModel.current(in: self)
        let calendar = reminderScheduler.calendar
        let format = Date.ISO8601FormatStyle()
        let due = model.due.map { row in
            ReminderListEntry(
                id: row.fired.id, sessionID: row.sessionID, sessionName: session(id: row.sessionID)?.title,
                state: .due, dueAt: row.fired.dueAt.formatted(format), note: row.fired.note, kind: nil, read: row.fired.seen)
        }
        let pending = model.upcoming.map { row in
            let payload = row.reminder.topologyPayload(calendar: calendar)
            return ReminderListEntry(
                id: row.reminder.id, sessionID: row.sessionID, sessionName: row.sessionTitle,
                state: .pending, dueAt: payload.dueAt, note: payload.note, kind: payload.kind, read: nil)
        }
        var entries = due + pending
        if let id = request.sessionID { entries = entries.filter { $0.sessionID == id } }
        return .success(ReminderListReply(reminders: entries, sessionID: request.sessionID))
    }

    func reminderCancelForXPC(_ request: ReminderCancelRequest) -> CLIOutcome<ReminderCancelReply> {
        if let session = windows.flatMap(\.sessions).first(where: { $0.reminder?.id == request.id }) {
            guard cancelReminder(id: request.id, forSessionID: session.id) else { return .failure("unknown reminder id") }
            return .success(ReminderCancelReply(id: request.id, sessionID: session.id, result: .cancelled))
        }
        if let fired = firedReminders.items.first(where: { $0.id == request.id }) {
            markFiredReminderDone(id: request.id)
            return .success(ReminderCancelReply(id: request.id, sessionID: fired.sessionID, result: .removed))
        }
        return .failure("unknown reminder id")
    }

    func backgroundApplyForXPC(_ request: BackgroundApplyRequest) async -> CLIOutcome<BackgroundApplyReply> {
        let holder: any BackgroundOverrideHolder
        let levelName: String
        let id: UUID
        switch request.level {
        case .session(let requested):
            guard let sessionID = requested ?? focusedSessionIDFallback(), let session = session(id: sessionID) else {
                return .failure("unknown session id")
            }
            (holder, levelName, id) = (session, "session", sessionID)
        case .pane(let paneID):
            guard let pane = windows.flatMap(\.sessions).flatMap({ $0.tree.allPanes }).first(where: { $0.id == paneID }) else {
                return .failure("unknown pane id")
            }
            guard pane.kind == .terminal else { return .failure("background apply needs a terminal Pane") }
            (holder, levelName, id) = (pane, "pane", paneID)
        case .tab(let tabID):
            guard let tab = tabRuntime(id: tabID) else { return .failure("unknown tab id") }
            (holder, levelName, id) = (tab, "tab", tabID)
        }

        let reference: ProjectBackgroundReference?? = switch request.source {
        case nil: nil
        case .none?: .some(nil)
        case .hosted(let set, let title)?: .hosted(set: set, title: title)
        case .hostedID(let hostedID)?: .hostedID(hostedID)
        case .myImage(let digest)?: .myImage(digest: digest)
        case .file(let path)?: .file(path)
        }
        let imagePath: String??
        switch reference {
        case nil:
            imagePath = nil
        case .some(nil):
            imagePath = .some(nil)
        case .some(.some(let reference)):
            switch await resolveBackgroundImages([reference], importer: backgroundImageImporter, destination: "the background folder") {
            case .success(let images):
                guard let path = images[reference]?.path else { return .failure("couldn't use the image; nothing was saved") }
                imagePath = .some(path)
            case .failure(let message):
                return .failure(message)
            }
        }
        let value: TerminalBackgroundSettings?
        do {
            value = try ProjectWriteBuilder.background(
                current: holder.backgroundOverride, imagePath: imagePath,
                imageOpacityPercent: request.imageOpacityPercent, terminalOpacityPercent: request.terminalOpacityPercent,
                noneFlag: "--none")
        } catch {
            return .failure(error.message)
        }
        // Without an image in the request, one that isn't on this Mac is still waited for.
        if request.source == nil, let value {
            if let pane = holder as? PaneRuntime {
                pane.adjustOwnBackgroundOverride(value)
            } else {
                holder.adjustBackgroundOverride(value, from: holder.backgroundOverride)
            }
        } else {
            holder.setBackgroundOverride(value)
        }
        let applied = holder.backgroundOverride
        return .success(BackgroundApplyReply(
            level: levelName, id: id, imagePath: applied?.imagePath,
            imageOpacityPercent: applied.flatMap { $0.imagePath == nil ? nil : TerminalBackgroundSettings.percent($0.imageOpacity) },
            terminalOpacityPercent: applied.map { TerminalBackgroundSettings.percent($0.terminalOpacity) },
            followsNextLevel: applied == nil))
    }
}
