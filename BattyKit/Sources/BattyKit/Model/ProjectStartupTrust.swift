// ProjectStartupTrust.swift

import CryptoKit
import Foundation

/// One entry of the trust sheet: where a command lives, the folder it runs
/// in and what it says.
public struct ProjectStartupCommandRow: Sendable, Hashable, Identifiable {
    public var paneIndex: Int
    public var tabIndex: Int
    public var label: String
    /// The whole path, safe to show. On a server it starts with the server's name.
    public var folder: String
    public var command: String

    public var id: String { "\(paneIndex).\(tabIndex)" }
}

public enum ProjectStartupDecision: Sendable, Equatable {
    case skip
    case runWithoutPrompt
    case prompt
}

public enum ProjectStartupChoice: Sendable, Equatable {
    case openWithoutRunning
    case run(rememberApproval: Bool)
}

/// Where a Project's startup commands run, as far as their approval goes.
public enum ProjectStartupPlace: Sendable, Equatable {
    /// Where the user opens it: this Mac, or the host they chose.
    case asNamed
    /// In this folder on this Mac, though the user chose a host.
    case here(root: String)
}

/// An approval to remember, for one computer. None ever counts for another.
public enum ProjectStartupApproval: Sendable, Equatable {
    case thisMac(String)
    case host(pin: String, String)
}

public struct ProjectStartupOutcome: Sendable, Equatable {
    public var runCommands: Bool
    public var approval: ProjectStartupApproval?
}

/// The decision logic behind the startup-command trust sheet. Pure: nothing
/// here touches the store, a window or a terminal.
public enum ProjectStartupTrust {
    /// `ignoringApproval` is for a separate copy of a Project that already
    /// runs: it asks again about commands that are approved.
    public static func decide(
        _ project: Project, place: ProjectStartupPlace = .asNamed, ignoringApproval: Bool = false
    ) -> ProjectStartupDecision {
        guard project.runStartupCommandsOnOpen, !project.startupCommands.isEmpty else {
            return .skip
        }
        let isApproved = switch place {
        case .asNamed: approvedHash(of: project) == project.startupCommandsHash
        case .here: false
        }
        return isApproved && !ignoringApproval ? .runWithoutPrompt : .prompt
    }

    /// What the user approved on the computer `project` opens on.
    private static func approvedHash(of project: Project) -> String? {
        guard project.opensRemotely, let remote = project.remote else { return project.approvedCommandsHash }
        return project.hosts[remote.serverKeyHash]?.approvedHash
    }

    /// `canRemember` is false for a separate copy, which always asks.
    public static func outcome(
        for choice: ProjectStartupChoice, project: Project, place: ProjectStartupPlace = .asNamed, canRemember: Bool = true
    ) -> ProjectStartupOutcome {
        switch choice {
        case .openWithoutRunning:
            return ProjectStartupOutcome(runCommands: false, approval: nil)
        case .run(let remember):
            guard remember, canRemember else { return ProjectStartupOutcome(runCommands: true, approval: nil) }
            let approval: ProjectStartupApproval? = switch place {
            case .asNamed:
                if project.opensRemotely, let remote = project.remote {
                    .host(pin: remote.serverKeyHash, project.startupCommandsHash)
                } else {
                    .thisMac(project.startupCommandsHash)
                }
            case .here: nil
            }
            return ProjectStartupOutcome(runCommands: true, approval: approval)
        }
    }

    /// Whether Start My Own types a Project slot's startup command: only
    /// when an open would type it now without asking, either because its
    /// approval is remembered or because this Session's open ran this same
    /// command set on the server. The new terminal runs on the Tab's server,
    /// so that has to be the one the Project names. Never asks.
    /// `hashRunThisOpen` is nil when that open ran the commands on this Mac.
    public static func runsOnStartMyOwn(_ project: Project, onServer pin: String, hashRunThisOpen: String?) -> Bool {
        guard project.opensRemotely, project.remote?.serverKeyHash == pin else { return false }
        return switch decide(project) {
        case .skip: false
        case .runWithoutPrompt: true
        case .prompt: hashRunThisOpen == project.startupCommandsHash
        }
    }

    /// Whatever the approval covers shows in a row. `target` is where the
    /// Project opens; nil is its folder on this Mac. Doesn't look
    /// at the disk itself.
    static func rows(for project: Project, target: ProjectOpenTarget? = nil, homeDirectory: String = NSHomeDirectory()) -> [ProjectStartupCommandRow] {
        project.startupCommands.map { entry in
            let tab = project.layout.panes[entry.paneIndex].tabs[entry.tabIndex]
            let title = StartupCommandDelivery.lines(from: tab.title ?? "").joined(separator: " ").trimmingCharacters(in: .whitespaces)
            let label = title.isEmpty ? "Tab \(entry.tabIndex + 1)" : title
            return ProjectStartupCommandRow(
                paneIndex: entry.paneIndex,
                tabIndex: entry.tabIndex,
                label: "Pane \(entry.paneIndex + 1) \u{00B7} \(label)",
                folder: VisibleFolder.text(folder(tab.workingDirectory, of: project, target: target, homeDirectory: homeDirectory)),
                command: StartupCommandDelivery.lines(from: entry.command).joined(separator: "\n")
            )
        }
    }

    /// The folder the Tab is opened with. On a server `~` is the server's
    /// home and stays as typed. A folder that leaves the root on this Mac is
    /// shown as saved; its command doesn't run.
    private static func folder(_ relative: String, of project: Project, target: ProjectOpenTarget?, homeDirectory: String) -> String {
        var rooted = project
        switch target {
        case .remote(let server, let root, _):
            return "\(server.name):\(project.remote?.directory(relative) ?? root)"
        case .thisMac(let root):
            rooted.rootPath = root
        case nil:
            break
        }
        return rooted.resolvedPath(relative).map { ProjectPickerModel.abbreviate(path: $0, homeDirectory: homeDirectory) } ?? relative
    }
}

extension Project {
    /// SHA-256, as lowercase hex, over the ordered (Pane index, Tab index,
    /// working directory, command) of every non-blank startup command, then,
    /// for a Project with a remote, its server pin, remote folder and where
    /// it opens, so approving on one server doesn't approve another. A
    /// Tab's title is deliberately not part of it. `hashValue` is seeded per
    /// process, so the digest has to be computed over an explicit encoding.
    public var startupCommandsHash: String {
        var bytes = Data()
        func append(_ field: String) { Self.append(field, to: &bytes) }
        append(Project.standardizedRoot(storedRootPath))
        bytes.append(0x1E)
        for entry in startupCommands {
            let directory = layout.panes[entry.paneIndex].tabs[entry.tabIndex].workingDirectory
            for field in ["\(entry.paneIndex)", "\(entry.tabIndex)", directory, entry.command] {
                append(field)
            }
            bytes.append(0x1E)
        }
        if let remote {
            bytes.append(0x1D)
            append(remote.serverKeyHash)
            append(remote.rootPath)
            append(opensOn.rawValue)
        }
        return Self.hexDigest(of: bytes)
    }

    /// What Batty 1.6.10 and older stored for a Project of a server that
    /// opened in `root` on this Mac instead.
    func startupCommandsHash(here root: String) -> String {
        var bytes = Data()
        for field in ["batty.startup.here.1", startupCommandsHash, root] { Self.append(field, to: &bytes) }
        return Self.hexDigest(of: bytes)
    }

    private static func append(_ field: String, to bytes: inout Data) {
        bytes.append(contentsOf: Array(String(field.utf8.count).utf8))
        bytes.append(0x3A)
        bytes.append(contentsOf: Array(field.utf8))
        bytes.append(0x1F)
    }

    private static func hexDigest(of bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
