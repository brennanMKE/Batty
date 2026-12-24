// GitStatusRemoteText.swift

import BelfryProtocol
import Foundation

/// What a Git Status Pane that reads a server says about it.
public nonisolated enum GitStatusRemoteText {
    /// `path` is the folder as typed, never resolved on this Mac.
    public static func folderMissing(path: String, server: String) -> String {
        String(localized: "\(path) doesn't exist on \(server).",
               comment: "Git Status on a server: the folder doesn't exist there; the path as typed")
    }

    /// A Project that opens on a server, opened on a Mac without its folder.
    /// `Project.noLocalFolderPath` stands for no folder and is never shown.
    public static func neededOnThisMac(path: String) -> String {
        if path == Project.noLocalFolderPath {
            return String(localized: "This Project has no folder on this Mac.",
                          comment: "Git Status in a Project that opens on a server and names no folder on this Mac")
        }
        return String(localized: "This needs \(path) on this Mac.",
               comment: "Git Status in a Project that opens on a server: the Project's folder isn't on this Mac; the path abbreviated with ~")
    }

    public static func awaitingFolder(server: String) -> String {
        String(localized: "Waiting for this Tab's folder on \(server). Choose a folder to open one now.",
               comment: "Git Status on a server: split from a remote Tab that hasn't reported its folder yet")
    }

    public static func protectedWarning(server: String) -> String {
        String(localized: "macOS will ask for permission on \(server)'s screen.",
               comment: "Git Status on a server: warning before reading a folder macOS guards there")
    }

    public static func scanFailure(_ failure: GitScanFailure?, server: String) -> String {
        guard let failure else {
            return String(localized: "git failed on \(server).", comment: "Git Status on a server: git failed, no reason given")
        }
        switch failure.code {
        case .gitUnavailable:
            return String(localized: "git isn't installed on \(server). On a Mac, install the Command Line Tools.",
                          comment: "Git Status on a server: the server has no git")
        case .needsPermissionOnServer:
            return RemoteViewStatusText.needsPermission(server: server)
        case .timedOut:
            return String(localized: "git took longer than 10 seconds on \(server). Git Status updates when a scan finishes.",
                          comment: "Git Status on a server: a scan timed out")
        case .outputTooLarge:
            return String(localized: "The repository on \(server) has too many changes to list.",
                          comment: "Git Status on a server: git status printed too much")
        case .failed:
            if let message = failure.message, !message.isEmpty {
                return String(localized: "git failed on \(server): \(message)",
                              comment: "Git Status on a server: git failed; git's first error line")
            }
            return String(localized: "git failed on \(server).", comment: "Git Status on a server: git failed, no reason given")
        default:
            return String(localized: "git failed on \(server) (\(failure.code.rawValue)).",
                          comment: "Git Status on a server: a scan failure this Batty doesn't know; its code")
        }
    }

    public static func diffTimedOut(server: String) -> String {
        String(localized: "git took longer than 10 seconds on \(server). If macOS is asking for permission on \(server)'s screen, answer it there.",
               comment: "Git Status on a server: a diff timed out")
    }

    public static func diffGone(server: String) -> String {
        String(localized: "This file is no longer in the repository on \(server).",
               comment: "Git Status on a server: the file's diff is gone")
    }

    public static var diffUnreadableName: String {
        String(localized: "This file's name isn't valid text, so Batty can't ask for its diff.",
               comment: "Git Status on a server: a file name with bytes that aren't UTF-8")
    }

    public static var binaryDiff: String {
        String(localized: "Binary file; no diff to show.", comment: "Git Status diff peek: the file is binary")
    }

    public static var gitNotInstalled: String {
        String(localized: "git isn't installed on this Mac. To install it, run this in a terminal, then choose Try Again:\n\nxcode-select --install",
               comment: "Git Status on this Mac: no git, or macOS's own git without the developer tools it needs; the last line is a command")
    }

    /// A diff of this Mac's own folder; the figure is `GitService.scanTimeoutSeconds`.
    public static var localDiffTimedOut: String {
        let seconds = GitService.scanTimeoutSeconds
        return String(localized: "git took longer than \(seconds) seconds to show this diff.",
                      comment: "Git Status diff peek on this Mac: git was stopped after the number of seconds")
    }

    /// A diff of this Mac's own folder; the figure is `GitService.maxDiffBytes` in KB.
    public static var localTruncated: String {
        let kilobytes = GitService.maxDiffBytes >> 10
        return String(localized: "Showing the first \(kilobytes) KB of this diff.",
                      comment: "Git Status diff peek on this Mac: a long diff was cut short at the number of KB")
    }

    public static func serverTruncated(server: String) -> String {
        String(localized: "\(server) sent the first 256 KB of this diff.",
               comment: "Git Status diff peek: the server cut a long diff short")
    }
}
