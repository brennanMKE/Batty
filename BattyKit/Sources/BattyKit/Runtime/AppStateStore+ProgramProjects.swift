// AppStateStore+ProgramProjects.swift

import BattyChannelCore
import BattyXPCCore
import Foundation

/// `project.create` and `project.edit` from a program in a remote terminal. Both save at once,
/// through the writer of the local `batty`, or save nothing and say why. A picture is downloaded
/// first when it isn't here yet. `ProgramProjectWrite` has the rules on top of the local ones.
/// Startup commands are never approved by either, so the user sees them before any runs.
extension AppStateStore {
    /// One of Batty's own pictures.
    private struct Picture {
        let set: String
        let image: HostedBackgroundImage
        /// Nil until its full copy is on this Mac.
        var digest: String?
    }

    /// A request with its names looked up on this Mac.
    private struct Wanted {
        let fields: ChannelProjectFields
        /// What the local verb would be asked for, without the picture.
        var request: ProjectWriteRequest
        /// About what was left out.
        var warnings: [String] = []
        let server: RemoteServerRef

        var removesPicture: Bool { fields.picture == .removed }

        func adding(_ more: [String]) -> Wanted {
            var wanted = self
            wanted.warnings += more
            return wanted
        }
    }

    private enum PictureLookup {
        case found(Picture?), refused(ProgramChangePreparation)
    }

    static let projectPictureNotLoaded = "the image couldn't be downloaded or copied on the user's Mac; nothing was saved"

    static func unknownThemeWarning(_ field: String) -> String { "\(field): not a Theme on this Mac, so it wasn't used" }

    static func unknownSymbolWarning(_ name: String) -> String {
        "symbol-name: \"\(name)\" is not an SF Symbol on this Mac, so the Project shows a folder; use the exact name from Apple's SF Symbols app"
    }

    /// A fixed text for each reason. The local message never goes to a server: it can hold a folder
    /// on this Mac or another Project's name.
    static func programOutcome(of failure: ProjectWriteFailure, server: RemoteServerRef) -> RemoteRequestOutcome {
        switch failure.kind {
        case .turnedOff: .declined
        case .nameTaken: .failed("a Project with that name exists; nothing was saved")
        case .unclearFolder:
            .failed("the folder of this Session on \(server.name) isn't known, so nothing was saved; give it with --remote-root, or ask the user to choose Projects > Save Session as Project\u{2026} in Batty")
        case .tabsElsewhere:
            .failed("this Session also has Tabs that aren't on \(server.name), so its layout wasn't saved and nothing was changed; ask the user to update the Project in Batty's Projects menu")
        case .layoutLoss:
            .failed("Panes, Tabs or startup commands that the Project has would be lost, so nothing was saved; ask the user to update the Project in Batty's Projects menu")
        case .opensElsewhere: .failed("the user hasn't opened this Project on \(server.name), so nothing was saved; ask them to update it in Batty's Projects menu")
        case .folderIsFixed: .failed("--remote-root: only the user changes the folder of a saved Project, in Batty; nothing was saved")
        case .changedMeanwhile: .failed("the Project was changed meanwhile, so nothing was saved")
        case .controlLost: .failed("Batty stopped controlling this terminal meanwhile, so nothing was saved")
        case .other: .failed("the Project couldn't be saved; nothing was changed")
        }
    }

    // MARK: - Create

    func prepareProjectCreate(_ fields: ChannelProjectFields, callerFolder: String?, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        guard let server = location.tab.remote?.server else { return .unsupported }
        guard isNamed(server, by: fields.server) else { return .invalid("remote") }
        let picture: Picture?
        switch lookUp(fields.picture) {
        case .found(let found): picture = found
        case .refused(let refusal): return refusal
        }
        let sessionID = location.session.id
        var wanted = wanted(fields, server: server)
        wanted.request.layout = .fromSession(sessionID)
        if picture != nil, wanted.request.imageOpacityPercent == nil {
            wanted.request.imageOpacityPercent = TerminalBackgroundSettings.percent(TerminalBackgroundSettings.cliFirstImageOpacity)
        }
        return .perform(saving(wanted, picture, callerFolder: callerFolder, askedFrom: location) { written, picture in
            Self.answer(wanted.adding(Self.leftOutWarnings(written, server: server) + Self.placeWarnings(fields)), picture, saved: written.saved, created: true, changed: true)
        })
    }

    /// The count of Tabs is the one that `session.info` gives, which lists every view. Nothing else is
    /// told of either.
    private static func leftOutWarnings(_ written: WrittenProject, server: RemoteServerRef) -> [String] {
        var warnings: [String] = []
        if written.tabsLeftOut > 0 {
            let tabs = written.tabsLeftOut == 1 ? "1 Tab of this Session isn't on \(server.name), so it was left out" : "\(written.tabsLeftOut) Tabs of this Session aren't on \(server.name), so they were left out"
            warnings.append("\(tabs), and the Session doesn't belong to the new Project")
        }
        if written.viewsLeftOut > 0 {
            warnings.append(written.viewsLeftOut == 1 ? "1 view of this Session doesn't read \(server.name), so it was left out" : "\(written.viewsLeftOut) views of this Session don't read \(server.name), so they were left out")
        }
        if written.tabsOutsideFolder > 0 {
            let tabs = written.tabsOutsideFolder == 1 ? "1 Tab has a folder that isn't in the Project's by its path, so it opens" : "\(written.tabsOutsideFolder) Tabs have folders that aren't in the Project's by their paths, so they open"
            warnings.append("\(tabs) in the Project's folder; --remote-root chooses another one")
        }
        return warnings
    }

    private static func placeWarnings(_ fields: ChannelProjectFields) -> [String] {
        fields.server != nil || fields.opensOnServer ? ["a Project doesn't store where it opens, so --remote and --opens-on save nothing"] : []
    }

    // MARK: - Edit

    func prepareProjectEdit(_ edit: ChannelProjectEdit, callerFolder: String?, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        guard let server = location.tab.remote?.server else { return .unsupported }
        // One answer for another Project, a missing one and none, so that names can't be tried out.
        guard let stored = location.session.projectID.flatMap({ projectStore.project(id: $0) }), Self.isNamed(stored, by: edit.target) else {
            return .invalid("target")
        }
        let fields = edit.project
        guard isNamed(server, by: fields.server) else { return .invalid("remote") }
        guard fields.opacity == nil || fields.picture != nil || stored.background?.imagePath != nil else { return .invalid("opacity") }
        let picture: Picture?
        switch lookUp(fields.picture) {
        case .found(let found): picture = found
        case .refused(let refusal): return refusal
        }
        if fields.serverFolder != nil, case .failed(let why) = Self.programOutcome(of: ProjectWriteFailure(.folderIsFixed), server: server) {
            return .failed(why ?? "")
        }
        var wanted = wanted(fields, server: server)
        wanted.warnings += Self.placeWarnings(fields)
        if edit.fromSession { wanted.request.layout = .fromSession(location.session.id) }
        // The writer looks again. This saves a download for nothing.
        if edit.fromSession,
           !ProgramProjectWrite(server: server, askingTabID: location.tab.id, refusal: { nil }).isHome(of: stored, session: location.session),
           case .failed(let why) = Self.programOutcome(of: ProjectWriteFailure(.opensElsewhere), server: server) {
            return .failed(why ?? "")
        }

        // The copy a Project uses is in a folder named for the picture's digest.
        let newPicture = picture.flatMap { $0.digest != nil && $0.digest == Self.digest(of: stored) ? nil : $0 }
        // Stands in for the copy, which is made later.
        let standIn = newPicture.map { backgroundImages.hosted.imageDirectory.appendingPathComponent($0.digest ?? "new").path }
        guard let planned = try? ProjectWriteBuilder.apply(
            wanted.request, to: stored, imagePath: wanted.removesPicture ? .some(nil) : standIn.map { .some($0) }) else { return .invalid("opacity") }
        // `changed` false would tell a server what `session.info` withholds from it.
        let asksWithheld = (fields.name != nil || fields.color != nil || fields.symbol != nil)
            && !lookIsGiven([.name, .color, .symbol], of: location.session, to: server.pin)
        guard planned != stored || edit.fromSession || asksWithheld else {
            return .unchanged(Self.answer(wanted, picture, saved: stored, created: false, changed: false))
        }

        return .perform(saving(wanted, newPicture, editing: stored.id, callerFolder: callerFolder, askedFrom: location) { written, copied in
            var before = written.previous
            before?.modifiedAt = written.saved.modifiedAt
            return Self.answer(wanted.adding(Self.leftOutWarnings(written, server: server)), copied ?? picture, saved: written.saved, created: false, changed: asksWithheld || before != written.saved)
        })
    }

    /// By name, ignoring case, or id. `session.info` gives the name cleaned and cut, so that form counts.
    static func isNamed(_ project: Project, by target: String) -> Bool {
        UUID(uuidString: target) == project.id
            || ChannelText.clip(ChannelText.clean(project.name), to: ChannelLimits.projectName).lowercased() == target.lowercased()
    }

    // MARK: - Both

    /// Downloads and copies `picture`, then saves. What let the request through must still hold
    /// after the last wait: the setting isn't Never, and the asking Tab controls its terminal, in
    /// the Session that is saved, which is still one of the Project that is edited.
    private func saving(
        _ wanted: Wanted, _ picture: Picture?, editing projectID: UUID? = nil, callerFolder: String?, askedFrom location: WindowRuntime.BellLocation,
        answer: @escaping @MainActor (WrittenProject, Picture?) -> ChannelJSON?
    ) -> ProgramChangePerformer {
        let (sessionID, askingTab, server) = (location.session.id, location.tab.id, wanted.server)
        return { [weak self] finish in
            guard let self else { return finish(.failed(nil)) }
            Task {
                var program = ProgramProjectWrite(server: server, askingTabID: askingTab, callerFolder: callerFolder, refusal: { [self] in
                    guard RemoteHostRequestPolicyStore.programPolicy(pin: server.pin, defaults: preferences) != .never else { return .turnedOff }
                    guard let session = controllingLocation(ofTab: askingTab)?.session, session.id == sessionID else { return .controlLost }
                    return projectID == nil || session.projectID == projectID ? nil : .changedMeanwhile
                })
                var copied = picture
                if let picture {
                    let images = self.backgroundImages
                    guard let path = await images.hosted.select(picture.image).value,
                          let copy = await self.projectBackgrounds.importer.adoptImage(path: path, from: images.pickSources)
                    else { return finish(.failed(Self.projectPictureNotLoaded)) }
                    program.imagePath = copy
                    copied?.digest = TerminalBackgroundImageImporter.digest(ofPath: copy)
                }
                switch await self.writeProject(wanted.request, editing: projectID, for: program) {
                case .success(let written): finish(.ok(answer(written, copied), message: nil))
                case .failure(let failure): finish(Self.programOutcome(of: failure, server: server))
                }
            }
        }
    }

    /// Whether `name`, if there is one, is the asking server, by the names that `batty` takes for it.
    /// Every other name gets one answer, so that it can't find out which servers this Mac is paired with.
    private func isNamed(_ server: RemoteServerRef, by name: String?) -> Bool {
        guard let name else { return true }
        return (try? RemoteViewServerMatch.resolve(name, servers: [server], hostnames: remoteServerDirectory.hostnames).get()) != nil
    }

    /// As for `background.apply`: only from the catalog that is here already, so a request never
    /// fetches one, and only from Batty's own host.
    private func lookUp(_ picture: ChannelProjectFields.Picture?) -> PictureLookup {
        guard case .named(let name)? = picture else { return .found(nil) }
        let hosted = backgroundImages.hosted
        hosted.loadBuiltInFromDisk()
        switch hosted.lookUpBuiltIn(set: name.set, title: name.image) {
        case .notLoaded: return .refused(.failed(ChannelBackgroundList.notLoadedNote))
        case .unknownSet: return .refused(.invalid("background-set"))
        case .unknownImage: return .refused(.invalid("background-image"))
        case .found(let found):
            let copy = hosted.builtInImagesOnThisMac().first { $0.image == found.image }
            return .found(Picture(set: found.set, image: found.image, digest: copy?.digest))
        }
    }

    /// Looks up what only this Mac knows. Changes nothing, and reads no folder but Batty's own.
    private func wanted(_ fields: ChannelProjectFields, server: RemoteServerRef) -> Wanted {
        var wanted = Wanted(
            fields: fields,
            request: ProjectWriteRequest(
                name: fields.name, imageOpacityPercent: fields.opacity, terminalOpacityPercent: fields.terminalOpacity,
                remoteRoot: fields.serverFolder, shared: fields.shared),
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
        if wanted.removesPicture { wanted.request.background = ProjectWriteRequest.BackgroundChoice.none }
        return wanted
    }

    /// Built field by field, for what the request named only. `saved` can have another Mac's changes
    /// too, so a value is told only where it is the one asked for.
    private static func answer(
        _ wanted: Wanted, _ picture: Picture?, saved: Project, created: Bool, changed: Bool
    ) -> ChannelJSON? {
        let (fields, request) = (wanted.fields, wanted.request)
        var answer = ChannelProject(created: created, changed: changed)
        if fields.name != nil { answer.name = ChannelText.clip(saved.name, to: ChannelLimits.projectName) }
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
        if let picture, let digest = picture.digest, let background = saved.background, self.digest(of: saved) == digest {
            answer.background = .init(set: picture.set, image: picture.image.title, opacity: TerminalBackgroundSettings.percent(background.imageOpacity))
        }
        if fields.terminalOpacity != nil { answer.terminalOpacity = saved.background.map { TerminalBackgroundSettings.percent($0.terminalOpacity) } }
        if fields.serverFolder != nil {
            answer.remoteRoot = ChannelText.clip(ProjectServerChoice.remote(for: saved, on: wanted.server).rootPath, to: ChannelLimits.serverFolder)
        }
        if !warnings.isEmpty { answer.warnings = warnings }
        return try? ChannelJSON(encoding: answer)
    }

    private static func digest(of project: Project) -> String? {
        project.background?.imagePath.flatMap(TerminalBackgroundImageImporter.digest(ofPath:))
    }
}
