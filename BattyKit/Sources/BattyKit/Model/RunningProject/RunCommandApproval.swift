// RunCommandApproval.swift

import BelfryProtocol
import Foundation

/// The startup commands that a server would type when it starts places of a run again, and whether
/// the user approved them. They are the server's own text, which can be older than the saved
/// Project's, or another Mac's.
nonisolated struct RunCommandApproval: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        var slot: String
        var name: String
        var command: String
        /// Nil when the server doesn't say it (before Belfry 0.4.4).
        var folder: String?
    }

    /// Why a command isn't run from here.
    enum Obstacle: Sendable, Equatable {
        /// The user can't see what it is.
        case unseen
        /// This server types commands as keys.
        case tabCharacter, tooLong
    }

    /// One for each place with a command, in the run's order.
    var entries: [Entry]

    init(_ slots: [RunSlot], names: [String: String] = [:]) {
        entries = slots.compactMap { slot in
            slot.command.map { Entry(slot: slot.slot, name: names[slot.slot] ?? RunText.title(slot.title) ?? "", command: $0, folder: slot.folder) }
        }
    }

    /// Nothing would be typed, so there is nothing to ask.
    var isEmpty: Bool { entries.isEmpty }
    /// Of the text byte for byte, so that nothing else can run than what was approved.
    var hash: String { ProjectRuns.commandsHash(entries.map { ($0.slot, $0.command) }) }
    var needsPaste: Bool { entries.contains { ProjectRunDefinition.needsPaste($0.command) } }

    func obstacle(pastes: Bool) -> Obstacle? {
        if entries.contains(where: { !Self.canShow($0.command) }) { return .unseen }
        guard !pastes, let entry = entries.first(where: { ProjectRunDefinition.needsPaste($0.command) }) else { return nil }
        return entry.command.contains("\t") ? .tabCharacter : .tooLong
    }

    /// Whether the same commands would run at the same places in the same folders.
    func runsTheSame(as other: RunCommandApproval) -> Bool {
        entries.map { [$0.slot, $0.command, $0.folder] } == other.entries.map { [$0.slot, $0.command, $0.folder] }
    }

    /// Whether the user approved all of it already, with “Don't ask again”: each command is one of
    /// the saved Project's in the same folder, and `project`, as it opens on that server, does so in
    /// `runFolder`. A folder that the server doesn't name wasn't approved.
    @MainActor
    func isApproved(in project: Project?, pin: String, runFolder: String, home: String? = nil) -> Bool {
        guard let project, project.opensRemotely, let remote = project.remote, remote.serverKeyHash == pin,
              Self.isSameFolder(remote.rootPath, runFolder, home: home),
              ProjectStartupTrust.decide(project) == .runWithoutPrompt else { return false }
        let approved = Self.commands(of: project, in: runFolder)
        return entries.allSatisfy { entry in approved.contains { $0.command == entry.command && $0.folder == entry.folder } }
    }

    /// Whether a Project's folder on a server is the one a run was started in, which can be written out
    /// there. Without the server's `home` only the same text is.
    @MainActor
    static func isSameFolder(_ folder: String?, _ runFolder: String, home: String?) -> Bool {
        guard let folder else { return false }
        if folder == runFolder { return true }
        guard let home, home.hasPrefix("/") else { return false }
        let (one, other) = (SessionTerminalHome.expanding(folder, home: home), SessionTerminalHome.expanding(runFolder, home: home))
        return Project.standardizedRoot(one) == Project.standardizedRoot(other)
    }

    /// Whether these are the commands that `project`, as it opens on that server, would start with, and
    /// it does so in `runFolder`: each as often and in the same folder. Where they are in the layout doesn't matter.
    /// A folder that the server doesn't name can't tell a change.
    @MainActor
    func isSaved(in project: Project, pin: String, runFolder: String, home: String? = nil) -> Bool {
        guard project.opensRemotely, let remote = project.remote, remote.serverKeyHash == pin,
              Self.isSameFolder(remote.rootPath, runFolder, home: home) else { return false }
        var saved = project.runStartupCommandsOnOpen ? Self.commands(of: project, in: runFolder) : []
        // Those with a folder first, so that one without it doesn't take their place.
        for entry in entries.filter({ $0.folder != nil }) + entries.filter({ $0.folder == nil }) {
            guard let index = saved.firstIndex(where: { $0.command == entry.command && (entry.folder == nil || $0.folder == entry.folder) }) else { return false }
            saved.remove(at: index)
        }
        return saved.isEmpty
    }

    /// As a start would send them.
    @MainActor
    private static func commands(of project: Project, in runFolder: String) -> [(command: String, folder: String)] {
        project.startupCommands.map { saved in
            (command: StartupCommandDelivery.lines(from: saved.command).joined(separator: "\n"),
             folder: folder(ProjectRunDefinition.folder(project.layout.panes[saved.paneIndex].tabs[saved.tabIndex].workingDirectory), in: runFolder))
        }.filter { !$0.command.isEmpty }
    }

    /// A folder that the server doesn't name is said to be unknown: the Project's can be the wrong one.
    @MainActor
    func rows(server: String) -> [ProjectStartupCommandRow] {
        entries.enumerated().filter { Self.canShow($0.element.command) }.map { index, entry in
            let folder = entry.folder.map { "\(server):\(VisibleFolder.text($0))" }
                ?? String(localized: "\(server) doesn't say in which folder it runs.", comment: "In place of the folder of a Tab's startup command, before that runs again; the argument is a server's name")
            return ProjectStartupCommandRow(paneIndex: 0, tabIndex: index, label: entry.name, folder: folder, command: entry.command)
        }
    }

    /// As Belfry puts a Tab's folder together.
    private static func folder(_ relative: String?, in root: String) -> String {
        relative.map { root.hasSuffix("/") ? root + $0 : "\(root)/\($0)" } ?? root
    }

    /// Whether the sheet shows this text as it is.
    static func canShow(_ command: String) -> Bool {
        var previous: Unicode.Scalar?
        for scalar in command.unicodeScalars {
            if ![" ", "\n", "\t"].contains(scalar), VisibleFolder.isUnseen(scalar, after: previous) { return false }
            previous = scalar
        }
        return true
    }
}
