// AppStateStore+ProgramProjects.swift

import BattyChannelCore
import BattyXPCCore
import Foundation

/// `project.create` and `project.edit` from a program in a remote terminal. Both only fill in a
/// draft: **Review…** hands it to the Project Editor, and nothing is stored until the user clicks
/// Save there. The draft is built after that click, because building one copies pictures, and only
/// then is a picture downloaded.
extension AppStateStore {
    private typealias Row = RemoteRequestQuestion.Row

    /// One of Batty's own pictures, by its names in the catalog, or as asked while it isn't known
    /// whether there is one.
    private struct Picture {
        let set: String
        let title: String
        /// Nil until its full copy is on this Mac.
        var digest: String?

        var shownName: String { "\(title) (\(set))" }
    }

    private enum LoadedPicture {
        case notNeeded, copied(Picture, path: String), unknown, failed
    }

    /// A request with its names looked up on this Mac.
    private struct Wanted {
        let fields: ChannelProjectFields
        /// What the local verb would be asked for, without the picture. `ProjectWriteBuilder` applies it.
        var request: ProjectWriteRequest
        /// Nil also for one that Batty can't have.
        var picture: Picture?
        /// About what was left out.
        var warnings: [String] = []
        let server: RemoteServerRef

        var removesPicture: Bool { fields.picture == .removed }
        /// A picture was asked for, and Batty can't have it.
        var leavesOutPicture: Bool {
            if case .named? = fields.picture { picture == nil } else { false }
        }
    }

    static let unknownPictureWarning = "background-image: Batty has no picture of its own with that set and title, so it wasn't used; its Background Sets load when the user opens them there for the first time"
    static let unloadedPictureWarning = "background-image: it couldn't be downloaded or copied on this Mac, so it wasn't used"

    static func unknownThemeWarning(_ field: String) -> String { "\(field): not a Theme on this Mac, so it wasn't used" }

    static func unknownSymbolWarning(_ name: String) -> String {
        "symbol-name: \"\(name)\" is not an SF Symbol on this Mac, so the Project shows a folder; use the exact name from Apple's SF Symbols app"
    }

    // MARK: - Create

    func prepareProjectCreate(_ fields: ChannelProjectFields, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        guard let server = location.tab.remote?.server else { return .unsupported }
        guard isNamed(server, by: fields.server) else { return .invalid("remote") }
        let sessionID = location.session.id
        var wanted = wanted(fields, server: server)
        if wanted.picture != nil, wanted.request.imageOpacityPercent == nil {
            wanted.request.imageOpacityPercent = TerminalBackgroundSettings.percent(TerminalBackgroundSettings.cliFirstImageOpacity)
        }
        let isInProject = location.session.projectID.flatMap { projectStore.project(id: $0) } != nil
        let question = RemoteRequestQuestion(
            sessionID: sessionID,
            title: isInProject
                ? String(localized: "A program on \(server.name) wants to save this Session as a new Project")
                : String(localized: "A program on \(server.name) wants to save this Session as a Project"),
            rows: createRows(wanted), note: Self.downloadNote(wanted.picture), action: .review)

        return .change(PreparedProgramChange(question: question, perform: { [weak self] finish in
            guard let self else { return finish(.failed(nil)) }
            load(wanted.picture) { [weak self] loaded in
                guard let self else { return finish(.failed(nil)) }
                withFolderLinks { [weak self] links in
                    guard let self, let session = session(id: sessionID) else { return FolderQuestions() }
                    return SaveSessionAsProject.questions(for: session, destination: .newProject, place: place(for: session, wanted), store: self, links: links)
                } then: { [weak self] links in
                    guard let self, let session = session(id: sessionID) else { return finish(.failed(nil)) }
                    let draft = projectDraft(of: session, wanted, picture: loaded, links: links)
                    review(draft, finish: finish) { saved in
                        Self.answer(wanted, loaded, saved: saved, created: true, changed: true,
                                    tellsName: fields.name != nil || saved.name != draft.name)
                    }
                }
            }
        }))
    }

    /// Only what the request names: a new Project has no old values.
    private func createRows(_ wanted: Wanted) -> [Row] {
        let (fields, request) = (wanted.fields, wanted.request)
        var rows = [Row(label: Self.nameLabel, before: nil, after: fields.name ?? "", isAutomatic: fields.name == nil)]
        func add(_ label: String, _ value: String) { rows.append(Row(label: label, before: nil, after: value)) }
        if let planned = try? ProjectWriteBuilder.apply(Self.lookOnly(request), to: Project(name: "", rootPath: ""), imagePath: nil) {
            if fields.color != nil { add(Self.colorLabel, Self.shownColor(planned)) }
            if fields.symbol != nil { add(Self.symbolLabel, Self.shownSymbol(planned)) }
        }
        if request.clearTheme {
            rows.append(Row(label: Self.themeLabel, before: nil, after: "", isAutomatic: true))
        } else if let theme = request.themeDark, theme == request.themeLight {
            add(Self.themeLabel, theme)
        } else {
            if let dark = request.themeDark { add(String(localized: "Dark Theme"), dark) }
            if let light = request.themeLight { add(String(localized: "Light Theme"), light) }
        }
        if fields.shared == true { add(Self.sharingLabel, Self.sharingText(true)) }
        if wanted.removesPicture { add(Self.backgroundLabel, "") }
        if let picture = wanted.picture { add(Self.backgroundLabel, picture.shownName) }
        if let percent = request.imageOpacityPercent { add(Self.opacityLabel, "\(percent)%") }
        if let percent = request.terminalOpacityPercent { add(Self.terminalOpacityLabel, "\(percent)%") }
        if fields.server != nil { add(Self.serverLabel, wanted.server.name) }
        if let folder = fields.serverFolder { add(Self.serverFolderLabel, folder) }
        if fields.opensOnServer { add(Self.opensOnLabel, wanted.server.name) }
        return rows
    }

    private func place(for session: SessionRuntime, _ wanted: Wanted) -> SaveSessionAsProject.NewProjectPlace {
        Self.newProjectPlace(for: session, request: wanted.request, server: wanted.server)
    }

    private func projectDraft(of session: SessionRuntime, _ wanted: Wanted, picture: LoadedPicture, links: FolderLinks) -> ProjectDraft {
        // No name is looked up in a folder on this Mac: the server can choose the folder.
        var draft = SaveSessionAsProject.draft(
            for: session, destination: .newProject,
            place: place(for: session, wanted), store: self, links: links, nameForRoot: { _ in nil })
        if let name = wanted.fields.name {
            // Also when it is taken: the editor says so to the user, and nothing says so to the program.
            draft.name = name
        } else if !session.titleOverride,
                  !SessionTerminalHome.terminalTabs(of: session.tree).allSatisfy({ $0.remote?.server.pin == wanted.server.pin }) {
            // An automatic name may come from a local Tab's files.
            draft.name = SessionProjectCapture.uniqueName(ProjectEditorViewModel.untitledName, among: projectStore.projects.map(\.name))
        }
        apply(wanted, picture: picture, to: &draft)
        return draft
    }

    // MARK: - Edit

    func prepareProjectEdit(_ edit: ChannelProjectEdit, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        guard let server = location.tab.remote?.server else { return .unsupported }
        // One answer for another Project, a missing one and none, so that names can't be tried out.
        guard let stored = location.session.projectID.flatMap({ projectStore.project(id: $0) }), Self.isNamed(stored, by: edit.target) else {
            return .invalid("target")
        }
        let fields = edit.project
        guard isNamed(server, by: fields.server) else { return .invalid("remote") }
        guard fields.opacity == nil || fields.picture != nil || stored.background?.imagePath != nil else { return .invalid("opacity") }
        let (sessionID, projectID) = (location.session.id, stored.id)
        let wanted = wanted(fields, server: server)

        // The copy a Project uses is in a folder named for the picture's digest.
        let newPicture = wanted.picture.flatMap { $0.digest != nil && $0.digest == Self.digest(of: stored) ? nil : $0 }
        // Stands in for the copy, which is made after Review….
        let standIn = newPicture.map { backgroundImages.hosted.imageDirectory.appendingPathComponent($0.digest ?? "new").path }
        guard var planned = try? ProjectWriteBuilder.apply(
            wanted.request, to: stored, imagePath: wanted.removesPicture ? .some(nil) : standIn.map { .some($0) }) else { return .invalid("opacity") }
        if wanted.request.hasRemoteFields {
            guard let placed = try? ProjectWriteBuilder.applyRemote(wanted.request, server: server, to: planned, home: NSHomeDirectory()),
                  // A program names folders on its own server only.
                  placed.remote?.serverKeyHash == server.pin
            else { return .invalid(fields.serverFolder != nil ? "remote-root" : "opens-on") }
            planned = placed
        }
        // An answer without a question would tell a server what `session.info` withholds from it.
        let tellsLook = lookIsGiven([.name, .color, .symbol], of: location.session, to: server.pin)
        var rows = editRows(from: stored, to: planned, wanted, newPicture: newPicture, tellsLook: tellsLook)
        if edit.fromSession {
            rows.append(Row(label: String(localized: "Layout"), before: nil, after: String(localized: "This Session's Panes and Tabs")))
        }
        guard !rows.isEmpty else {
            return .unchanged(Self.answer(wanted, .notNeeded, saved: stored, created: false, changed: false, tellsName: fields.name != nil))
        }

        let question = RemoteRequestQuestion(
            sessionID: sessionID, title: String(localized: "A program on \(server.name) wants to change this Session's Project"),
            rows: rows, note: Self.downloadNote(newPicture), action: .review)
        return .change(PreparedProgramChange(question: question, perform: { [weak self] finish in
            guard let self else { return finish(.failed(nil)) }
            load(newPicture) { [weak self] loaded in
                guard let self else { return finish(.failed(nil)) }
                withFolderLinks { [weak self] links in
                    guard edit.fromSession, let self, let session = session(id: sessionID), let stored = projectStore.project(id: projectID) else { return FolderQuestions() }
                    let (placed, sessionRemote) = placed(stored, for: session, wanted)
                    return SaveSessionAsProject.questions(for: session, onto: placed, sessionRemote: sessionRemote, store: self, links: links)
                } then: { [weak self] links in
                    guard let self, let session = session(id: sessionID), session.projectID == projectID,
                          let stored = projectStore.project(id: projectID) else { return finish(.failed(nil)) }
                    var draft = ProjectDraft(stored: stored)
                    if edit.fromSession { takeLayout(of: session, for: stored, wanted, links: links, into: &draft) }
                    apply(wanted, picture: loaded, to: &draft)
                    review(draft, finish: finish) { saved in
                        var before = stored
                        before.modifiedAt = saved.modifiedAt
                        return Self.answer(wanted, loaded, saved: saved, created: false, changed: before != saved, tellsName: fields.name != nil)
                    }
                }
            }
        }))
    }

    /// Only what will differ. Without `tellsLook`, also a requested name, color or symbol that is
    /// already so.
    private func editRows(from stored: Project, to planned: Project, _ wanted: Wanted, newPicture: Picture?, tellsLook: Bool) -> [Row] {
        var rows: [Row] = []
        func add(_ label: String, _ before: String, _ after: String, if isDifferent: Bool) {
            if isDifferent { rows.append(Row(label: label, before: before, after: after)) }
        }
        add(Self.nameLabel, stored.name, planned.name, if: stored.name != planned.name || (!tellsLook && wanted.fields.name != nil))
        add(Self.colorLabel, Self.shownColor(stored), Self.shownColor(planned),
            if: stored.color != planned.color || stored.customColorHex != planned.customColorHex || (!tellsLook && wanted.fields.color != nil))
        add(Self.symbolLabel, Self.shownSymbol(stored), Self.shownSymbol(planned),
            if: stored.symbol != planned.symbol || stored.customSymbolName != planned.customSymbolName || (!tellsLook && wanted.fields.symbol != nil))
        rows += themeRows(from: stored.theme, to: planned.theme)
        add(Self.sharingLabel, Self.sharingText(stored.isShared), Self.sharingText(planned.isShared), if: stored.isShared != planned.isShared)
        let oldPicture = stored.background?.imagePath.map(pictureName(path:)) ?? ""
        add(Self.backgroundLabel, oldPicture, newPicture?.shownName ?? "", if: newPicture != nil || (wanted.removesPicture && !oldPicture.isEmpty))
        let (oldOpacity, newOpacity) = (Self.shownOpacity(stored.background), Self.shownOpacity(planned.background))
        add(Self.opacityLabel, oldOpacity, newOpacity, if: oldOpacity != newOpacity)
        let (oldTerminal, newTerminal) = (Self.shownTerminalOpacity(stored.background), Self.shownTerminalOpacity(planned.background))
        // A first picture brings the default with it, which changes nothing.
        add(Self.terminalOpacityLabel, oldTerminal, newTerminal,
            if: oldTerminal != newTerminal && (wanted.removesPicture || wanted.fields.terminalOpacity != nil))
        add(Self.serverLabel, stored.remote?.serverName ?? "", planned.remote?.serverName ?? "",
            if: stored.remote?.serverKeyHash != planned.remote?.serverKeyHash)
        add(Self.serverFolderLabel, stored.remote?.rootPath ?? "", planned.remote?.rootPath ?? "", if: stored.remote?.rootPath != planned.remote?.rootPath)
        add(Self.opensOnLabel, Self.shownPlace(stored), Self.shownPlace(planned), if: stored.opensOn != planned.opensOn)
        return rows
    }

    /// Only the layout: the Project's name, look and mute stay, as for the local verb.
    private func takeLayout(of session: SessionRuntime, for project: Project, _ wanted: Wanted, links: FolderLinks, into draft: inout ProjectDraft) {
        let (placed, sessionRemote) = placed(project, for: session, wanted)
        let captured = SaveSessionAsProject.draft(for: session, onto: placed, sessionRemote: sessionRemote, store: self, links: links)
        draft.takeLayout(ofCaptured: captured, older: session.projectBase(for: project.id) ?? project)
    }

    private func placed(_ project: Project, for session: SessionRuntime, _ wanted: Wanted) -> (project: Project, sessionRemote: ProjectRemote?) {
        let placed = Self.placed(project, by: wanted.request, server: wanted.server)
        return (placed, Self.sessionRemote(of: session, stored: project, placed: placed, request: wanted.request))
    }

    /// By name, ignoring case, or id. `session.info` gives the name cleaned and cut, so that form counts.
    private static func isNamed(_ project: Project, by target: String) -> Bool {
        UUID(uuidString: target) == project.id
            || ChannelText.clip(ChannelText.clean(project.name), to: ChannelLimits.projectName).lowercased() == target.lowercased()
    }

    // MARK: - Both

    /// Whether `name`, if there is one, is the asking server, by the names that `batty` takes for it.
    /// Every other name gets one answer, so that it can't find out which servers this Mac is paired with.
    private func isNamed(_ server: RemoteServerRef, by name: String?) -> Bool {
        guard let name else { return true }
        return (try? RemoteViewServerMatch.resolve(name, servers: [server], hostnames: remoteServerDirectory.hostnames).get()) != nil
    }

    /// Looks up what only this Mac knows. Changes nothing, and reads no folder but Batty's own.
    private func wanted(_ fields: ChannelProjectFields, server: RemoteServerRef) -> Wanted {
        var wanted = Wanted(
            fields: fields,
            request: ProjectWriteRequest(
                name: fields.name, imageOpacityPercent: fields.opacity, terminalOpacityPercent: fields.terminalOpacity,
                remoteServer: fields.server, remoteRoot: fields.serverFolder,
                opensOn: fields.opensOnServer ? ProjectOpensOnOption.remote.rawValue : nil, shared: fields.shared),
            server: server)
        switch fields.color {
        case nil: break
        case .named(let name)?: wanted.request.color = name
        case .custom(let hex)?: wanted.request.colorHex = hex
        }
        switch fields.symbol {
        case nil: break
        case .curated(let name)?: wanted.request.symbol = name
        case .systemName(let name)?: wanted.request.symbolName = name
        }
        func theme(_ name: String, _ field: String) -> String? {
            if let theme = Self.catalogTheme(named: name) { return theme.name }
            wanted.warnings.append(Self.unknownThemeWarning(field))
            return nil
        }
        switch fields.theme {
        case nil: break
        case .following?:
            wanted.request.clearTheme = true
        case .both(let name)?:
            let name = theme(name, "theme")
            (wanted.request.themeDark, wanted.request.themeLight) = (name, name)
        case .slots(let dark, let light)?:
            wanted.request.themeDark = dark.flatMap { theme($0, "theme-dark") }
            wanted.request.themeLight = light.flatMap { theme($0, "theme-light") }
        }
        if case .named(let name)? = fields.picture {
            let hosted = backgroundImages.hosted
            if let found = hosted.builtInImage(set: name.set, title: name.image) {
                let copy = hosted.builtInImagesOnThisMac().first { $0.image == found.image }
                wanted.picture = Picture(set: found.set, title: found.image.title, digest: copy?.digest)
            } else if hosted.hasBrowsed {
                // The catalog may not be loaded yet, or may have it by now. Review… finds out.
                wanted.picture = Picture(set: name.set, title: name.image)
            } else {
                wanted.request.imageOpacityPercent = nil
                wanted.warnings.append(Self.unknownPictureWarning)
            }
        }
        return wanted
    }

    private static func downloadNote(_ picture: Picture?) -> String? {
        guard let picture, picture.digest == nil else { return nil }
        return String(localized: "If Batty doesn't have that background image yet, it downloads it when you click Review\u{2026}, and then opens the Project Editor.")
    }

    /// Shows `draft` and answers when the user has ended it.
    private func review(
        _ draft: ProjectDraft, finish: @escaping @MainActor (RemoteRequestOutcome) -> Void, answer: @escaping @MainActor (Project) -> ChannelJSON?
    ) {
        showProgramDraft(self, draft, ProjectReview { end in
            switch end {
            case .saved(let project): finish(.ok(answer(project), message: nil))
            case .closed: finish(.declined)
            }
        })
    }

    /// After the user's click. Downloads a picture that isn't here yet, as `project create` does,
    /// and copies it into the Projects folder.
    private func load(_ picture: Picture?, then: @escaping @MainActor (LoadedPicture) -> Void) {
        guard let picture else { return then(.notNeeded) }
        let (images, importer) = (backgroundImages, projectBackgrounds.importer)
        Task {
            guard let fetched = await images.hosted.fetchBuiltInImage(set: picture.set, title: picture.title) else { return then(.unknown) }
            guard let path = fetched.path, let copy = await importer.adoptImage(path: path, from: images.pickSources) else { return then(.failed) }
            then(.copied(Picture(set: fetched.found.set, title: fetched.found.image.title,
                                 digest: TerminalBackgroundImageImporter.digest(ofPath: copy)), path: copy))
        }
    }

    /// As the local verb changes a Project, but on the draft.
    private func apply(_ wanted: Wanted, picture: LoadedPicture, to draft: inout ProjectDraft) {
        var request = wanted.request
        var imagePath: String?? = wanted.removesPicture ? .some(nil) : nil
        switch picture {
        case .notNeeded where !wanted.leavesOutPicture:
            break
        case .copied(_, let path):
            imagePath = .some(path)
            draft.captureNotes[.background] = nil
        case .notNeeded, .unknown, .failed:
            // The opacity was for that picture.
            request.imageOpacityPercent = nil
            draft.captureNotes[.background] = draft.background?.imagePath == nil
                ? String(localized: "The image that was asked for could not be loaded, so this Project has no image.", comment: "Project Editor: a program asked for a background image that Batty doesn't have or could not download")
                : String(localized: "The image that was asked for could not be loaded, so the image is unchanged.", comment: "Project Editor: a program asked for a background image that Batty doesn't have or could not download")
        }
        // The stored picture can have gone since the question was made, and then its opacity means nothing.
        if draft.background?.imagePath == nil, imagePath == nil { request.imageOpacityPercent = nil }
        guard let project = try? ProjectWriteBuilder.apply(request, to: draft.makeProject(), imagePath: imagePath) else { return }
        draft.name = project.name
        (draft.color, draft.customColorHex) = (project.color, project.customColorHex)
        (draft.symbol, draft.customSymbolName) = (project.symbol, project.customSymbolName)
        draft.theme = project.theme
        draft.isShared = project.isShared
        (draft.background, draft.sharedImage) = (project.background, project.sharedImage)
        guard request.hasRemoteFields,
              let placed = try? ProjectWriteBuilder.applyRemote(request, server: wanted.server, to: project, home: NSHomeDirectory()),
              // The stored Project can have moved to another server during the download.
              placed.remote?.serverKeyHash == wanted.server.pin else { return }
        draft.dropPlaceholderRoot()
        (draft.remote, draft.opensOn) = (placed.remote, placed.opensOn)
        draft.captureNotes[.remoteServer] = nil
    }

    /// `saved` is what the user made of the draft. A color, symbol, Theme or picture that the
    /// request didn't name and couldn't have guessed stays between the user and Batty.
    private static func answer(
        _ wanted: Wanted, _ loaded: LoadedPicture, saved: Project, created: Bool, changed: Bool, tellsName: Bool
    ) -> ChannelJSON? {
        let (fields, request) = (wanted.fields, wanted.request)
        var answer = ChannelProject(created: created, changed: changed)
        if tellsName { answer.name = ChannelText.clip(saved.name, to: ChannelLimits.projectName) }
        if fields.color != nil {
            if saved.customColorHex == nil {
                answer.color = "\(saved.color)"
            } else if saved.customColorHex == ProjectAppearance.normalizedHex(request.colorHex) {
                answer.colorHex = saved.customColorHex
            }
        }
        var warnings = wanted.warnings
        if fields.symbol != nil {
            if let custom = saved.customSymbolName {
                if custom == request.symbolName {
                    answer.symbolName = custom
                    if !ProjectSymbol.exists(custom) { warnings.append(unknownSymbolWarning(custom)) }
                }
            } else {
                answer.symbol = saved.symbol.rawValue
            }
        }
        if let dark = request.themeDark, saved.theme?.dark == dark { answer.themeDark = dark }
        if let light = request.themeLight, saved.theme?.light == light { answer.themeLight = light }
        if fields.shared != nil { answer.shared = saved.isShared }
        var picture = wanted.picture
        switch loaded {
        case .notNeeded: break
        case .copied(let copied, _): picture = copied
        case .unknown: warnings.append(unknownPictureWarning)
        case .failed: warnings.append(unloadedPictureWarning)
        }
        if let picture, let digest = picture.digest, let background = saved.background, self.digest(of: saved) == digest {
            answer.background = .init(set: picture.set, image: picture.title, opacity: TerminalBackgroundSettings.percent(background.imageOpacity))
        }
        if fields.terminalOpacity != nil { answer.terminalOpacity = saved.background.map { TerminalBackgroundSettings.percent($0.terminalOpacity) } }
        if request.hasRemoteFields, let remote = saved.remote, remote.serverKeyHash == wanted.server.pin {
            if fields.server != nil { answer.remote = wanted.server.name }
            if fields.serverFolder != nil { answer.remoteRoot = ChannelText.clip(remote.rootPath, to: ChannelLimits.serverFolder) }
            if fields.opensOnServer { answer.opensOn = (saved.opensOn == .remote ? ProjectOpensOnOption.remote : .thisMac).rawValue }
        }
        if !warnings.isEmpty { answer.warnings = warnings }
        return try? ChannelJSON(encoding: answer)
    }

    /// `request` without what needs a picture.
    private static func lookOnly(_ request: ProjectWriteRequest) -> ProjectWriteRequest {
        var look = request
        look.imageOpacityPercent = nil
        return look
    }

    private static func digest(of project: Project) -> String? {
        project.background?.imagePath.flatMap(TerminalBackgroundImageImporter.digest(ofPath:))
    }

    private static func shownColor(_ project: Project) -> String { project.customColorHex ?? project.color.displayName }

    private static func shownSymbol(_ project: Project) -> String {
        ProjectAppearance.displayName(symbol: project.symbol, customName: project.customSymbolName)
    }

    private static func shownOpacity(_ background: TerminalBackgroundSettings?) -> String {
        guard let background, background.imagePath != nil else { return "" }
        return "\(TerminalBackgroundSettings.percent(background.imageOpacity))%"
    }

    private static func shownTerminalOpacity(_ background: TerminalBackgroundSettings?) -> String {
        background.map { "\(TerminalBackgroundSettings.percent($0.terminalOpacity))%" } ?? ""
    }

    private static func shownPlace(_ project: Project) -> String {
        project.opensOn == .remote ? project.remote?.serverName ?? "" : String(localized: "This Mac")
    }

    private static func sharingText(_ isShared: Bool) -> String {
        isShared ? String(localized: "Shared") : String(localized: "Not shared")
    }

    private static var nameLabel: String { String(localized: "Name") }
    private static var colorLabel: String { String(localized: "Color") }
    private static var symbolLabel: String { String(localized: "Symbol") }
    private static var themeLabel: String { String(localized: "Theme") }
    private static var sharingLabel: String { String(localized: "Sharing") }
    private static var backgroundLabel: String { String(localized: "Background") }
    private static var opacityLabel: String { String(localized: "Image Opacity") }
    private static var terminalOpacityLabel: String { String(localized: "Terminal Opacity") }
    private static var serverLabel: String { String(localized: "Server") }
    private static var serverFolderLabel: String { String(localized: "Server Folder") }
    private static var opensOnLabel: String { String(localized: "Open on") }
}
