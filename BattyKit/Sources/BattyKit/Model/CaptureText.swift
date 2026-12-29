// CaptureText.swift

import Foundation

/// What isn't certain of a captured Session's folders. No folder is kept.
struct CaptureOrigins: Equatable {
    enum Place: Equatable {
        case thisMac
        case server(pin: String, name: String)

        init(_ server: RemoteServerRef?) {
            self = server.map { .server(pin: $0.pin, name: $0.name) } ?? .thisMac
        }
    }

    /// The noted server Tabs whose folder wasn't known.
    var unknownFolders: Set<ProjectEditorField> = []
    /// The noted ones on this Mac whose disk didn't answer. Their notes stay
    /// as they are.
    var unanswered: Set<ProjectEditorField> = []
}

/// What the Project Editor and `batty project create` and `edit` say about a
/// captured Session. No text has a folder in it: a program on a server may
/// get to see them.
enum CaptureText {
    /// A Tab saved as `.` because its folder couldn't be kept.
    static var resetTab: String {
        String(
            localized: "This Tab was working outside the root folder, so it is set to the root. Choose a folder inside the root to change it.",
            comment: "Project Editor: a captured Tab whose folder is outside the Project root")
    }

    /// The same for a Git Status Pane.
    static var resetView: String {
        String(
            localized: "This view was showing a repository outside the root folder, so it is set to the root. Choose a folder inside the root to change it.",
            comment: "Project Editor: a captured Git Status folder outside the Project root")
    }

    /// A Tab whose folder couldn't be compared with the Project's.
    static func unansweredTab(keepsSaved: Bool) -> String {
        keepsSaved
            ? String(localized: "Batty couldn't check this folder, because its disk isn't answering. The Tab keeps its saved folder.", comment: "Project Editor: a captured Tab whose folder is on a disk or server that doesn't answer, in Update Project")
            : String(localized: "Batty couldn't check this folder, because its disk isn't answering. The Tab is saved in the Project's root folder.", comment: "Project Editor: a captured Tab whose folder is on a disk or server that doesn't answer")
    }

    /// The same for a Git Status Pane.
    static func unansweredView(keepsSaved: Bool) -> String {
        keepsSaved
            ? String(localized: "Batty couldn't check this folder, because its disk isn't answering. The view keeps its saved folder.", comment: "Project Editor: a captured Git Status folder on a disk or server that doesn't answer, in Update Project")
            : String(localized: "Batty couldn't check this folder, because its disk isn't answering. The view is saved with the Project's root folder.", comment: "Project Editor: a captured Git Status folder on a disk or server that doesn't answer")
    }

    static func unanswered(_ field: ProjectEditorField, keepsSaved: Bool) -> String {
        if case .repository = field { unansweredView(keepsSaved: keepsSaved) } else { unansweredTab(keepsSaved: keepsSaved) }
    }
}
