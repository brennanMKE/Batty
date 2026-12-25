// AppStateStore+ProgramChanges.swift

import BattyChannelCore
import BattyXPCCore
import Foundation

/// What programs in remote terminals may ask to change. Each preparer works out one value, makes
/// the question's rows from it, and `perform` applies that same value to the target it names by
/// id, never to the selection. Nothing is changed before `perform`.
///
/// Every mutator here is called with `remembering: false`: a program's choice is never kept for a
/// folder on this Mac, and a reset forgets nothing the user chose.
extension AppStateStore {
    func prepareProgramChange(_ action: ChannelAction, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        switch action {
        // `terminal.show` changes nothing here and has its own path, `askToShow`.
        case .hello, .id, .list, .sessionInfo, .notify, .backgroundList, .reminderList, .terminalShow:
            .unsupported
        case .projectCreate(let project):
            prepareProjectCreate(project, at: location)
        case .projectEdit(let edit):
            prepareProjectEdit(edit, at: location)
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

    private static let automaticSuffix = String(localized: "(automatic)", comment: "After a name or color that Batty chose itself")

    private static func automatic(_ value: String) -> String { "\(value) \(automaticSuffix)" }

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
        let server = location.tab.remote?.server.name ?? ""
        return .change(PreparedProgramChange(
            question: RemoteRequestQuestion(
                sessionID: sessionID, title: String(localized: "A program on \(server) wants to change this Session"),
                rows: rows(for: change, on: session), action: .allow),
            perform: { [weak self] finish in
                guard let self, apply(change, toSessionID: sessionID) else { return finish(.failed(nil)) }
                finish(.ok(Self.answer(for: requested, namedThemes: namedThemes, sessionID: sessionID, changed: true), message: nil))
            }))
    }

    /// What `session` doesn't have yet. A name, color or symbol that Batty chose itself doesn't
    /// count, even when it is equal, because the request would pin it. Neither does one that the
    /// server with `pin` may not learn: an answer without a question would give it away.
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

    private func rows(for change: SessionChange, on session: SessionRuntime) -> [RemoteRequestQuestion.Row] {
        var rows: [RemoteRequestQuestion.Row] = []
        if let name = change.name {
            rows.append(.init(
                label: String(localized: "Name"),
                before: session.titleOverride ? session.title : Self.automatic(session.title),
                after: name.value ?? "", isAutomatic: name == .cleared))
        }
        if let color = change.color {
            let shown = session.sessionColor.displayName
            rows.append(.init(
                label: String(localized: "Color"), before: session.colorOverride ? shown : Self.automatic(shown),
                after: color.value?.displayName ?? "", isAutomatic: color == .cleared))
        }
        if let symbol = change.symbol {
            let shown = Self.drawnSymbolName(of: session).map(Self.symbolLabel) ?? ""
            rows.append(.init(
                label: String(localized: "Symbol"),
                before: shown.isEmpty || session.symbolOverride ? shown : Self.automatic(shown),
                after: symbol.value.map(Self.symbolLabel) ?? ""))
        }
        if let theme = change.theme {
            rows += themeRows(from: session.themeOverride, to: theme.value)
        }
        return rows
    }

    /// One row when both appearances change in the same way. An unset slot shows the Theme from
    /// Settings that it follows.
    func themeRows(from current: ThemePair?, to planned: ThemePair?) -> [RemoteRequestQuestion.Row] {
        func row(_ label: String, isDark: Bool) -> RemoteRequestQuestion.Row? {
            let own = current?.name(isDark: isDark)
            guard own != planned?.name(isDark: isDark) else { return nil }
            let (before, after) = (shownTheme(current, isDark: isDark), shownTheme(planned, isDark: isDark))
            // Clearing a Theme that this version doesn't have changes no color: name what goes away.
            return .init(label: label, before: before == after ? own ?? "" : before, after: after)
        }
        let dark = row(String(localized: "Dark Theme"), isDark: true)
        let light = row(String(localized: "Light Theme"), isDark: false)
        if let dark, let light, dark.before == light.before, dark.after == light.after {
            return [.init(label: String(localized: "Theme"), before: dark.before, after: dark.after)]
        }
        return [dark, light].compactMap(\.self)
    }

    private func shownTheme(_ pair: ThemePair?, isDark: Bool) -> String {
        if let own = ThemePreference.overrideTheme(pair, isDark: isDark) { return own.name }
        let followed = ThemePreference.storedTheme(isDark: isDark, defaults: preferences)?.name
        return Self.automatic(followed ?? String(localized: "Default", comment: "The Theme when none is chosen in Settings"))
    }

    private static func symbolLabel(_ systemName: String) -> String {
        ProjectSymbol.curated(systemName: systemName)?.displayName ?? systemName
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

    /// Nothing on screen shows that a Session is muted, so the question says how to undo it.
    private func prepareMute(_ muted: Bool, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        let sessionID = location.session.id
        func answer(changed: Bool) -> ChannelJSON? {
            try? ChannelJSON(encoding: ChannelMuteEdit(sessionID: sessionID, muted: muted, changed: changed))
        }
        guard location.session.notificationsMuted != muted else { return .unchanged(answer(changed: false)) }
        func shown(_ isMuted: Bool) -> String { isMuted ? String(localized: "Muted") : String(localized: "On") }
        let server = location.tab.remote?.server.name ?? ""
        return .change(PreparedProgramChange(
            question: RemoteRequestQuestion(
                sessionID: sessionID,
                title: muted
                    ? String(localized: "A program on \(server) wants to mute this Session")
                    : String(localized: "A program on \(server) wants to unmute this Session"),
                rows: [.init(label: String(localized: "Notifications"), before: shown(!muted), after: shown(muted))],
                note: muted
                    ? String(localized: "Bells and notifications from every Tab in this Session will stop, including agents that need you. Batty doesn't show that a Session is muted. To undo this, right-click the Session and choose Unmute Notifications.")
                    : nil,
                action: .allow),
            perform: { [weak self] finish in
                guard let self, case .success = setSessionMutedForXPC(sessionID: sessionID, muted: muted) else { return finish(.failed(nil)) }
                finish(.ok(answer(changed: true), message: nil))
            }))
    }

    // MARK: - Tab

    private func prepareTabRename(_ rename: ChannelTabRename, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        let requesting = location.tab
        guard let tab = rename.tab.map({ tabRuntime(id: $0) }) ?? requesting else { return .invalid("tab") }
        let tabID = tab.id
        func answer(changed: Bool) -> ChannelJSON? {
            try? ChannelJSON(encoding: ChannelTabEdit(tabID: tabID, changed: changed, title: rename.title))
        }
        let description = tab.remote?.terminalDescription
        // A reset also clears the terminal's description on the server.
        let isSo = tab.titleOverride == rename.title && (rename.title != nil || description == nil)
        guard !isSo else { return .unchanged(answer(changed: false)) }

        let shown = TabTitleFormatter.chipTitle(for: tab)
        let agentName = tab.remote?.agent?.name
        let isChosen = tab.titleOverride != nil || agentName != nil || description != nil
        var rows: [RemoteRequestQuestion.Row] = []
        // Without a title of its own the Tab already shows its agent's name, and still will after a reset.
        if tab.titleOverride != rename.title || agentName == nil {
            rows.append(.init(
                label: String(localized: "Name"),
                before: isChosen ? shown : Self.automatic(ChannelText.clip(shown, to: ChannelLimits.tabTitle)),
                after: rename.title ?? agentName ?? "", isAutomatic: rename.title == nil && agentName == nil, isLive: !isChosen))
        }
        // The terminal's description on the server follows. The Tab doesn't show it under an agent's name.
        if let description, description != shown || rows.isEmpty {
            rows.append(.init(label: String(localized: "Description"), before: description, after: rename.title ?? ""))
        }
        let server = requesting.remote?.server.name ?? ""
        return .change(PreparedProgramChange(
            question: RemoteRequestQuestion(
                sessionID: location.session.id, tabID: tabID,
                title: tabID == requesting.id
                    ? String(localized: "A program on \(server) wants to rename this Tab")
                    : String(localized: "A program on \(server) wants to rename another Tab in this Session"),
                rows: rows,
                action: .allow),
            perform: { [weak self] finish in
                guard let self, let tab = tabRuntime(id: tabID) else { return finish(.failed(nil)) }
                renameTab(tab, to: rename.title)
                finish(.ok(answer(changed: true), message: nil))
            }))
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

    private static var downloadsPictureNote: String {
        String(localized: "Batty doesn't have this background image on this Mac yet. If you click Allow, it downloads the image from batty.sstools.co and then sets it.")
    }

    static let pictureNotSet = "The image couldn't be downloaded or copied on the user's Mac, so the background is unchanged."

    /// The picture a program asked for. `digest` is nil when it has no copy on this Mac.
    private struct ProgramPicture {
        let set: String
        let image: HostedBackgroundImage
        let digest: String?
    }

    private enum PictureResult { case set, notLoaded, changedMeanwhile }

    private func backgroundHolder(session: UUID?, tab: UUID?) -> (any ProgramBackgroundTarget)? {
        if let tab { return tabRuntime(id: tab) }
        return session.flatMap { self.session(id: $0) }
    }

    private func prepareBackground(_ apply: ChannelBackgroundApply, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        let sessionID = apply.tab == nil ? location.session.id : nil
        guard let holder = backgroundHolder(session: sessionID, tab: apply.tab), let id = sessionID ?? apply.tab else { return .invalid("tab") }
        let current = holder.backgroundOverride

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
            var edit = ChannelBackgroundEdit(level: apply.tab == nil ? "session" : "tab", id: id, changed: changed,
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
            // Stands in for the copy, which is made on Allow.
            .some(backgroundImages.hosted.imageDirectory.appendingPathComponent(newPicture.digest ?? "new").path)
        } else {
            nil
        }
        // Percents are compared, because that is what is shown.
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
        guard planned != current else { return .unchanged(answer(changed: false)) }

        let server = location.tab.remote?.server.name ?? ""
        let isRequestingTab = apply.tab == location.tab.id
        let title = if apply.tab == nil {
            String(localized: "A program on \(server) wants to change this Session")
        } else if isRequestingTab {
            String(localized: "A program on \(server) wants to change this Tab's background")
        } else {
            String(localized: "A program on \(server) wants to change the background of another Tab in this Session")
        }
        var question = RemoteRequestQuestion(
            sessionID: location.session.id, tabID: apply.tab, title: title,
            rows: backgroundRows(from: current, to: planned, picture: newPicture,
                                 namesImageOpacity: opacity != nil, namesTerminalOpacity: terminalOpacity != nil, on: holder),
            note: newPicture.flatMap { $0.digest == nil ? Self.downloadsPictureNote : nil },
            action: .allow)
        if !isRequestingTab, let tab = apply.tab.flatMap({ tabRuntime(id: $0) }) {
            question.tabTitle = ChannelText.clip(TabTitleFormatter.chipTitle(for: tab), to: ChannelLimits.tabTitle)
        }

        return .change(PreparedProgramChange(question: question, perform: { [weak self] finish in
            guard let self, let holder = backgroundHolder(session: sessionID, tab: apply.tab) else { return finish(.failed(nil)) }
            guard let newPicture else {
                if let planned {
                    // The image may have arrived, or been changed, since the question was made.
                    let now = holder.backgroundOverride
                    holder.adjustBackgroundOverride(now.map { planned.withImagePath($0.imagePath) } ?? planned, from: now)
                } else {
                    holder.setBackgroundOverride(nil)
                }
                return finish(.ok(answer(changed: true), message: nil))
            }
            Task {
                switch await self.setProgramPicture(newPicture, planned: planned, shown: current, session: sessionID, tab: apply.tab) {
                case .set: finish(.ok(answer(changed: true), message: nil))
                case .notLoaded: finish(.failed(Self.pictureNotSet))
                case .changedMeanwhile: finish(.failed(nil))
                }
            }
        }))
    }

    /// After the user's Allow. Downloads the picture if it isn't here, copies it as the picker does,
    /// then sets it if the level still has the background that the question showed.
    private func setProgramPicture(
        _ picture: ProgramPicture, planned: TerminalBackgroundSettings?, shown: TerminalBackgroundSettings?,
        session: UUID?, tab: UUID?
    ) async -> PictureResult {
        let images = backgroundImages
        guard let path = await images.hosted.select(picture.image).value,
              let copy = await backgroundImageImporter.adoptImage(path: path, from: images.pickSources)
        else { return .notLoaded }
        guard let holder = backgroundHolder(session: session, tab: tab), holder.backgroundOverride == shown else { return .changedMeanwhile }
        holder.setBackgroundOverride(planned?.withImagePath(copy))
        return .set
    }

    /// What the target shows now against what it will show, whichever level that comes from. A
    /// background of its own is complete, so setting one field can take an inherited picture away,
    /// and clearing it can bring one back. A field the program named has a row even when only its
    /// source changes.
    private func backgroundRows(
        from current: TerminalBackgroundSettings?, to planned: TerminalBackgroundSettings?, picture: ProgramPicture?,
        namesImageOpacity: Bool, namesTerminalOpacity: Bool, on target: any ProgramBackgroundTarget
    ) -> [RemoteRequestQuestion.Row] {
        let appWide = backgroundGate.settings()
        let before = target.effectiveBackground(own: current, appWide: appWide).value
        let after = target.effectiveBackground(own: planned, appWide: appWide).value
        let clears = planned == nil
        var rows: [RemoteRequestQuestion.Row] = []
        func add(_ label: String, _ old: String, _ new: String, isDifferent: Bool, isNamed: Bool = false) {
            let old = current == nil && !old.isEmpty ? Self.automatic(old) : old
            let new = clears && !new.isEmpty ? Self.automatic(new) : new
            guard isDifferent || (isNamed && old != new) else { return }
            rows.append(.init(label: label, before: old, after: new))
        }
        func percent(_ value: Double) -> String { "\(TerminalBackgroundSettings.percent(value))%" }
        func imageOpacity(_ value: TerminalBackgroundSettings) -> String { value.imagePath == nil ? "" : percent(value.imageOpacity) }
        // Two levels can each have their own copy of one picture.
        func identity(_ value: TerminalBackgroundSettings) -> String? {
            value.imagePath.map { TerminalBackgroundImageImporter.digest(ofPath: $0) ?? $0 }
        }
        let isOtherPicture = if let picture { picture.digest == nil || identity(before) != picture.digest } else { identity(before) != identity(after) }
        if isOtherPicture || picture != nil || clears {
            add(String(localized: "Background"), before.imagePath.map(pictureName(path:)) ?? "",
                picture.map { "\($0.image.title) (\($0.set))" } ?? after.imagePath.map(pictureName(path:)) ?? "",
                isDifferent: isOtherPicture, isNamed: true)
        }
        add(String(localized: "Image Opacity"), imageOpacity(before), imageOpacity(after),
            isDifferent: imageOpacity(before) != imageOpacity(after), isNamed: namesImageOpacity || clears)
        // How a picture is laid out is part of its coming or going.
        if before.imagePath != nil, after.imagePath != nil {
            add(String(localized: "Image Size"), before.fit.displayName, after.fit.displayName, isDifferent: before.fit != after.fit)
            add(String(localized: "Image Position"), before.position.displayName, after.position.displayName,
                isDifferent: before.position != after.position)
        }
        add(String(localized: "Terminal Opacity"), percent(before.terminalOpacity), percent(after.terminalOpacity),
            isDifferent: percent(before.terminalOpacity) != percent(after.terminalOpacity), isNamed: namesTerminalOpacity || clears)
        func fadesPrograms(_ value: TerminalBackgroundSettings) -> Bool { value.opacityAffectsCells && value.terminalOpacity < 1 }
        func onOff(_ value: Bool) -> String { value ? String(localized: "On") : String(localized: "Off") }
        // At 100% nothing fades, which the row above says.
        if after.terminalOpacity < 1 {
            add(String(localized: "Fade Programs\u{2019} Backgrounds"), onOff(fadesPrograms(before)), onOff(fadesPrograms(after)),
                isDifferent: fadesPrograms(before) != fadesPrograms(after))
        }
        return rows
    }
}

/// A level whose background a program can ask to change.
private protocol ProgramBackgroundTarget: BackgroundOverrideHolder {
    func effectiveBackground(own: TerminalBackgroundSettings?, appWide: TerminalBackgroundSettings) -> EffectiveBackground
}

extension SessionRuntime: ProgramBackgroundTarget {}
extension TabRuntime: ProgramBackgroundTarget {}
