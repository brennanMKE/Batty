// CaptureText.swift

import Foundation

/// Where each Tab and view of a captured Session was, by slot. Facts only:
/// what they mean for the Project is worked out when it is validated, since
/// the user can change where it opens after the capture. No folder is kept.
struct CaptureOrigins: Equatable {
    enum Place: Equatable {
        case thisMac
        case server(pin: String, name: String)

        init(_ server: RemoteServerRef?) {
            self = server.map { .server(pin: $0.pin, name: $0.name) } ?? .thisMac
        }

        init(_ remote: ProjectRemote?) {
            self = remote.map { .server(pin: $0.serverKeyHash, name: $0.serverName) } ?? .thisMac
        }

        /// The server's pin decides; its name can differ between captures.
        func isSameComputer(as other: Place) -> Bool {
            switch (self, other) {
            case (.thisMac, .thisMac): true
            case (.server(let pin, _), .server(let otherPin, _)): pin == otherPin
            default: false
            }
        }

        var displayName: String {
            switch self {
            case .thisMac: String(localized: "this Mac", comment: "Project Editor: this computer, inside a sentence")
            case .server(let pin, let name): name.isEmpty ? String(pin.prefix(8)) : name
            }
        }
    }

    /// Terminal Panes' Tabs, in order.
    var tabs: [Int: [Place]] = [:]
    /// The views that follow the Project's server: Git Status, Process
    /// Status, System Metrics and Logs.
    var views: [Int: Place] = [:]
    /// Where the Project was to open when the folders were measured.
    var measuredFor: ProjectRemote?
    /// The noted server Tabs whose folder wasn't known.
    var unknownFolders: Set<ProjectEditorField> = []
    /// The noted ones on this Mac whose disk didn't answer. Their notes stay
    /// as they are.
    var unanswered: Set<ProjectEditorField> = []

    /// `notes` with the texts for reset folders, and the line for what opens
    /// on another computer than it was on, as `project` is now. Each Tab and
    /// view is in one of them at most. `tabsOpen` and `viewsOpen` are nil when
    /// the computer isn't certain.
    func messages(for project: Project, notes: [ProjectEditorField: String], tabsOpen: Place?, viewsOpen: Place?) -> (notes: [ProjectEditorField: String], line: String?) {
        var notes = notes
        let isMeasured = project.opensRemotely && project.remote?.serverKeyHash == measuredFor?.serverKeyHash
            && project.remote?.rootPath == measuredFor?.rootPath
        var keptTabs: [Place] = []
        var keptViews: [Place] = []
        for (slot, places) in tabs.sorted(by: { $0.key < $1.key }) {
            for (index, place) in places.enumerated() {
                let field = ProjectEditorField.tabDirectory(slot: slot, tab: index)
                if notes[field] == nil {
                    keptTabs.append(place)
                } else if !unanswered.contains(field) {
                    notes[field] = CaptureText.resetTab(from: place, to: tabsOpen, isMeasured: isMeasured && !unknownFolders.contains(field))
                }
            }
        }
        for (slot, place) in views.sorted(by: { $0.key < $1.key }) {
            let field = ProjectEditorField.repository(slot: slot)
            if notes[field] == nil {
                keptViews.append(place)
            } else if !unanswered.contains(field) {
                notes[field] = CaptureText.resetView(from: place, to: viewsOpen, isMeasured: isMeasured, projectPin: project.remote?.serverKeyHash)
            }
        }
        return (notes, CaptureText.movedLine(tabs: keptTabs, tabsOpen: tabsOpen, views: keptViews, viewsOpen: viewsOpen))
    }
}

/// What the Project Editor and `batty project create` and `edit` say about a
/// captured Session. No text has a folder in it: a program on a server may
/// get to see them.
enum CaptureText {
    typealias Place = CaptureOrigins.Place

    /// A Tab saved as `.` because its folder couldn't be kept. `isMeasured`:
    /// its folder was known, and the Project still opens where it was
    /// measured for.
    static func resetTab(from origin: Place, to destination: Place?, isMeasured: Bool) -> String {
        switch (origin, destination) {
        case (.thisMac, .thisMac?):
            String(
                localized: "This Tab was working outside the root folder, so it is set to the root. Choose a folder inside the root to change it.",
                comment: "Project Editor: a captured Tab whose folder is outside the Project root")
        case (.thisMac, .server?):
            String(
                localized: "This Tab was on this Mac, outside the Project's folder, so it will open in the Project's folder on \(destination?.displayName ?? ""). To change it, enter a folder inside that folder.",
                comment: "Project Editor: a captured Tab of this Mac whose folder is outside the root, in a Project that opens on a server; the argument is the server's name")
        case (.thisMac, nil):
            String(
                localized: "This Tab was on this Mac, outside the Project's folder, so it is set to the Project's folder. Choose a folder inside the Project's folder to change it.",
                comment: "Project Editor: a captured Tab of this Mac whose folder is outside the root, in a Project whose server may be this Mac")
        case (.server, let destination) where isMeasured && destination != .thisMac:
            String(
                localized: "This Tab was working on another server or outside the Project's folder there, so it is set to that folder.",
                comment: "Project Editor: a captured remote Tab whose folder is outside the Project's remote folder")
        case (.server, _):
            String(
                localized: "This Tab was on a server. It is set to the Project's folder, and opens on this Mac when the Project does. Choose a folder inside the Project's folder to change it.",
                comment: "Project Editor: a captured remote Tab whose folder could not be kept")
        }
    }

    /// The same for a Git Status Pane. `projectPin` is the Project's server.
    static func resetView(from origin: Place, to destination: Place?, isMeasured: Bool, projectPin: String?) -> String {
        switch (origin, destination) {
        case (.thisMac, .thisMac?):
            String(
                localized: "This view was showing a repository outside the root folder, so it is set to the root. Choose a folder inside the root to change it.",
                comment: "Project Editor: a captured Git Status folder outside the Project root")
        case (.thisMac, .server?):
            String(
                localized: "This view was showing a repository on this Mac, outside the Project's folder, so it will read the Project's folder on \(destination?.displayName ?? ""). To change it, enter a folder inside that folder.",
                comment: "Project Editor: a captured Git Status folder of this Mac outside the root, in a Project that opens on a server; the argument is the server's name")
        case (.thisMac, nil):
            String(
                localized: "This view was showing a repository on this Mac, outside the Project's folder, so it is set to the Project's folder. Choose a folder inside the Project's folder to change it.",
                comment: "Project Editor: a captured Git Status folder of this Mac outside the root, in a Project whose server may be this Mac")
        case (.server(let pin, _), let destination) where isMeasured && destination != .thisMac:
            pin == projectPin
                ? String(
                    localized: "This view was showing a repository outside the Project's folder on the server, so it is set to that folder.",
                    comment: "Project Editor: a captured server Git Status folder outside the Project's remote folder")
                : String(
                    localized: "This view was showing a repository on another server or outside the Project's folder there, so it is set to that folder.",
                    comment: "Project Editor: a captured Git Status folder on a server the Project doesn't open on")
        case (.server, _):
            String(
                localized: "This view was showing a repository on a server. It is set to the Project's folder, and reads this Mac when the Project opens on this Mac. Choose a folder inside the Project's folder to change it.",
                comment: "Project Editor: a captured server Git Status folder that could not be kept")
        }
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

    /// How many of `tabs` and `views` open on another computer than the one
    /// they were on, or nil for none. One sentence, or one each when the two
    /// open on different computers.
    static func movedLine(tabs: [Place], tabsOpen: Place?, views: [Place], viewsOpen: Place?) -> String? {
        func moved(_ places: [Place], to destination: Place?) -> [Place] {
            guard let destination else { return [] }
            return places.filter { !$0.isSameComputer(as: destination) }
        }
        func sentence(_ tabs: [Place], _ views: [Place], to destination: Place?) -> String? {
            guard let destination, let first = (tabs + views).first else { return nil }
            let source = (tabs + views).allSatisfy(first.isSameComputer(as:))
                ? first.displayName
                : String(localized: "other computers", comment: "Project Editor: several computers, inside a sentence")
            let tabCount = tabs.count == 1
                ? String(localized: "1 Tab", comment: "Project Editor: a count inside a sentence")
                : String(localized: "\(tabs.count) Tabs", comment: "Project Editor: a count inside a sentence")
            let viewCount = views.count == 1
                ? String(localized: "1 view", comment: "Project Editor: a count inside a sentence")
                : String(localized: "\(views.count) views", comment: "Project Editor: a count inside a sentence")
            let what = if views.isEmpty {
                tabCount
            } else if tabs.isEmpty {
                viewCount
            } else {
                String(localized: "\(tabCount) and \(viewCount)", comment: "Project Editor: Tabs and views, inside a sentence")
            }
            return String(localized: "\(what) from \(source) will open on \(destination.displayName).", comment: "Project Editor: captured Tabs and views that open on another computer; the arguments are a count such as 2 Tabs and 1 view, and the computers' names")
        }
        let movedTabs = moved(tabs, to: tabsOpen)
        let movedViews = moved(views, to: viewsOpen)
        if tabsOpen == viewsOpen { return sentence(movedTabs, movedViews, to: tabsOpen) }
        let sentences = [sentence(movedTabs, [], to: tabsOpen), sentence([], movedViews, to: viewsOpen)].compactMap { $0 }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }
}
