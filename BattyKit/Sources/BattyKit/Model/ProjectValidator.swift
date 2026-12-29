// ProjectValidator.swift

import Foundation

/// The Project rules shared by the Project Editor and the CLI's
/// `project create`/`edit`, so the two can't drift. Pure: it runs from `body`,
/// so `presence` gives answers that are already there and never looks.
enum ProjectValidator {
    /// `stored` is the Project that `project` is an edit of. A fault it already
    /// has is only a warning, so no stored Project is impossible to edit.
    static func validate(
        _ project: Project,
        others: [Project],
        stored: Project? = nil,
        rootNeedsChoosing: Bool = false,
        presence: (String) -> FolderPresence,
        imageState: (String) -> BackgroundImageState,
        captureNotes: [ProjectEditorField: String] = [:],
        flags: FeatureFlags
    ) -> ProjectEditorValidation {
        var result = ProjectEditorValidation()

        if project.name.isEmpty {
            result.errors[.name] = String(localized: "Give the Project a name.", comment: "Project Editor validation")
        } else if let clash = others.first(where: {
            $0.id != project.id && $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == project.name.lowercased()
        }) {
            result.errors[.name] = String(localized: "Another Project is already named \u{201C}\(clash.name)\u{201D}.", comment: "Project Editor validation; names are unique ignoring case")
        }

        let rootIsUsable: Bool
        if rootNeedsChoosing {
            result.errors[.root] = String(localized: "Batty could not tell which folder this Session works in. Choose the Project's root folder.", comment: "Project Editor validation: a captured Session with no known folder")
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
                result.warnings[.root] = String(localized: "This folder isn't answering. The Project can't open here until it does.", comment: "Project Editor warning: the disk or server the root folder is on doesn't answer; saving is still allowed")
                rootIsUsable = false
            case .missing, .notAFolder:
                result.warnings[.root] = String(localized: "This folder isn't on this Mac.", comment: "Project Editor: the Project's folder isn't on this Mac; saving is allowed, and it opens on a remote")
                rootIsUsable = false
            }
        }

        for (slot, pane) in project.layout.panes.enumerated() {
            switch pane.kind {
            case .terminal:
                for (index, tab) in pane.tabs.enumerated() {
                    let hasCommand = StartupCommandText.normalized(tab.startupCommand) != nil
                    checkDirectory(
                        tab.workingDirectory, field: .tabDirectory(slot: slot, tab: index), project: project, rootIsUsable: rootIsUsable,
                        presence: presence,
                        missingFolderWarning: hasCommand
                            ? String(localized: "This folder does not exist yet; the Tab opens in the root folder instead, and its startup command doesn't run.", comment: "Project Editor warning: a Tab with a startup command")
                            : String(localized: "This folder does not exist yet; the Tab opens in the root folder instead.", comment: "Project Editor warning"),
                        into: &result)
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
                    pane.repositoryPath ?? ".", field: .repository(slot: slot), project: project, rootIsUsable: rootIsUsable,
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
        if !result.errors.isEmpty, let stored {
            let faults = storedFaults(of: stored, flags: flags)
            for (field, message) in result.errors where !(field == .root && rootNeedsChoosing) {
                guard let fault = StoredFault(field, in: project, message: message), faults.contains(fault) else { continue }
                result.errors[field] = nil
                result.warnings[field] = message
            }
        }
        for (field, note) in captureNotes where result.errors[field] == nil && result.warnings[field] == nil {
            result.warnings[field] = note
        }
        return result
    }

    /// An error and the value it is about, wherever in the layout that is: a
    /// Tab may have moved since. Nil for a field whose errors always count.
    private struct StoredFault: Hashable {
        let value: String
        let message: String

        init?(_ field: ProjectEditorField, in project: Project, message: String) {
            let panes = project.layout.panes
            let value: String?
            switch field {
            case .root: value = project.rootPath
            case .tabDirectory(let slot, let tab): value = panes[slot].tabs[tab].workingDirectory
            case .tabCommand(let slot, let tab): value = panes[slot].tabs[tab].startupCommand
            case .repository(let slot): value = panes[slot].repositoryPath
            default: value = nil
            }
            guard let value else { return nil }
            (self.value, self.message) = (value, message)
        }
    }

    private static func storedFaults(of stored: Project, flags: FeatureFlags) -> Set<StoredFault> {
        let stored = ProjectDraft.normalized(stored)
        // No error depends on a folder or an image being there.
        let errors = validate(stored, others: [], presence: { _ in .noAnswer }, imageState: { _ in .none }, flags: flags).errors
        return Set(errors.compactMap { StoredFault($0.key, in: stored, message: $0.value) })
    }

    /// The folder on this Mac that each field of `project` names and
    /// `validate` asks about. Worked out from paths alone.
    static func folders(of project: Project) -> [ProjectEditorField: String] {
        guard project.rootPath.hasPrefix("/") else { return [:] }
        var folders: [ProjectEditorField: String] = [.root: project.rootPath]
        for (slot, pane) in project.layout.panes.enumerated() {
            switch pane.kind {
            case .terminal:
                for (index, tab) in pane.tabs.enumerated() {
                    folders[.tabDirectory(slot: slot, tab: index)] = project.resolve(tab.workingDirectory)?.path
                }
            case .gitStatus:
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
        case .startupCommands: "startup-commands"
        }
    }
}
