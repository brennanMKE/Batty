// AppStateStore+ProgramChanges.swift

import BattyChannelCore
import BattyXPCCore
import Foundation

/// What programs in remote terminals may change in their own Session, without a question. Each
/// preparer works out one value, and `perform` applies that same value to the target it names by
/// id, never to the selection. Nothing is changed before `perform`, and nothing shows that a
/// program did it, as for a local `batty`.
///
/// Every mutator here is called with `remembering: false`: a program's choice is never kept for a
/// folder on this Mac, and a reset forgets nothing the user chose.
extension AppStateStore {
    func prepareProgramChange(_ action: ChannelAction, requestID: UUID, callerFolder: String? = nil, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        switch action {
        // `terminal.show`, `tab.new` and `session.new` change nothing here and have their own path, `showForProgram`.
        case .hello, .id, .list, .sessionInfo, .notify, .projectList, .backgroundList, .reminderList, .terminalShow, .tabNew, .sessionNew, .paneClose, .bellList:
            .unsupported
        case .paneSplit(let split):
            prepareProgramView(split, at: location)
        case .focus(let focus):
            prepareProgramFocus(focus, at: location)
        case .paneVisibility(let change):
            prepareProgramPaneVisibility(change, at: location)
        case .bellClear(let clear):
            prepareProgramBellClear(clear, at: location)
        case .bellJump:
            prepareProgramBellJump(at: location)
        case .tabClose(let close):
            prepareProgramTabClose(close, at: location)
        case .sessionClose(let close):
            prepareProgramSessionClose(close, at: location)
        case .projectCreate(let project):
            prepareProjectCreate(project, callerFolder: callerFolder, at: location)
        case .projectEdit(let edit):
            prepareProjectEdit(edit, callerFolder: callerFolder, at: location)
        case .projectOpen(let name):
            prepareProgramProjectOpen(name, requestID: requestID, at: location)
        case .sessionRename(let rename):
            prepare(SessionChange(name: rename.name.map { .set($0) } ?? .cleared), at: location)
        case .sessionSet(let set):
            switch Self.sessionChange(set, on: location.session) {
            case .success(let request): prepare(request.change, namedThemes: request.themes, at: location)
            case .failure(let refusal): .invalid(refusal.field)
            }
        case .tabRename(let rename):
            prepareTabRename(rename, at: location)
        case .backgroundApply(let apply):
            prepareBackground(apply, at: location)
        case .sessionRemind(let remind):
            prepareReminder(remind, at: location)
        case .reminderCancel(let id):
            prepareReminderCancel(id: id, at: location)
        case .sessionMute(let mute):
            prepareMute(mute.muted, at: location)
        }
    }

    /// `cleared` is the automatic name or color, the plain dot, or no Theme of its own.
    private enum Setting<Value: Equatable>: Equatable {
        case set(Value), cleared

        var value: Value? { if case .set(let value) = self { value } else { nil } }
    }

    /// Nil fields are left alone.
    private struct SessionChange: Equatable {
        var name: Setting<String>?
        var color: Setting<SessionColor>?
        /// An SF Symbol's name.
        var symbol: Setting<String>?
        var theme: Setting<ThemePair>?
    }

    private struct RefusedField: Error {
        let field: String
    }

    // MARK: - Session

    /// Checks what only the app knows: the Project, SF Symbols and Themes. `themes` holds only the
    /// slots the request named.
    private static func sessionChange(_ set: ChannelSessionSet, on session: SessionRuntime) -> Result<(change: SessionChange, themes: ThemePair?), RefusedField> {
        var change = SessionChange()
        var themes: ThemePair?
        switch set.color {
        case nil: break
        case .automatic?: change.color = .cleared
        case .named(let name)?:
            guard let color = SessionColor.allCases.first(where: { "\($0)" == name }) else { return .failure(RefusedField(field: "color")) }
            change.color = .set(color)
        }
        let symbolField: String?
        switch set.symbol {
        case nil:
            symbolField = nil
        case .dot?:
            symbolField = "reset-symbol"
            change.symbol = .cleared
        case .curated(let name)?:
            symbolField = "symbol"
            guard let symbol = ProjectSymbol(rawValue: name) else { return .failure(RefusedField(field: "symbol")) }
            change.symbol = .set(symbol.systemName)
        case .systemName(let name)?:
            symbolField = "symbol-name"
            guard ProjectSymbol.exists(name) else { return .failure(RefusedField(field: "symbol-name")) }
            change.symbol = .set(name)
        }
        // The Project owns its Sessions' symbol, as for the local verb.
        if let symbolField, session.projectID != nil { return .failure(RefusedField(field: symbolField)) }

        switch set.theme {
        case nil: break
        case .following?: change.theme = .cleared
        case .both(let name)?:
            guard let theme = catalogTheme(named: name) else { return .failure(RefusedField(field: "theme")) }
            change.theme = .set(.both(theme.name))
            themes = .both(theme.name)
        case .slots(let dark, let light)?:
            var named = ThemePair(dark: nil, light: nil)
            if let dark {
                guard let theme = catalogTheme(named: dark) else { return .failure(RefusedField(field: "dark-theme")) }
                named = named.with(theme.name, isDark: true)
            }
            if let light {
                guard let theme = catalogTheme(named: light) else { return .failure(RefusedField(field: "light-theme")) }
                named = named.with(theme.name, isDark: false)
            }
            let current = session.themeOverride
            change.theme = .set(ThemePair(dark: named.dark ?? current?.dark, light: named.light ?? current?.light))
            themes = named
        }
        return .success((change, themes))
    }

    private func prepare(_ requested: SessionChange, namedThemes: ThemePair? = nil, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        let session = location.session
        let sessionID = session.id
        let change = remaining(of: requested, on: session, pin: location.tab.remote?.server.pin ?? "")
        guard change != SessionChange() else {
            return .unchanged(Self.answer(for: requested, namedThemes: namedThemes, sessionID: sessionID, changed: false))
        }
        return .perform { [weak self] finish in
            guard let self, apply(change, toSessionID: sessionID) else { return finish(.failed(nil)) }
            finish(.ok(Self.answer(for: requested, namedThemes: namedThemes, sessionID: sessionID, changed: true), message: nil))
        }
    }

    /// What `session` doesn't have yet. A name, color or symbol that Batty chose itself doesn't
    /// count, even when it is equal, because the request would pin it. Neither does one that the
    /// server with `pin` may not learn: `changed` false would give it away.
    private func remaining(of requested: SessionChange, on session: SessionRuntime, pin: String) -> SessionChange {
        var change = requested
        let name: Setting<String> = session.titleOverride ? .set(session.title) : .cleared
        if change.name == name, lookIsGiven(.name, of: session, to: pin) { change.name = nil }
        let color: Setting<SessionColor> = session.colorOverride ? .set(session.sessionColor) : .cleared
        if change.color == color, lookIsGiven(.color, of: session, to: pin) { change.color = nil }
        let symbol: Setting<String>? = switch (session.sessionSymbolName, session.symbolOverride) {
        case (let name?, true): .set(name)
        case (nil, false): .cleared
        default: nil
        }
        if let symbol, change.symbol == symbol { change.symbol = nil }
        let theme: Setting<ThemePair> = session.themeOverride.map { .set($0) } ?? .cleared
        if change.theme == theme { change.theme = nil }
        return change
    }

    private func apply(_ change: SessionChange, toSessionID id: UUID) -> Bool {
        guard let session = session(id: id), let window = windowOwning(sessionID: id) else { return false }
        switch change.name {
        case nil: break
        case .set(let name)?: renameSession(id: id, to: name, remembering: false)
        case .cleared?: clearSessionName(id: id, remembering: false)
        }
        switch change.color {
        case nil: break
        case .set(let color)?: window.setSessionColor(id: id, to: color.rawValue, remembering: false)
        case .cleared?: window.resetSessionColor(id: id, remembering: false)
        }
        switch change.symbol {
        case nil: break
        case .set(let name)?: window.setSessionSymbol(id: id, to: name, remembering: false)
        case .cleared?: window.resetSessionSymbol(id: id, remembering: false)
        }
        switch change.theme {
        case nil: break
        case .set(let pair)?: setSessionThemePair(pair, for: session)
        case .cleared?: clearSessionTheme(session, in: window)
        }
        return true
    }

    /// Made from the request alone, so it can't tell anything the program didn't name.
    private static func answer(for requested: SessionChange, namedThemes: ThemePair?, sessionID: UUID, changed: Bool) -> ChannelJSON? {
        var edit = ChannelSessionEdit(sessionID: sessionID, changed: changed)
        edit.name = requested.name?.value
        edit.title = requested.name?.value
        edit.color = requested.color?.value.map { "\($0)" }
        edit.symbolName = requested.symbol?.value
        edit.symbol = requested.symbol?.value.flatMap(ProjectSymbol.curated(systemName:))?.rawValue
        edit.themeDark = namedThemes?.dark
        edit.themeLight = namedThemes?.light
        return try? ChannelJSON(encoding: edit)
    }

    // MARK: - Mute

    private func prepareMute(_ muted: Bool, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        let sessionID = location.session.id
        func answer(changed: Bool) -> ChannelJSON? {
            try? ChannelJSON(encoding: ChannelMuteEdit(sessionID: sessionID, muted: muted, changed: changed))
        }
        guard location.session.notificationsMuted != muted else { return .unchanged(answer(changed: false)) }
        return .perform { [weak self] finish in
            guard let self, case .success = setSessionMutedForXPC(sessionID: sessionID, muted: muted) else { return finish(.failed(nil)) }
            finish(.ok(answer(changed: true), message: nil))
        }
    }

    // MARK: - Tab

    private func prepareTabRename(_ rename: ChannelTabRename, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        guard let tab = rename.tab.map({ tabRuntime(id: $0) }) ?? location.tab else { return .invalid("tab") }
        let tabID = tab.id
        func answer(changed: Bool) -> ChannelJSON? {
            try? ChannelJSON(encoding: ChannelTabEdit(tabID: tabID, changed: changed, title: rename.title))
        }
        // A reset also clears the terminal's description on the server.
        let isSo = tab.titleOverride == rename.title && (rename.title != nil || tab.remote?.terminalDescription == nil)
        guard !isSo else { return .unchanged(answer(changed: false)) }

        return .perform { [weak self] finish in
            guard let self, let tab = tabRuntime(id: tabID) else { return finish(.failed(nil)) }
            renameTab(tab, to: rename.title)
            finish(.ok(answer(changed: true), message: nil))
        }
    }

    // MARK: - Background

    /// Batty's own pictures: no id, address, path or digest, not which ones are downloaded, and
    /// nothing of My Images or of catalogs the user added. Descriptions come only with a `set`. No
    /// network.
    func programBackgroundList(set: String?) -> ChannelBackgroundList {
        backgroundImages.hosted.loadBuiltInFromDisk()
        guard let pictures = backgroundImages.hosted.builtInPictures() else {
            return ChannelBackgroundList(images: [], note: ChannelBackgroundList.notLoadedNote)
        }
        let wanted = set.map { BackgroundCatalogParser.plainText($0).lowercased() }
        let images = pictures.filter { wanted == nil || $0.set.lowercased() == wanted }
        let hasDescriptions = images.contains { $0.image.description != nil }
        return ChannelBackgroundList(
            images: images.map { .init(set: $0.set, title: $0.image.title, description: wanted == nil ? nil : $0.image.description) },
            note: !hasDescriptions ? nil : wanted == nil ? ChannelBackgroundList.nameASetNote : BackgroundListReply.authorsNote
        ).fitted()
    }

    private static let backgroundChanged = "the background was changed meanwhile"
    private static let backgroundTargetGone = "that Pane or Tab isn't in this Session any more, so the background is unchanged"
    private static let controlLost = "Batty stopped controlling this terminal meanwhile, so the background is unchanged"
    static let pictureNotSet = "The image couldn't be downloaded or copied on the user's Mac, so the background is unchanged."

    /// The picture a program asked for. `digest` is nil when it has no copy on this Mac.
    private struct ProgramPicture {
        let set: String
        let image: HostedBackgroundImage
        let digest: String?
    }

    private enum PictureResult { case set, notLoaded, changedMeanwhile, gone, controlLost, turnedOff }

    private enum BackgroundLevel {
        case session(UUID), pane(UUID), tab(UUID)

        var id: UUID {
            switch self {
            case .session(let id), .pane(let id), .tab(let id): id
            }
        }

        var name: String {
            switch self {
            case .session: "session"
            case .pane: "pane"
            case .tab: "tab"
            }
        }
    }

    /// Nil when it isn't in `session`, or is a Pane without a Tab that the server with `pin` may know.
    private func backgroundHolder(_ level: BackgroundLevel, in session: SessionRuntime, pin: String) -> (any BackgroundOverrideHolder)? {
        switch level {
        case .session(let id): session.id == id ? session : nil
        case .pane(let id): session.tree.allPanes.first { $0.id == id && !Self.visibleTabs(in: $0, pin: pin).isEmpty }
        case .tab(let id): session.tree.allPanes.lazy.flatMap(\.tabs).first { $0.id == id }
        }
    }

    /// What a new background of `holder` takes away besides its own: that of the Tabs in a Pane that the
    /// server with `pin` may name. The others keep theirs, and the server isn't told that they have one.
    private static func tabsOwnBackgrounds(in holder: any BackgroundOverrideHolder, pin: String) -> [UUID: TerminalBackgroundSettings] {
        guard let pane = holder as? PaneRuntime else { return [:] }
        return visibleTabs(in: pane, pin: pin).reduce(into: [:]) { $0[$1.id] = $1.backgroundOverride }
    }

    private func prepareBackground(_ apply: ChannelBackgroundApply, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        let (askingTab, pin) = (location.tab.id, location.tab.remote?.server.pin ?? "")
        let level: BackgroundLevel
        if let given = apply.pane {
            guard let pane = programPane(given, at: location) else { return .invalid("pane") }
            level = .pane(pane.id)
        } else {
            level = apply.tab.map { .tab($0) } ?? .session(location.session.id)
        }
        guard let holder = backgroundHolder(level, in: location.session, pin: pin) else { return .invalid(level.name) }
        let current = holder.backgroundOverride
        let tabsOwn = Self.tabsOwnBackgrounds(in: holder, pin: pin)

        var found: ProgramPicture?
        if case .named(let name)? = apply.picture {
            let hosted = backgroundImages.hosted
            hosted.loadBuiltInFromDisk()
            switch hosted.lookUpBuiltIn(set: name.set, title: name.image) {
            case .notLoaded: return .failed(ChannelBackgroundList.notLoadedNote)
            case .unknownSet: return .invalid("background-set")
            case .unknownImage: return .invalid("background-image")
            case .found(let picture):
                let copy = hosted.builtInImagesOnThisMac().first { $0.image == picture.image }
                found = ProgramPicture(set: picture.set, image: picture.image, digest: copy?.digest)
            }
        }
        guard apply.opacity == nil || found != nil || current?.imagePath != nil else { return .invalid("opacity") }

        func answer(changed: Bool) -> ChannelJSON? {
            var edit = ChannelBackgroundEdit(level: level.name, id: level.id, changed: changed,
                                             followsNextLevel: apply.picture == .following)
            edit.set = found?.set
            edit.image = found?.image.title
            edit.imageOpacityPercent = apply.opacity
            edit.terminalOpacityPercent = apply.terminalOpacity
            return try? ChannelJSON(encoding: edit)
        }

        // The copy a level uses is in a folder named for the picture's digest, as the store's is.
        // Without a copy to compare, a picture is always new.
        let newPicture = found.flatMap { picture in
            picture.digest != nil && current?.imagePath.flatMap(TerminalBackgroundImageImporter.digest(ofPath:)) == picture.digest ? nil : picture
        }
        let imagePath: String?? = if apply.picture == .following {
            .some(nil)
        } else if let newPicture {
            // Stands in for the copy, which `perform` makes.
            .some(backgroundImages.hosted.imageDirectory.appendingPathComponent(newPicture.digest ?? "new").path)
        } else {
            nil
        }
        // Percents are compared, because that is what a request names.
        let opacity = newPicture == nil && current.map({ TerminalBackgroundSettings.percent($0.imageOpacity) }) == apply.opacity
            ? nil : apply.opacity
        let terminalOpacity = current.map { TerminalBackgroundSettings.percent($0.terminalOpacity) } == apply.terminalOpacity
            ? nil : apply.terminalOpacity
        let planned: TerminalBackgroundSettings?
        do {
            planned = try ProjectWriteBuilder.background(
                current: current, imagePath: imagePath, imageOpacityPercent: opacity, terminalOpacityPercent: terminalOpacity)
        } catch {
            return .invalid("opacity")
        }
        guard planned != current || !tabsOwn.isEmpty else { return .unchanged(answer(changed: false)) }

        return .perform { [weak self, weak session = location.session] finish in
            guard let self, let session, let holder = backgroundHolder(level, in: session, pin: pin) else { return finish(.failed(nil)) }
            guard let newPicture else {
                if let pane = holder as? PaneRuntime {
                    let replaced = Self.visibleTabs(in: pane, pin: pin)
                    if let planned {
                        // `adjustBackgroundOverride` starts from what the active Tab shows.
                        pane.adjustOwnBackgroundOverride(planned, replacingOwnOf: replaced)
                    } else {
                        pane.setBackgroundOverride(nil, replacingOwnOf: replaced)
                    }
                } else if let planned {
                    holder.adjustBackgroundOverride(planned, from: current)
                } else {
                    holder.setBackgroundOverride(nil)
                }
                return finish(.ok(answer(changed: true), message: nil))
            }
            Task {
                switch await self.setProgramPicture(newPicture, planned: planned, before: current, tabsOwn: tabsOwn, level: level, askingTab: askingTab, pin: pin) {
                case .set: finish(.ok(answer(changed: true), message: nil))
                case .notLoaded: finish(.failed(Self.pictureNotSet))
                case .changedMeanwhile: finish(.failed(Self.backgroundChanged))
                case .gone: finish(.failed(Self.backgroundTargetGone))
                case .controlLost: finish(.failed(Self.controlLost))
                case .turnedOff: finish(.declined)
                }
            }
        }
    }

    /// Downloads the picture if it isn't here, copies it as the picker does, then sets it if the
    /// level still has the background it had `before`, and none of the server's Tabs in a Pane got one of
    /// its own. What let the request through must still hold by then: the setting isn't Never, and the
    /// asking Tab controls its terminal, in the Session that is to change.
    private func setProgramPicture(
        _ picture: ProgramPicture, planned: TerminalBackgroundSettings?, before: TerminalBackgroundSettings?,
        tabsOwn: [UUID: TerminalBackgroundSettings], level: BackgroundLevel, askingTab: UUID, pin: String
    ) async -> PictureResult {
        let images = backgroundImages
        guard let path = await images.hosted.select(picture.image).value,
              let copy = await backgroundImageImporter.adoptImage(path: path, from: images.pickSources)
        else { return .notLoaded }
        guard RemoteHostRequestPolicyStore.programPolicy(pin: pin, defaults: preferences) != .never else { return .turnedOff }
        guard let own = controllingLocation(ofTab: askingTab)?.session else { return .controlLost }
        guard let holder = backgroundHolder(level, in: own, pin: pin) else {
            if case .session = level { return .controlLost }
            return .gone
        }
        guard holder.backgroundOverride == before, Self.tabsOwnBackgrounds(in: holder, pin: pin).allSatisfy({ tabsOwn[$0.key] == $0.value })
        else { return .changedMeanwhile }
        let value = planned?.withImagePath(copy)
        if let pane = holder as? PaneRuntime {
            pane.setBackgroundOverride(value, replacingOwnOf: Self.visibleTabs(in: pane, pin: pin))
        } else {
            holder.setBackgroundOverride(value)
        }
        return .set
    }
}
