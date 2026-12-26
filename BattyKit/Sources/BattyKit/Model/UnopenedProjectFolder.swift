// UnopenedProjectFolder.swift

import Foundation

/// A folder that a Project names for a Tab and that the Tab isn't in,
/// because it couldn't be used when the Project opened.
nonisolated struct UnopenedProjectFolder: Codable, Equatable, Sendable {
    enum Problem: Codable, Equatable, Sendable {
        case missing
        case notAFolder
        case outsideRoot
        /// Its disk didn't say whether it is there.
        case noAnswer
        /// There when the Project opened, but the shell reported this folder
        /// instead: it was refused, or its configuration moves on.
        case shellElsewhere(String)
        /// The shell reported this path, and the disk didn't say whether it
        /// is the same folder.
        case unconfirmed(String)
    }

    /// The Project's root folder as it was opened.
    var root: String
    /// As saved in the Project.
    var relative: String
    var problem: Problem
    /// Where the Tab opened. While it is still there, `relative` is its folder
    /// when the Session is saved. Nil when Batty didn't put it elsewhere.
    var openedAt: String?

    /// The folder it was meant to have, or nil when that was never a folder of
    /// the Project.
    @MainActor var path: String? { problem == .outsideRoot ? nil : Project(name: "", rootPath: root).resolvedPath(relative) }

    /// The folder's name in a sentence; the root itself goes by its own name.
    @MainActor var displayName: String {
        let isRoot = problem != .outsideRoot && Project.standardizedRoot("/" + relative) == "/"
        return VisibleFolder.text(isRoot ? (root as NSString).lastPathComponent : relative)
    }

    /// Completes "Startup command not run — …".
    @MainActor var reason: String {
        switch problem {
        case .missing: "this Tab\u{2019}s folder, \(displayName), doesn\u{2019}t exist"
        case .notAFolder: "this Tab\u{2019}s folder, \(displayName), isn\u{2019}t a folder"
        case .outsideRoot: "this Tab\u{2019}s folder, \(displayName), is outside the Project\u{2019}s folder"
        case .noAnswer: "this Tab\u{2019}s folder, \(displayName), didn\u{2019}t answer"
        case .shellElsewhere(let path): "the shell wasn\u{2019}t in this Tab\u{2019}s folder, \(displayName), but in \(Self.shown(path))"
        case .unconfirmed(let path): "Batty couldn\u{2019}t tell whether the shell was in this Tab\u{2019}s folder, \(displayName). It was in \(Self.shown(path))"
        }
    }

    @MainActor private static func shown(_ path: String) -> String {
        VisibleFolder.text(ProjectPickerModel.abbreviate(path: path, homeDirectory: NSHomeDirectory()))
    }
}

/// An approved Project startup command that wasn't typed.
public struct StartupCommandNotRun: Equatable, Sendable {
    /// The text the Tab would have typed.
    public let command: String
    let reason: Reason

    enum Reason: Equatable, Sendable {
        /// The Tab isn't in the folder the command was approved for.
        case folder(UnopenedProjectFolder)
        /// A server's terminal that may be new or may already run a program.
        case uncertainTerminal
    }

    var folder: UnopenedProjectFolder? {
        if case .folder(let folder) = reason { folder } else { nil }
    }

    var help: String {
        let why = switch reason {
        case .folder(let folder): folder.reason
        case .uncertainTerminal: "Batty couldn\u{2019}t tell whether this terminal is new. Check it, then run the command yourself."
        }
        return "Startup command not run \u{2014} \(why)"
    }
}

/// The folder a Project's Tab was opened with on this Mac.
struct ProjectStartFolder: Equatable, Sendable {
    var root: String
    var relative: String
    var path: String
}

/// A folder made safe to show where the user decides or learns about a
/// command. A folder is used as it is saved, so what can't be seen in it is
/// spelled out rather than dropped: without it, two folders could look alike.
enum VisibleFolder {
    static func text(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: false).map(part).joined(separator: "/")
    }

    private static func part(_ part: Substring) -> String {
        let scalars = Array(part.unicodeScalars)
        let inner = scalars.firstIndex { $0 != " " }.flatMap { first in
            scalars.lastIndex { $0 != " " }.map { first...$0 }
        }
        var result = ""
        for (index, scalar) in scalars.enumerated() {
            if scalar == " " ? inner?.contains(index) != true : isUnseen(scalar, after: index > 0 ? scalars[index - 1] : nil) {
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    nonisolated static func isUnseen(_ scalar: Unicode.Scalar, after previous: Unicode.Scalar?) -> Bool {
        // Chooses the emoji form of the symbol before it.
        if scalar.value == 0xFE0F, let previous, previous.value > 0xFF, previous.properties.isEmoji { return false }
        return switch scalar.properties.generalCategory {
        case .control, .format, .privateUse, .surrogate, .unassigned, .lineSeparator, .paragraphSeparator, .spaceSeparator:
            true
        default:
            // Fillers and selectors in other categories, and the blank Braille pattern.
            scalar.properties.isDefaultIgnorableCodePoint || scalar.value == 0x2800
        }
    }
}
