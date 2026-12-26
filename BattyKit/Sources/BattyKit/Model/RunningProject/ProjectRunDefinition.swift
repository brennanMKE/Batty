// ProjectRunDefinition.swift

import BelfryProtocol
import Foundation

/// A Project written in Belfry's format, to start it on its server.
nonisolated struct ProjectRunDefinition: Sendable, Equatable {
    /// Which saved Tab a slot was made from. Good for this start only: a
    /// running Project's Tabs move, so a place never finds a terminal later.
    struct SlotOrigin: Sendable, Equatable {
        var slot: String
        /// The Pane's place in `ProjectLayout.panes`.
        var pane: Int
        var tab: Int
    }

    /// A saved Tab, for a message.
    struct TabReference: Sendable, Equatable {
        var title: String?
        var pane: Int
        var tab: Int
    }

    enum Problem: Error, Sendable, Equatable {
        /// The Project given doesn't open on a server.
        case noServer
        /// Belfry can't use the folder on the server.
        case folder
        case noTerminalTabs
        case tooManyTabs(Int)
        /// It can have `most` bytes.
        case commandTooLong(TabReference, most: Int)
        /// An older Belfry types a command as keys, and a shell takes the tab
        /// key as a request to complete, so other text could run than was approved.
        case commandHasTabCharacter(TabReference)
        /// All of it together is more than a server takes in one request.
        case tooLarge
        /// Anything else that Belfry refuses, by its path for the value.
        case refused(path: String, TabReference?)
    }

    /// Belfry takes 6 × 64 KiB and a little for a start. The rest is for the arrangement.
    static let maxBytes = 4 * ProjectRuns.maxArrangementBytes

    /// The longest command for one Tab, all lines together, on a server without
    /// `terminals.input.paste`. That one writes it to the terminal at once,
    /// often before the shell reads, and macOS keeps only 1,024 bytes until
    /// then: of a longer one parts get lost, and what is left can run.
    static let maxTypedCommandBytes = 1_000

    var project: BelfryProject
    /// In the order of `project.tabs`.
    var origins: [SlotOrigin]

    var definition: RunDefinition { RunDefinition(inline: project.json) }
    /// Whether it has a command that only a server with `terminals.input.paste`
    /// may get.
    var needsPaste: Bool { project.tabs.contains { $0.command.map(Self.needsPaste) ?? false } }
    static func needsPaste(_ command: String) -> Bool { command.contains("\t") || command.utf8.count > maxTypedCommandBytes }
    var commandsHash: String { ProjectRuns.commandsHash(for: project) }

    /// `project` is the one to open, so for an Open on Server it is
    /// `opening(on:)`. `newID` makes the Tabs' ids: new ones for every start,
    /// never saved. `pastesCommands`: the server never types a command in a way
    /// that could change it, and says so when it left one out
    /// (`ProjectRunOpener.pastesCommands`).
    @MainActor
    static func make(_ project: Project, pastesCommands: Bool = false, newID: () -> UUID = { UUID() }) throws(Problem) -> ProjectRunDefinition {
        guard project.opensRemotely, let remote = project.remote else { throw .noServer }
        var tabs: [BelfryProject.Tab] = []
        var origins: [SlotOrigin] = []
        var references: [TabReference] = []
        for (paneIndex, pane) in project.layout.panes.enumerated() where pane.kind == .terminal {
            for (tabIndex, saved) in pane.tabs.enumerated() {
                let reference = TabReference(title: RunText.title(saved.title), pane: paneIndex, tab: tabIndex)
                let slot = newID().uuidString.lowercased()
                let command = project.runStartupCommandsOnOpen ? try command(saved.startupCommand, of: reference, isPasted: pastesCommands) : nil
                tabs.append(BelfryProject.Tab(id: slot, title: reference.title, folder: folder(saved.workingDirectory), command: command))
                origins.append(SlotOrigin(slot: slot, pane: paneIndex, tab: tabIndex))
                references.append(reference)
            }
        }
        guard !tabs.isEmpty else { throw .noTerminalTabs }
        guard tabs.count <= BelfryProject.maxTabs else { throw .tooManyTabs(tabs.count) }

        var written = BelfryProject(
            id: project.id.uuidString.lowercased(),
            name: RunText.name(project.name) ?? "Project",
            folder: remote.rootPath,
            color: project.customColorHex ?? project.color.hexString,
            icon: BelfryProject.Icon(symbol: project.customSymbolName ?? project.symbol.systemName),
            tabs: tabs)
        for problem in written.problems() {
            switch problem.path {
            case "folder": throw .folder
            // Only how it looks: not worth refusing a start for.
            case "color": written.color = nil
            case "icon.symbol": written.icon = nil
            default:
                let index = tabs.indices.first { problem.path.hasPrefix("tabs[\($0)].") }
                throw .refused(path: problem.path, index.map { references[$0] })
            }
        }
        let result = ProjectRunDefinition(project: written, origins: origins)
        guard let size = try? JSONEncoder().encode(result.definition).count, size <= maxBytes else { throw .tooLarge }
        return result
    }

    /// The lines that Batty types itself for a Tab that Belfry didn't start.
    @MainActor
    private static func command(_ saved: String?, of tab: TabReference, isPasted: Bool) throws(Problem) -> String? {
        let command = StartupCommandDelivery.lines(from: saved ?? "").joined(separator: "\n")
        if command.isEmpty { return nil }
        if !isPasted, command.contains("\t") { throw .commandHasTabCharacter(tab) }
        let most = isPasted ? BelfryProject.maxCommandBytes : maxTypedCommandBytes
        guard command.utf8.count <= most else { throw .commandTooLong(tab, most: most) }
        return command
    }

    /// Belfry takes a leading `~` for a home folder and refuses it here, but
    /// in a Tab's folder it is a name.
    @MainActor
    static func folder(_ saved: String) -> String? {
        ProjectRemote.relativeFolder(saved).map { $0.hasPrefix("~") ? "./" + $0 : $0 }
    }
}
