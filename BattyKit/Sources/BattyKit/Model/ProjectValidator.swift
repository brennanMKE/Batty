// ProjectValidator.swift

import Foundation

/// The Project rules shared by the Project Editor and the CLI's
/// `project create`/`edit`, so the two can't drift. Pure: it runs from `body`,
/// so `presence` gives answers that are already there and never looks.
enum ProjectValidator {
    static func validate(
        _ project: Project,
        others: [Project],
        rootNeedsChoosing: Bool = false,
        presence: (String) -> FolderPresence,
        imageState: (String) -> BackgroundImageState,
        captureNotes: [ProjectEditorField: String] = [:],
        origins: CaptureOrigins = CaptureOrigins(),
        flags: FeatureFlags,
        remoteGateOpen: Bool = false,
        viewsReadServers: Bool = false,
        isAnotherServer: (String) -> Bool = { _ in true }
    ) -> ProjectEditorValidation {
        var result = ProjectEditorValidation()

        if project.name.isEmpty {
            result.errors[.name] = String(localized: "Give the Project a name.", comment: "Project Editor validation")
        } else if let clash = others.first(where: {
            $0.id != project.id && $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == project.name.lowercased()
        }) {
            result.errors[.name] = String(localized: "Another Project is already named \u{201C}\(clash.name)\u{201D}.", comment: "Project Editor validation; names are unique ignoring case")
        }

        // With the gate closed a remote Project is checked as a local one.
        let opensRemotely = remoteGateOpen && project.opensRemotely
        let gitStatusReadsServer = opensRemotely && viewsReadServers
        let rootIsUsable: Bool
        // With a server too while the placeholder is still there, so no path can save it.
        if rootNeedsChoosing, project.remote == nil || !project.rootPath.isEmpty {
            result.errors[.root] = String(localized: "Batty could not tell which folder this Session works in. Choose the Project's root folder.", comment: "Project Editor validation: a captured Session with no known folder")
            rootIsUsable = false
        } else if project.rootPath.isEmpty, project.remote != nil {
            // Without the gate too, so turning Remote Terminals off never blocks a rename.
            if !project.opensRemotely {
                result.warnings[.root] = String(localized: "There is no folder on this Mac. Batty asks for one when the Project opens here.", comment: "Project Editor warning: a Project with a server, set to open on this Mac, names no folder here")
            } else if opensRemotely, !gitStatusReadsServer, project.layout.panes.contains(where: { $0.kind == .gitStatus }) {
                result.warnings[.root] = String(localized: "Git Status Panes need a folder on this Mac.", comment: "Project Editor warning: a Project that opens on a server names no folder on this Mac, and its Git Status Panes read this Mac")
            }
            rootIsUsable = false
        } else if project.rootPath.isEmpty {
            result.errors[.root] = String(localized: "Choose the Project's root folder.", comment: "Project Editor validation")
            rootIsUsable = false
        } else if !project.rootPath.hasPrefix("/") {
            result.errors[.root] = String(localized: "The root folder must be an absolute path.", comment: "Project Editor validation")
            rootIsUsable = false
        } else {
            switch presence(project.rootPath) {
            case .folder:
                rootIsUsable = true
            case .noAnswer:
                // On a server nothing waits for the folder here.
                if !opensRemotely {
                    result.warnings[.root] = String(localized: "This folder isn't answering. The Project can't open here until it does.", comment: "Project Editor warning: the disk or server the root folder is on doesn't answer; saving is still allowed")
                }
                rootIsUsable = false
            case .missing, .notAFolder:
                if opensRemotely, let remote = project.remote {
                    let needsFolderHere = !gitStatusReadsServer && project.layout.panes.contains { $0.kind == .gitStatus }
                    result.warnings[.root] = needsFolderHere
                        ? String(localized: "This folder isn't on this Mac. Tabs open on \(remote.serverName); Git Status Panes need the folder here.", comment: "Project Editor warning: a Project that opens on a server has no local folder; the argument is the server's name")
                        : String(localized: "This folder isn't on this Mac. Tabs open on \(remote.serverName).", comment: "Project Editor warning: a Project that opens on a server has no local folder, and no view needs it; the argument is the server's name")
                } else {
                    result.warnings[.root] = String(localized: "This folder isn't on this Mac. The Project can't open here until it is.", comment: "Project Editor warning: the root folder is missing; saving is still allowed")
                }
                rootIsUsable = false
            }
        }

        if let remote = project.remote {
            let folder = remote.rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if folder.isEmpty {
                result.errors[.remoteFolder] = String(localized: "Enter the folder on \(remote.serverName).", comment: "Project Editor validation: the remote folder is empty; the argument is the server's name")
            } else if !Self.isRemoteFolderShape(folder) {
                result.errors[.remoteFolder] = String(localized: "The folder on \(remote.serverName) must start with / or ~.", comment: "Project Editor validation: the remote folder is relative; the argument is the server's name")
            }
        }

        for (slot, pane) in project.layout.panes.enumerated() {
            switch pane.kind {
            case .terminal:
                for (index, tab) in pane.tabs.enumerated() {
                    // A remote Project's Tab folders are on the server.
                    if !opensRemotely {
                        let hasCommand = StartupCommandText.normalized(tab.startupCommand) != nil
                        checkDirectory(
                        tab.workingDirectory, field: .tabDirectory(slot: slot, tab: index), project: project, rootIsUsable: rootIsUsable,
                        presence: presence,
                        missingFolderWarning: hasCommand
                            ? String(localized: "This folder does not exist yet; the Tab opens in the root folder instead, and its startup command doesn't run.", comment: "Project Editor warning: a Tab with a startup command")
                            : String(localized: "This folder does not exist yet; the Tab opens in the root folder instead.", comment: "Project Editor warning"),
                        into: &result)
                    }
                    if let command = tab.startupCommand, let problem = commandProblem(command) {
                        result.errors[.tabCommand(slot: slot, tab: index)] = problem
                    }
                    if let path = tab.background?.imagePath, let warning = imageWarning(imageState(path)) {
                        result.warnings[.tabBackground(slot: slot, tab: index)] = warning
                    }
                }
                if let path = pane.background?.imagePath, let warning = imageWarning(imageState(path)) {
                    result.warnings[.paneBackground(slot: slot)] = warning
                }
            case .gitStatus:
                checkDirectory(
                    pane.repositoryPath ?? ".", field: .repository(slot: slot), project: project, rootIsUsable: rootIsUsable && !gitStatusReadsServer,
                    presence: presence,
                    missingFolderWarning: String(localized: "This folder does not exist yet; the Git Status view will not find a repository there.", comment: "Project Editor warning"),
                    into: &result)
            case .logs:
                // With the flag off the slot is kept as is, like `.unavailable`.
                guard PaneContentKind.logs.isOffered(flags: flags) else { break }
                let settings = LogsStreamSettings(
                    predicate: pane.logPredicate ?? "",
                    level: pane.logLevel.flatMap(LogsQueryLevel.init(rawValue:)) ?? .default
                )
                if LogsQueryValidation.error(for: settings) != nil {
                    result.warnings[.logPredicate(slot: slot)] = String(localized: "The Logs Pane opens waiting for a valid predicate.", comment: "Project Editor warning: a Logs Pane's predicate is empty or Batty refuses it")
                }
            case .processStatus, .systemMetrics, .lmStudioDashboard, .storage, .unavailable:
                break
            }
        }
        if let path = project.background?.imagePath, let warning = imageWarning(imageState(path)) {
            result.warnings[.background] = warning
        }
        if let name = unavailableThemeNames(project.theme).first {
            result.warnings[.theme] = String(localized: "“\(name)” isn't available in this version of Batty. Sessions opened from this Project use the Settings Theme instead until it is. Saving keeps it.", comment: "Project Editor: the Project names a Theme this Mac doesn't have; the argument is the name")
        }
        // Nil when the server may be this Mac: opening then decides.
        let tabsOpen: CaptureOrigins.Place? = if opensRemotely, let remote = project.remote {
            isAnotherServer(remote.serverKeyHash) ? CaptureOrigins.Place(remote) : nil
        } else {
            .thisMac
        }
        let messages = origins.messages(for: project, notes: captureNotes, tabsOpen: tabsOpen, viewsOpen: tabsOpen == nil || viewsReadServers ? tabsOpen : .thisMac)
        result.warnings[.opensOn] = messages.line
        for (field, note) in messages.notes where result.errors[field] == nil && result.warnings[field] == nil {
            result.warnings[field] = note
        }
        return result
    }

    /// The folder on this Mac that each field of `project` names and
    /// `validate` asks about. Worked out from paths alone.
    static func folders(of project: Project, opensRemotely: Bool, viewsReadServers: Bool) -> [ProjectEditorField: String] {
        guard project.rootPath.hasPrefix("/") else { return [:] }
        var folders: [ProjectEditorField: String] = [.root: project.rootPath]
        for (slot, pane) in project.layout.panes.enumerated() {
            switch pane.kind {
            case .terminal where !opensRemotely:
                for (index, tab) in pane.tabs.enumerated() {
                    folders[.tabDirectory(slot: slot, tab: index)] = project.resolve(tab.workingDirectory)?.path
                }
            case .gitStatus where !(opensRemotely && viewsReadServers):
                folders[.repository(slot: slot)] = project.resolve(pane.repositoryPath ?? ".")?.path
            default:
                break
            }
        }
        return folders
    }

    /// `~`, `~/…` or `/…`: a relative folder has no meaning on a server.
    /// The CLI's `ProjectWriteOptions.isRemoteRootShape` applies the same rule.
    static func isRemoteFolderShape(_ folder: String) -> Bool {
        folder == "~" || folder.hasPrefix("~/") || folder.hasPrefix("/")
    }

    /// The Theme names in `theme` that this Mac's catalog doesn't have.
    static func unavailableThemeNames(_ theme: ThemePair?) -> [String] {
        guard let theme else { return [] }
        var names: [String] = []
        for name in [theme.dark, theme.light].compactMap({ $0 }) where BattyThemeCatalog.theme(named: name) == nil && !names.contains(name) {
            names.append(name)
        }
        return names
    }

    static func imageWarning(_ state: BackgroundImageState) -> String? {
        switch state {
        case .none, .usable:
            nil
        case .missing:
            String(localized: "Image not found. Choose it again.")
        case .rejected:
            String(localized: "The saved image can't be used. Choose it again.")
        }
    }

    private static func checkDirectory(
        _ relative: String,
        field: ProjectEditorField,
        project: Project,
        rootIsUsable: Bool,
        presence: (String) -> FolderPresence,
        missingFolderWarning: String,
        into result: inout ProjectEditorValidation
    ) {
        // The escape check is lexical, so it works without a folder too.
        var rooted = project
        rooted.rootPath = project.storedRootPath
        guard rooted.rootPath.hasPrefix("/") else { return }
        guard let url = rooted.resolve(relative) else {
            result.errors[field] = String(localized: "This path leaves the Project's root folder.", comment: "Project Editor validation")
            return
        }
        guard rootIsUsable else { return }
        switch presence(url.path) {
        case .missing, .notAFolder: result.warnings[field] = missingFolderWarning
        case .folder, .noAnswer: break
        }
    }

    /// A command is delivered line by line with control and format
    /// characters dropped (`StartupCommandDelivery.lines(from:)`). Text that
    /// delivery would alter is refused here rather than run differently from
    /// what the user typed and approved.
    static func commandProblem(_ command: String) -> String? {
        let expected = command.components(separatedBy: .newlines).filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if StartupCommandDelivery.lines(from: command) != expected {
            return String(localized: "This command contains control characters that cannot be typed into a shell.", comment: "Project Editor validation")
        }
        return nil
    }
}

extension ProjectEditorField {
    /// The field's name in CLI errors, as a path into the layout document.
    var cliPath: String {
        switch self {
        case .name: "name"
        case .root: "path"
        case .repository(let slot): "layout.panes[\(slot)].repository"
        case .logPredicate(let slot): "layout.panes[\(slot)].predicate"
        case .tabDirectory(let slot, let tab): "layout.panes[\(slot)].tabs[\(tab)].cwd"
        case .tabCommand(let slot, let tab): "layout.panes[\(slot)].tabs[\(tab)].command"
        case .background: "background"
        case .tabBackground(let slot, let tab): "layout.panes[\(slot)].tabs[\(tab)].background"
        case .paneBackground(let slot): "layout.panes[\(slot)].background"
        case .theme: "theme"
        case .remoteServer: "remote"
        case .remoteFolder: "remote-root"
        case .opensOn: "opens-on"
        case .startupCommands: "startup-commands"
        }
    }
}
