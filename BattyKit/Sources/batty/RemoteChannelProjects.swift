// RemoteChannelProjects.swift

import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation

/// `project create --from-session` and `project edit`, sent to the Batty showing a remote
/// terminal, which saves at once. A Batty before 1.6.11 opens the Project Editor there instead.
nonisolated enum RemoteChannelProject {
    static let needsFromSession = "`project create` from a remote terminal needs --from-session, which saves the Session the user is looking at. For a Project of the server's own Batty, use --on host."

    private static let asCommands = "a program on a server can't set commands or folders for the user's Mac; the user can in the Project Editor"
    private static let asFolder = "a Project needs a folder; give another one with --path"
    private static let unusableFolder = "--path: the folder's path is too long or has characters that can't be sent"
    private static let asPicture = "use --background-set and --background-image, which name Batty's own pictures"

    /// One text for another Project, a missing one and none, as Batty gives one answer for them.
    static func editHint(_ failure: RemoteChannelClient.Failure) -> String? {
        guard failure.status == ChannelStatus.invalid.rawValue, failure.field == "target" else { return RemoteChannelFocus.updateHint(failure) }
        let cli = ServiceNames.current.cliCommandName
        return "A program in this terminal can only edit the Project that its own Session belongs to; `\(cli) session info` names it. For another Project, ask the user to edit it in Batty's Project Editor."
    }

    /// The fields both verbs take. Throws for an option that can't be sent, so that a program never
    /// believes that it took effect. The folder is one of this computer; the channel calls it
    /// `remote-root`.
    static func arguments(
        _ options: ProjectWriteOptions, cwd: String = FileManager.default.currentDirectoryPath, noRemote: Bool = false, noShared: Bool = false, noPath: Bool = false
    ) throws -> [String: ChannelJSON] {
        let notSent = [
            ("no-path", noPath, asFolder),
            ("preset", options.preset != nil, "--from-session saves the layout on screen, and the user can choose a preset in the Project Editor"),
            ("layout", options.layout != nil, asCommands), ("layout-json", options.layoutJson != nil, asCommands),
            ("startup-command", !options.startupCommand.isEmpty, asCommands),
            ("background-id", options.backgroundId != nil, asPicture), ("background-digest", options.backgroundDigest != nil, asPicture),
            ("background-file", options.backgroundFile != nil, asPicture),
        ]
        if let refused = notSent.first(where: \.1) {
            throw ChannelCommandError(message: "--\(refused.0) isn't available from a remote terminal: \(refused.2)")
        }
        let folder = options.path.map { ProjectWriteOptions.resolvedPath($0, cwd: cwd) }
        // Foundation cuts a longer path to this length.
        if let folder, folder.unicodeScalars.count >= ChannelLimits.serverFolder || ChannelText.clean(folder) != folder {
            throw ChannelCommandError(message: unusableFolder)
        }
        // The older options that said where a Project opens. One of them, sent on, gives the one warning.
        let namesAPlace = noRemote || options.remote != nil || options.opensOn != nil || (options.path != nil && options.remoteRoot != nil)
        return [
            "from-session": RemoteChannelEdit.flag(options.fromSession), "session": try RemoteChannelEdit.id(options.session, option: "session"),
            "name": RemoteChannelEdit.text(options.name),
            "color": RemoteChannelEdit.text(options.color), "color-hex": RemoteChannelEdit.text(options.colorHex),
            "symbol": RemoteChannelEdit.text(options.symbol), "symbol-name": RemoteChannelEdit.text(options.symbolName),
            "theme": RemoteChannelEdit.text(options.theme), "theme-dark": RemoteChannelEdit.text(options.themeDark),
            "theme-light": RemoteChannelEdit.text(options.themeLight), "no-theme": RemoteChannelEdit.flag(options.noTheme),
            "shared": RemoteChannelEdit.flag(options.shared), "no-shared": RemoteChannelEdit.flag(noShared),
            "background-set": RemoteChannelEdit.text(options.backgroundSet), "background-image": RemoteChannelEdit.text(options.backgroundImage),
            "no-background": RemoteChannelEdit.flag(options.noBackground),
            "opacity": options.opacity.map { .int($0) }, "terminal-opacity": options.terminalOpacity.map { .int($0) },
            "remote-root": RemoteChannelEdit.text(folder ?? options.remoteRoot),
            "opens-on": namesAPlace ? .string(ProjectOpensOnOption.remote.rawValue) : nil,
        ].compactMapValues { $0 }
    }

    /// The folder under the name and in the form it has in the JSON of `project create` on a Mac.
    static func withRootPath(_ result: ChannelJSON, home: String) -> ChannelJSON {
        guard case .object(var fields) = result, case .string(let folder)? = fields.removeValue(forKey: "remoteRoot") else { return result }
        fields["rootPath"] = .string(whole(folder, home: home))
        return .object(fields)
    }

    /// Batty on the user's Mac writes a folder from `~` and may not know the home here.
    static func whole(_ folder: String, home: String) -> String {
        home.hasPrefix("/") && (folder == "~" || folder.hasPrefix("~/")) ? home + folder.dropFirst() : folder
    }

    static func text(_ answer: ChannelAnswer) -> [String]? {
        guard let project = answer.result(as: ChannelProject.self) else { return nil }
        guard project.changed else { return [] }
        guard let name = project.name else {
            return [project.created ? "Saved this Session as a Project" : "Updated this Session's Project"]
        }
        return ["\(project.created ? "Created" : "Updated") \(project.shared == true ? "Shared " : "")Project \"\(name)\""]
    }

    static func notes(_ answer: ChannelAnswer, json: Bool) -> [String] {
        guard let project = answer.result(as: ChannelProject.self) else { return [] }
        let warnings = project.warnings ?? []
        let unchanged = json || project.changed ? [] : [warnings.isEmpty ? RemoteChannelEdit.unchangedNote : "nothing changed"]
        return warnings.map { "warning: \($0)" } + unchanged
    }
}

extension ProjectCreateCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { options.json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        guard options.fromSession else { throw ChannelCommandError(message: RemoteChannelProject.needsFromSession) }
        return (.projectCreate, try RemoteChannelProject.arguments(options))
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { RemoteChannelProject.text(answer) }

    nonisolated func channelJSON(_ result: ChannelJSON) -> ChannelJSON { RemoteChannelProject.withRootPath(result, home: NSHomeDirectory()) }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelProject.notes(answer, json: options.json) }
}

extension ProjectEditCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { options.json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        var args = try RemoteChannelProject.arguments(options, noRemote: noRemote, noShared: noShared, noPath: noPath)
        args["target"] = .string(target)
        return (.projectEdit, args)
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { RemoteChannelProject.text(answer) }

    nonisolated func channelJSON(_ result: ChannelJSON) -> ChannelJSON { RemoteChannelProject.withRootPath(result, home: NSHomeDirectory()) }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelProject.notes(answer, json: options.json) }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelProject.editHint(failure) }
}

/// `project list` and `project open`: only the Projects that the user has opened on this server or saved from it.
nonisolated enum RemoteChannelProjectOpen {
    static let refusesNew = "`--new` isn't available from a remote terminal: only the user opens another copy, in Batty"
    static let refusesServer = "`--server` isn't available from a remote terminal: it opens on this server"

    /// The JSON has whole folders, as `project list --json` has on a Mac: `~` in quotes is no folder
    /// for a script.
    static func withWholeFolders(_ result: ChannelJSON, home: String) -> ChannelJSON {
        guard case .object(var fields) = result, case .array(let projects)? = fields["projects"] else { return result }
        fields["projects"] = .array(projects.map { project in
            guard case .object(var entry) = project, case .string(let folder)? = entry["folder"] else { return project }
            entry["folder"] = .string(RemoteChannelProject.whole(folder, home: home))
            return .object(entry)
        })
        return .object(fields)
    }

    static func table(_ list: ChannelProjectList) -> String {
        guard !list.projects.isEmpty else { return "No Project has been opened on \(list.server) or saved from it." }
        let name = max("NAME".count, list.projects.map(\.name.count).max() ?? 0) + 2
        let folder = max("FOLDER".count, list.projects.map(\.folder.count).max() ?? 0) + 2
        func pad(_ text: String, _ width: Int) -> String { text + String(repeating: " ", count: max(0, width - text.count)) }
        return ([pad("NAME", name) + pad("FOLDER", folder) + "PANES"] + list.projects.map { project in
            pad(project.name, name) + pad(project.folder, folder) + String(project.panes)
                + (project.isOpen ? "  open" : "") + (project.opens ? "" : "  has views of the user's Mac")
        }).joined(separator: "\n")
    }
}

extension ProjectListCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) { (.projectList, [:]) }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? {
        answer.result(as: ChannelProjectList.self).map { [RemoteChannelProjectOpen.table($0)] }
    }

    nonisolated func channelJSON(_ result: ChannelJSON) -> ChannelJSON { RemoteChannelProjectOpen.withWholeFolders(result, home: NSHomeDirectory()) }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] {
        guard let omitted = answer.result(as: ChannelProjectList.self)?.omitted, omitted > 0 else { return [] }
        return ["\(omitted) more \(omitted == 1 ? "Project doesn't" : "Projects don't") fit in the answer"]
    }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelFocus.updateHint(failure) }
}

extension ProjectOpenCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        if new { throw ChannelCommandError(message: RemoteChannelProjectOpen.refusesNew) }
        if server != nil { throw ChannelCommandError(message: RemoteChannelProjectOpen.refusesServer) }
        return (.projectOpen, ["name": .string(name)])
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? {
        guard let opened = answer.result(as: ChannelProjectOpened.self) else { return nil }
        if opened.focused { return ["\(opened.created ? "Opened" : "Focused") Session \"\(opened.name)\""] }
        return [opened.created ? "Opened \(opened.name). The user sees it in the sidebar." : "\(opened.name) is open already. The user sees it in the sidebar."]
    }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] {
        answer.result(as: ChannelProjectOpened.self)?.note.map { [$0] } ?? []
    }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelFocus.updateHint(failure) }
}
