// ProjectEditorViewModel.swift

import BattyXPCCore
import Foundation
import Observation
import os
import SwiftUI

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProjectEditorViewModel")

/// Where a validation problem is shown, so the view can mark the field.
enum ProjectEditorField: Hashable {
    case name
    case root
    case repository(slot: Int)
    case logPredicate(slot: Int)
    case tabDirectory(slot: Int, tab: Int)
    case tabCommand(slot: Int, tab: Int)
    case background
    case tabBackground(slot: Int, tab: Int)
    case paneBackground(slot: Int)
    case theme
    case remoteServer
    case remoteFolder
    case opensOn
    case startupCommands
}

enum ProjectReviewEnd {
    case saved(Project)
    /// The draft left the editor, or was never shown, without a save.
    case closed
}

/// Tells the feature that handed in a draft how the user ended it, once.
@MainActor
final class ProjectReview: Equatable {
    private var onEnd: (@MainActor (ProjectReviewEnd) -> Void)?

    init(onEnd: @escaping @MainActor (ProjectReviewEnd) -> Void) {
        self.onEnd = onEnd
    }

    func end(_ end: ProjectReviewEnd) {
        let onEnd = onEnd
        self.onEnd = nil
        onEnd?(end)
    }

    nonisolated static func == (lhs: ProjectReview, rhs: ProjectReview) -> Bool { lhs === rhs }
}

/// A move away from the current draft that the unsaved-changes question
/// guards.
enum ProjectEditorNavigation: Equatable {
    case select(UUID)
    case newProject
    case newDraft(ProjectDraft, review: ProjectReview? = nil)
    case closeWindow
    /// The app is quitting. Perform replies to the pending quit request.
    case terminate

    fileprivate var review: ProjectReview? {
        if case .newDraft(_, let review) = self { review } else { nil }
    }
}

enum ProjectEditorPlaceholder: Equatable {
    case unreadable(String)
    case noProjects
    case browse
}

enum ProjectEditorUnsavedChoice: Sendable {
    case save, discard, cancel
}

/// The question Save asks when the draft and the stored Project changed the
/// same thing differently.
struct ProjectEditorConflict: Equatable {
    /// The stored Project the question is about.
    var saved: Project
    var groups: Set<ProjectRebaseGroup>
    /// Stored startup commands that no Tab of the draft has.
    var lostCommands: [String]
    /// What goes on after Keep Mine.
    var navigation: ProjectEditorNavigation?
    var source = Source.edits
    /// Panes and Tabs of the stored Project that Keep Mine would remove. Only
    /// for an Update whose layout is in conflict.
    var layoutLoss = ProjectLayoutLoss()

    /// What the stored Project is in conflict with.
    enum Source: Equatable {
        /// What the user changed in the editor.
        case edits
        /// An Update from a Session that is older than the stored Project.
        case olderSession
        /// An Update from a Session that Batty can't compare with it.
        case unknownSession
        /// An Update from a Session that lacks Tabs held back at launch.
        case tabsNotReopened
        /// An Update from a Session that lacks Tabs with nothing to reopen.
        case tabsNotSaved
        /// An Update from a Session on a running Project whose Panes or Tabs
        /// were changed before the attach, or on another Mac.
        case rearranged
    }

    var projectName: String { saved.name }

    /// Whether an answer to `other` answers this too: the same parts, with the
    /// same saved values.
    func isSameQuestion(as other: ProjectEditorConflict) -> Bool {
        groups == other.groups && lostCommands == other.lostCommands && layoutLoss == other.layoutLoss
            && !saved.taking(groups, from: other.saved).isDifferent(from: saved)
    }
}

enum ProjectEditorConflictChoice: Sendable {
    case keepMine, useSaved, cancel
}

/// The line above the header, only while an edited draft and the stored
/// Project went apart.
enum ProjectEditorNotice: Equatable {
    /// Changes from elsewhere are shown together with the user's.
    case changed
    case conflict(Set<ProjectRebaseGroup>)
    case deleted
    /// An Update from a Session that is older than the stored Project: the
    /// newer changes are kept together with the Session's.
    case changedSinceOpened
    case conflictSinceOpened(Set<ProjectRebaseGroup>)
    /// Nothing says whether the Session or the stored Project is newer.
    case unknownSession
    /// The Session lacks Tabs that were held back when Batty started.
    case tabsNotReopened
    /// The Session lacks Tabs that had nothing to reopen when Batty quit.
    case tabsNotSaved
    /// The running Project's Panes or Tabs were changed before the Session was
    /// attached to it, or on another Mac.
    case rearranged
}

/// What a folder panel was opened for. The Tabs can change places while it is
/// up, so it holds no index of a Tab.
struct ProjectEditorFolderTarget {
    fileprivate enum Place {
        case tab(UUID)
        /// A Pane has no identity. Its slot counts only while the arrangement
        /// (`takenArrangements`) is the same.
        case repository(slot: Int, arrangement: Int)
    }

    fileprivate let draftID: UUID
    fileprivate let identityResets: Int
    fileprivate let place: Place
}

enum ProjectCopyOutcome: Equatable {
    case applied
    /// The draft has Tabs, commands or views that the copy would replace.
    case needsConfirmation
    case noSession
    /// A folder is being looked up; the copy follows, or one is on its way.
    case waiting
}

enum ProjectPresetChange: Equatable {
    case applied
    /// Slots (zero-based) that carry configuration and would be dropped.
    case needsConfirmation(droppedSlots: [Int])
}

struct ProjectEditorValidation {
    var errors: [ProjectEditorField: String] = [:]
    var warnings: [ProjectEditorField: String] = [:]
    var isValid: Bool { errors.isEmpty }
}

struct ProjectEditorListEntry: Identifiable, Equatable {
    let id: UUID
    let name: String
    let path: String
    let color: SessionColor
    let symbol: ProjectSymbol
    let isUnsavedNew: Bool
    var isShared = false
    var customColorHex: String? = nil
    var customSymbolName: String? = nil

    var drawnColor: Color { ProjectAppearance.color(palette: color, customHex: customColorHex) }
    var systemName: String { ProjectAppearance.systemName(symbol: symbol, customName: customSymbolName) }
}

struct ProjectEditorTabSummary: Equatable {
    let title: String
    let line: String
}

/// The Project Editor's behavior, apart from any view: the draft, its
/// validation, and the only paths that write `ProjectStore`. Edits touch
/// only the draft; `save()` (a button action) writes the store. Nothing here runs from `body`.
@MainActor
@Observable
final class ProjectEditorViewModel {
    static let untitledName = "Untitled Project"

    let store: ProjectStore
    /// Which Pane kinds a slot may hold (`PaneContentKind.projectSlotKinds(flags:)`).
    @ObservationIgnored let featureFlags: FeatureFlags

    @ObservationIgnored private let folders: LocalFolders
    @ObservationIgnored private let defaultRoot: @MainActor () -> String?
    /// Tests substitute the suggested name; nil asks the folder.
    @ObservationIgnored private let suggestName: (@MainActor (String) -> String?)?
    /// Open: starts the open of a stored Project; the editor stays open.
    @ObservationIgnored var openProject: @MainActor (UUID) -> Void
    /// Open on Server for a stored Project; nil while that isn't offered.
    @ObservationIgnored var openOnServer: (@MainActor (UUID) -> Void)?
    /// The Remote Terminals gate with a paired server: Open on Server is offered.
    @ObservationIgnored var onServerOffered: @MainActor () -> Bool = { false }
    /// A Session for the given draft with what the disk said so far: the one
    /// with the id, else the content window's selected one. Nil without one.
    typealias CopySession = @MainActor (ProjectDraft, FolderLinks, UUID?) -> SessionCopy?
    /// Called only from a button action, and again when its folders answered.
    @ObservationIgnored private let copySession: CopySession
    /// Copy from current Session waits for a folder.
    @ObservationIgnored private(set) var copyTask: Task<Void, Never>?
    private(set) var isCopyingSession = false
    /// The running question about the links of captured folders, after another
    /// root was typed or chosen.
    @ObservationIgnored private(set) var linkCheck: Task<Void, Never>?
    @ObservationIgnored private var askedLinks = FolderQuestions()
    /// What a captured draft's folders on this Mac are measured from
    /// (`AppStateStore.localRoots(for:)`).
    @ObservationIgnored var capturedRoots: @MainActor (ProjectDraft) -> [String]? = { _ in nil }
    /// Closes the editor window without asking.
    @ObservationIgnored var closeWindow: @MainActor () -> Void
    /// Called with the Project as stored before the save (nil for a new one)
    /// and as stored after it, after every `save()` that wrote, so open
    /// Sessions can follow the changed fields. Runs from the save action.
    @ObservationIgnored var projectSaved: @MainActor (_ previous: Project?, _ saved: Project) -> Void = { _, _ in }
    /// Called instead of `projectSaved` when the saved draft was captured from a
    /// Session, so that Session becomes a Session of the Project. Runs from the save action.
    @ObservationIgnored var sessionSourceSaved: @MainActor (_ source: ProjectSessionSource, _ previous: Project?, _ saved: Project) -> Void = { _, _, _ in }
    /// Called instead of `projectSaved` when the draft took the stored
    /// arrangement over that of the Session it was captured from: what that
    /// Session showed is saved, but its Tabs aren't the Project's. Runs from
    /// the save action.
    @ObservationIgnored var mergedSourceSaved: @MainActor (_ source: ProjectSessionSource, _ previous: Project?, _ saved: Project) -> Void = { _, _, _ in }
    /// Brings the editor window front so a quit question is visible. False
    /// when the window cannot show one, for example because a sheet is
    /// already up on it.
    @ObservationIgnored var presentForQuit: @MainActor () -> Bool = { true }
    /// Shows the question and answers it with `resolveConflict(_:for:)`, also
    /// after this returns. For a quit it must always answer, unless
    /// `dismissConflict` came first. Called from the action that led to it.
    @ObservationIgnored var presentConflict: @MainActor (ProjectEditorConflict) -> Void = { _ in }
    /// Takes the question off the screen, unanswered.
    @ObservationIgnored var dismissConflict: @MainActor () -> Void = {}
    @ObservationIgnored private var quitReply: (@MainActor (Bool) -> Void)?
    /// `ProjectEditorWindowController` always passes one. Nil hides the
    /// Background row, and nothing here reads an image.
    @ObservationIgnored let backgrounds: ProjectBackgroundLibrary?
    /// What the Background sheet's picker shows. Passed with `backgrounds`.
    @ObservationIgnored let imageLibrary: BackgroundImagesModel?
    @ObservationIgnored private let appWideBackground: @MainActor () -> TerminalBackgroundSettings
    @ObservationIgnored private let sharedImagesMessage: @MainActor () -> String?
    /// False where nothing can fetch a waiting image: a routine Beta build reads
    /// the same `projects.json` as a signed one, and has no transport.
    @ObservationIgnored private let sharedImagesAvailable: Bool
    /// Names a Tab's image for another Mac. Nil names every image by digest.
    @ObservationIgnored let tabImageIdentity: TabImageIdentity?
    /// A stored Project was loaded for editing: the user action that may fetch
    /// its Tabs' images.
    @ObservationIgnored var projectLoaded: @MainActor (Project) -> Void
    /// The paired Belfry servers, for the Server popup.
    @ObservationIgnored private let remoteServers: @MainActor () -> [RemoteServerRef]
    /// The Remote Terminals gate: the flag and the user's opt-in.
    @ObservationIgnored private let remoteGateOpen: @MainActor () -> Bool
    /// Whether views read the server a Project opens on (`AppStateStore.projectViewsReadServers`).
    @ObservationIgnored private let viewsReadServers: @MainActor () -> Bool
    /// Whether the server with this pin is certainly not this Mac (`AppStateStore.isAnotherServer(pin:)`).
    @ObservationIgnored private let isAnotherServer: @MainActor (String) -> Bool
    /// Folders used recently on a server (by pin), newest first.
    @ObservationIgnored private let recentRemoteFolders: @MainActor (String) -> [String]

    private(set) var draft: ProjectDraft? {
        didSet { draftChanged() }
    }
    /// The last answer for the folder each field of the draft names. Stored
    /// because `validate()` runs from `body`, which must not look at a disk.
    /// A field without an answer counts as present, and one whose path changed
    /// keeps its old answer until the new one is there, so no warning blinks.
    /// Written only when all have answered or the wait is over.
    private(set) var folderPresence: [ProjectEditorField: FolderPresence] = [:]
    /// The running question about the draft's folders. A newer one, another
    /// Project and closing the editor cancel it, which drops its answer.
    @ObservationIgnored private(set) var folderCheck: Task<Void, Never>?
    @ObservationIgnored private var askedFolders: [ProjectEditorField: String] = [:]
    /// The folders `folderPresence` is about, which after an edit differ from
    /// the ones the draft names until the new answers are there.
    @ObservationIgnored private var answeredFolders: [ProjectEditorField: String] = [:]
    @ObservationIgnored private var askedDraftID: UUID?
    @ObservationIgnored private(set) var folderChoice: Task<Void, Never>?
    /// The running question for a name for the draft's root.
    @ObservationIgnored private(set) var nameCheck: Task<Void, Never>?
    /// The draft as it was loaded, for the dirty check. `draft.base` is what
    /// it was made from; for an Update those differ.
    private var baseline: Project?
    /// What the draft and the stored Project both changed, differently, since
    /// the draft loaded. The draft's value is kept. An entry stays when the
    /// user settles it by editing; `openConflicts` leaves it out.
    private(set) var conflicts: Set<ProjectRebaseGroup> = []
    private(set) var pendingConflict: ProjectEditorConflict?
    /// The stored Project changed while this edited draft was open, and the
    /// draft shows some of it.
    private var showsStoredChanges = false
    /// Change when the draft takes a stored background, Theme or arrangement,
    /// so an open sheet starts over from it and its Cancel can't put the old
    /// value back.
    private(set) var takenBackgrounds = 0
    private(set) var takenThemes = 0
    private(set) var takenArrangements = 0
    /// This model is writing the store, and loads what it wrote itself.
    @ObservationIgnored private var isWritingStore = false
    private(set) var selectedSlot = 0
    private(set) var saveError: String?
    private(set) var pendingNavigation: ProjectEditorNavigation?
    private(set) var pendingDeletion: UUID?
    /// Stored because `validate()` runs from `body`, which must not read files.
    /// Changes only when a Project loads or the draft's image path changes.
    private(set) var backgroundImageState: BackgroundImageState = .none
    /// Each Tab image's state, keyed by path, for the same reason as
    /// `backgroundImageState`.
    private(set) var tabImageStates: [String: BackgroundImageState] = [:]

    /// Panes the draft moved away from, per slot and kind, so Terminal to
    /// Git Status and back keeps the Tabs until Save. A preset change drops
    /// the entries of slots that no longer exist; `applyLayout`, loading a
    /// Project and Save clear it.
    @ObservationIgnored private var stash: [Int: [PaneContentKind: ProjectPane]] = [:]
    /// The captured folders of the Panes in `stash`.
    @ObservationIgnored private var stashedFolders: [Int: [PaneContentKind: CapturedFolders.Taken]] = [:]
    /// Stable identities for the Tabs of each slot, parallel to the draft's
    /// Tabs, so the inspector's rows keep their focus when an earlier Tab is
    /// removed. Missing entries fall back to a deterministic identity.
    @ObservationIgnored private var tabIdentities: [Int: [UUID]] = [:]
    /// From then on a deterministic identity may name another Tab.
    @ObservationIgnored private var tabIdentityResets = 0
    /// A draft handed in by another feature (Save as Project) is not in the
    /// store, so closing or switching away from it asks first even before it
    /// is edited.
    private var isHandedInDraft = false
    /// The loaded draft's. A waiting draft's is in `pendingNavigation`.
    @ObservationIgnored private var review: ProjectReview?
    @ObservationIgnored private var nameIsAutoSuggested = false

    /// `captureSession` stands in for `copySession`, with nothing to fill in.
    init(
        store: ProjectStore,
        initialSelection: UUID? = nil,
        folders: LocalFolders = LocalFolders(),
        defaultRoot: @escaping @MainActor () -> String? = { nil },
        suggestName: (@MainActor (String) -> String?)? = nil,
        openProject: @escaping @MainActor (UUID) -> Void = { _ in },
        captureSession: @escaping @MainActor (String?) -> SessionProjectCapture? = { _ in nil },
        copySession: CopySession? = nil,
        closeWindow: @escaping @MainActor () -> Void = {},
        backgrounds: ProjectBackgroundLibrary? = nil,
        imageLibrary: BackgroundImagesModel? = nil,
        appWideBackground: @escaping @MainActor () -> TerminalBackgroundSettings = { .off },
        sharedImagesMessage: @escaping @MainActor () -> String? = { nil },
        sharedImagesAvailable: Bool = false,
        tabImageIdentity: TabImageIdentity? = nil,
        featureFlags: FeatureFlags = FeatureFlags(sharedProjectImages: false),
        projectLoaded: @escaping @MainActor (Project) -> Void = { _ in },
        remoteServers: @escaping @MainActor () -> [RemoteServerRef] = { [] },
        remoteGateOpen: @escaping @MainActor () -> Bool = { false },
        viewsReadServers: @escaping @MainActor () -> Bool = { false },
        isAnotherServer: @escaping @MainActor (String) -> Bool = { _ in true },
        recentRemoteFolders: @escaping @MainActor (String) -> [String] = { _ in [] }
    ) {
        self.featureFlags = featureFlags
        self.remoteServers = remoteServers
        self.remoteGateOpen = remoteGateOpen
        self.viewsReadServers = viewsReadServers
        self.isAnotherServer = isAnotherServer
        self.recentRemoteFolders = recentRemoteFolders
        self.tabImageIdentity = tabImageIdentity
        self.projectLoaded = projectLoaded
        self.sharedImagesMessage = sharedImagesMessage
        self.sharedImagesAvailable = sharedImagesAvailable
        self.backgrounds = backgrounds
        self.imageLibrary = imageLibrary
        self.appWideBackground = appWideBackground
        self.store = store
        self.folders = folders
        self.defaultRoot = defaultRoot
        self.suggestName = suggestName
        self.openProject = openProject
        self.copySession = copySession ?? { draft, _, _ in
            let root = ProjectDraft.normalizedRoot(draft.rootPath)
            return captureSession(root.hasPrefix("/") ? root : nil).map { SessionCopy(capture: $0) }
        }
        self.closeWindow = closeWindow
        store.addObserver(self)
        if let project = initialSelection.flatMap({ store.project(id: $0) }) {
            load(project)
        }
    }

    // MARK: - Defaults

    /// `projectName`, which the folder's own files give, first, the folder's
    /// basename otherwise.
    /// Nil for the home folder and other non-project folders (`NonProjectDirectory`).
    static func suggestedName(forRoot path: String, projectName: String?, homeDirectory: String = NSHomeDirectory()) -> String? {
        if NonProjectDirectory.contains(path, home: homeDirectory) { return nil }
        if let projectName, !projectName.isEmpty { return projectName }
        let base = (path as NSString).lastPathComponent
        return base.isEmpty || base == "/" ? nil : base
    }

    // MARK: - Derived state

    var selectedID: UUID? { draft?.id }
    var isNewDraft: Bool { draft.map { store.project(id: $0.id) == nil } ?? false }

    var listEntries: [ProjectEditorListEntry] {
        var entries = store.projects.map {
            ProjectEditorListEntry(id: $0.id, name: $0.name, path: $0.displayFolder(homeDirectory: NSHomeDirectory()), color: $0.color, symbol: $0.symbol, isUnsavedNew: false, isShared: $0.isShared, customColorHex: $0.customColorHex, customSymbolName: $0.customSymbolName)
        }
        if let draft, isNewDraft {
            let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            entries.append(ProjectEditorListEntry(
                id: draft.id,
                name: name.isEmpty ? Self.untitledName : name,
                path: draft.makeProject().displayFolder(homeDirectory: NSHomeDirectory()),
                color: draft.color,
                symbol: draft.symbol,
                isUnsavedNew: true,
                isShared: draft.isShared,
                customColorHex: draft.customColorHex,
                customSymbolName: draft.customSymbolName
            ))
        }
        return entries
    }

    var isDirty: Bool {
        guard let draft, let baseline else { return false }
        return isHandedInDraft || draft.makeProject() != baseline
    }

    /// Each accessor below validates afresh; a view takes one `validate()`
    /// result per render and uses `canSave(_:)`.
    var validationIssues: [ProjectEditorField: String] { validate().errors }
    var validationWarnings: [ProjectEditorField: String] { validate().warnings }
    var isValid: Bool { draft != nil && validate().isValid }
    var canSave: Bool { canSave(validate()) }

    func canSave(_ validation: ProjectEditorValidation) -> Bool {
        draft != nil && validation.isValid && (isDirty || isNewDraft)
    }

    var canRevert: Bool { draft != nil && isDirty && !isNewDraft }
    var canOpen: Bool { draft != nil && !isDirty && !isNewDraft }

    var slotCount: Int { draft?.layout.paneCount ?? 0 }
    var panes: [ProjectPane] { draft?.layout.panes ?? [] }
    var slotFrames: [CGRect] { draft?.layout.slotFrames ?? [] }
    var selectedPane: ProjectPane? { panes.indices.contains(selectedSlot) ? panes[selectedSlot] : nil }

    /// The kind the editor shows for `pane`: a stored kind this build doesn't offer (a Logs Pane
    /// with the `remoteViews` flag off, or a Storage Pane without `storageView`) shows as `.unavailable`, kept as is, as the Session builds it.
    func editorKind(of pane: ProjectPane) -> PaneContentKind {
        Self.editorKind(pane.kind, flags: featureFlags)
    }

    static func editorKind(_ kind: PaneContentKind, flags: FeatureFlags) -> PaneContentKind {
        kind.isOffered(flags: flags) ? kind : .unavailable
    }
    var selectedPosition: String {
        slotFrames.indices.contains(selectedSlot)
            ? ProjectLayoutGeometry.positionDescription(of: slotFrames[selectedSlot])
            : ""
    }

    /// One identity per Tab of the selected Pane, in order.
    var selectedTabIDs: [UUID] { tabIDs(slot: selectedSlot) }

    /// One identity per Tab of `slot`, in order.
    func tabIDs(slot: Int) -> [UUID] {
        tabIDs(slot: slot, count: panes.indices.contains(slot) ? panes[slot].tabs.count : 0)
    }

    private func tabIDs(slot: Int, count: Int) -> [UUID] {
        let known = tabIdentities[slot] ?? []
        return (0..<count).map { index in
            index < known.count ? known[index] : Self.fallbackTabID(slot: slot, index: index)
        }
    }

    private static func fallbackTabID(slot: Int, index: Int) -> UUID {
        UUID(uuid: (0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0, UInt8(truncatingIfNeeded: slot >> 8), UInt8(truncatingIfNeeded: slot),
                    UInt8(truncatingIfNeeded: index >> 8), UInt8(truncatingIfNeeded: index), 0, 0, 0, 1))
    }

    func tabSummaries(slot: Int) -> [ProjectEditorTabSummary] {
        guard panes.indices.contains(slot), panes[slot].kind == .terminal else { return [] }
        return panes[slot].tabs.enumerated().map { index, tab in
            let title = tab.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let command = tab.startupCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let directory = tab.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            let relative = directory.isEmpty || directory == "." ? "" : directory
            return ProjectEditorTabSummary(
                title: (title?.isEmpty == false ? title : nil) ?? String(localized: "Tab \(index + 1)", comment: "Project Editor: default name of an untitled Tab"),
                line: command.isEmpty
                    ? String(localized: "shell in root/\(relative)", comment: "Project Editor: a Tab with no startup command; the argument is the relative directory")
                    : "$ \(command)"
            )
        }
    }

    var showsBackground: Bool { backgrounds != nil && imageLibrary != nil }

    func appWideBackgroundValue() -> TerminalBackgroundSettings { appWideBackground() }

    var backgroundSummary: String {
        guard let background = draft?.background else {
            return String(localized: "Follows Settings", comment: "Project Editor: the Background row for a Project with no background of its own")
        }
        let image = background.imagePath.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
            ?? String(localized: "No image", comment: "Project Editor: the Background row for a Project that hides any image")
        let opacity = Int((background.terminalOpacity * 100).rounded())
        return String(localized: "Custom: \(image), terminal \(opacity)%", comment: "Project Editor: the Background row; the arguments are the image name and the terminal opacity")
    }

    private var followsProjectOrSettings: String {
        draft?.background == nil
            ? String(localized: "Follows Settings", comment: "Project Editor: a Background row with no background of its own, in a Project with none")
            : String(localized: "Follows Project", comment: "Project Editor: a Background row with no background of its own")
    }

    func paneBackgroundSummary(slot: Int) -> String {
        guard panes.indices.contains(slot), let background = panes[slot].background else {
            return followsProjectOrSettings
        }
        let image = background.imagePath.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
            ?? String(localized: "No image", comment: "Project Editor: the Background row for a Project that hides any image")
        let opacity = Int((background.terminalOpacity * 100).rounded())
        return String(localized: "Custom: \(image), terminal \(opacity)%", comment: "Project Editor: the Background row; the arguments are the image name and the terminal opacity")
    }

    func tabBackgroundSummary(slot: Int, index: Int) -> String {
        guard panes.indices.contains(slot), panes[slot].tabs.indices.contains(index),
              let background = panes[slot].tabs[index].background
        else {
            if panes.indices.contains(slot), panes[slot].background != nil {
                return String(localized: "Follows Pane", comment: "Project Editor: a Tab's Background row with no background of its own, in a Pane with one")
            }
            return followsProjectOrSettings
        }
        let image = background.imagePath.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
            ?? String(localized: "No image", comment: "Project Editor: the Background row for a Project that hides any image")
        let opacity = Int((background.terminalOpacity * 100).rounded())
        return String(localized: "Custom: \(image), terminal \(opacity)%", comment: "Project Editor: the Background row; the arguments are the image name and the terminal opacity")
    }

    var themeSummary: String {
        guard let theme = draft?.theme, !theme.isEmpty else {
            return String(localized: "Follows Settings", comment: "Project Editor: the Theme row for a Project with no Theme of its own")
        }
        let follows = String(localized: "Follows Settings", comment: "Project Editor: a Theme slot with no Theme of its own")
        func display(_ name: String?) -> String {
            guard let name else { return follows }
            if BattyThemeCatalog.theme(named: name) == nil {
                return String(localized: "\(name) (not available)", comment: "Project Editor: a Theme name this Mac doesn't have; the argument is the name")
            }
            return name
        }
        if theme.dark == theme.light {
            return String(localized: "Dark and Light: \(display(theme.dark))", comment: "Project Editor: the Theme row when both appearances use one Theme")
        }
        return String(localized: "Dark: \(display(theme.dark)) · Light: \(display(theme.light))", comment: "Project Editor: the Theme row; the arguments are the Dark and Light Themes")
    }

    /// The draft's Theme names this Mac's catalog doesn't have.
    func unavailableThemeNames() -> [String] {
        ProjectValidator.unavailableThemeNames(draft?.theme)
    }

    /// Done in the Theme sheet. Guards equal values: `draft?.theme = value` is
    /// an in-place mutation, which notifies even when the value is unchanged.
    func setTheme(_ pair: ThemePair?) {
        let value = pair?.normalized
        guard draft != nil, draft?.theme != value else { return }
        draft?.theme = value
    }

    // MARK: - Remote

    /// One entry of the Server popup.
    struct RemoteServerChoice: Identifiable, Equatable {
        let pin: String
        let title: String
        let isPaired: Bool
        var id: String { pin }
    }

    /// Shown with the gate open and a paired server, or when the Project
    /// already names a server, so a remote is never hidden from its owner.
    var showsRemoteRows: Bool {
        (remoteGateOpen() && !remoteServers().isEmpty) || (featureFlags.remoteTerminals && draft?.remote != nil)
    }

    /// Each paired server, then the draft's server when this Mac isn't
    /// paired with it. None is the view's own first item.
    var remoteServerChoices: [RemoteServerChoice] {
        var choices = remoteServers().map { RemoteServerChoice(pin: $0.pin, title: $0.name, isPaired: true) }
        if let remote = draft?.remote, !choices.contains(where: { $0.pin == remote.serverKeyHash }) {
            let name = remote.serverName.isEmpty ? String(remote.serverKeyHash.prefix(8)) : remote.serverName
            choices.append(RemoteServerChoice(
                pin: remote.serverKeyHash,
                title: String(localized: "\(name) (not paired on this Mac)", comment: "Project Editor: Server popup entry for a server this Mac isn't paired with; the argument is its name"),
                isPaired: false))
        }
        return choices
    }

    /// The draft's server as this Mac names it: the paired short name, else
    /// the name the Project stored.
    var remoteServerName: String? {
        guard let remote = draft?.remote else { return nil }
        return remoteServers().first { $0.pin == remote.serverKeyHash }?.name ?? remote.serverName
    }

    var remoteServerIsPaired: Bool {
        guard let remote = draft?.remote else { return false }
        return remoteServers().contains { $0.pin == remote.serverKeyHash }
    }

    var hasLocalFolder: Bool { draft.map { !ProjectDraft.normalizedRoot($0.rootPath).isEmpty } ?? false }

    var recentRemoteFolderChoices: [String] {
        guard let pin = draft?.remote?.serverKeyHash else { return [] }
        return recentRemoteFolders(pin)
    }

    /// Nil clears the remote. Choosing a server for a Shared Project
    /// suggests opening it there; a local Project keeps opening on this Mac.
    func setRemoteServer(pin: String?) {
        guard var current = draft else { return }
        guard let pin, !pin.isEmpty else {
            guard current.remote != nil || current.opensOn != .thisMac else { return }
            current.remote = nil
            current.opensOn = .thisMac
            current.captureNotes[.remoteServer] = nil
            measureFromRoot(&current)
            draft = current
            return
        }
        guard current.remote?.serverKeyHash != pin else { return }
        let name = remoteServers().first { $0.pin == pin }?.name ?? current.remote?.serverName ?? ""
        current.dropPlaceholderRoot()
        if var remote = current.remote {
            remote.serverKeyHash = pin
            remote.serverName = name
            current.remote = remote
        } else {
            let root = ProjectDraft.normalizedRoot(current.rootPath)
            let prefill = RemoteFolderPrefill.folder(forLocalPath: root.isEmpty ? nil : root)
            let folder = prefill.isEmpty ? recentRemoteFolders(pin).first ?? "" : prefill
            current.remote = ProjectRemote(serverKeyHash: pin, serverName: name, rootPath: folder)
            if current.isShared { current.opensOn = .remote }
        }
        current.captureNotes[.remoteServer] = nil
        current.measureFoldersFromRemote()
        measureFromRoot(&current)
        draft = current
    }

    func setRemoteRoot(_ path: String) {
        guard var edited = draft, edited.remote != nil, edited.remote?.rootPath != path else { return }
        edited.remote?.rootPath = path
        edited.measureFoldersFromRemote()
        measureFromRoot(&edited)
        draft = edited
    }

    private func measureFromRoot(_ edited: inout ProjectDraft) {
        guard !edited.capturedFolders.isEmpty else { return }
        edited.measureFoldersFromRoot(localRoots: capturedRoots(edited))
    }

    /// A folder from the recent folders menu. Without a folder on this Mac it
    /// also names a Project that has no name of its own yet.
    func chooseRecentRemoteFolder(_ path: String) {
        setRemoteRoot(path)
        guard let current = draft, current.remote != nil, ProjectDraft.normalizedRoot(current.rootPath).isEmpty,
              nameIsAutoSuggested || Self.isUntitled(current.name),
              let name = SessionProjectCapture.nameForRemoteFolder(path, serverHome: nil) else { return }
        draft?.name = name
        nameIsAutoSuggested = true
    }

    func setOpensOn(_ value: ProjectOpensOn) {
        guard var edited = draft, edited.remote != nil, edited.opensOn != value else { return }
        edited.opensOn = value
        measureFromRoot(&edited)
        draft = edited
    }

    /// Set only while a Shared Project's image hasn't arrived on this Mac.
    var sharedImageCaption: String? {
        guard sharedImagesAvailable, draft?.isShared == true, case .named(let digest, let name)? = draft?.sharedImage,
              draft?.background?.imagePath.flatMap(TerminalBackgroundImageImporter.digest(ofPath:)) != digest
        else { return nil }
        return String(localized: "Waiting for \(name) from iCloud Drive.", comment: "Project Editor: a Shared Project's image hasn't arrived on this Mac yet; the argument is the image's name")
    }

    var sharedImageMessage: String? { sharedImagesMessage() }

    private func imageState(of background: TerminalBackgroundSettings?) -> BackgroundImageState {
        guard let backgrounds, let path = background?.imagePath else { return .none }
        return backgrounds.imageState(ofPath: path)
    }

    static func abbreviated(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    // MARK: - Validation

    /// The folder each field of `draft` names on this Mac.
    private func folderPaths(of draft: ProjectDraft) -> [ProjectEditorField: String] {
        let project = draft.makeProject()
        return ProjectValidator.folders(of: project, opensRemotely: remoteGateOpen() && project.opensRemotely, viewsReadServers: viewsReadServers())
    }

    /// Follows the links of captured folders that aren't inside the new root by
    /// their path.
    private func askForCapturedLinks() {
        let questions = draft?.capturedFolders.questions ?? FolderQuestions()
        guard questions != askedLinks else { return }
        askedLinks = questions
        linkCheck?.cancel()
        linkCheck = nil
        guard !questions.isEmpty, let id = draft?.id else { return }
        linkCheck = Task { [weak self, folders] in
            let links = await folders.links(for: questions)
            guard !Task.isCancelled, let self, var edited = self.draft, edited.id == id else { return }
            self.linkCheck = nil
            edited.measureFolders(with: links)
            self.draft = edited
        }
    }

    private func draftChanged() {
        askForCapturedLinks()
        guard let draft else {
            stopAskingFolders()
            askedDraftID = nil
            askedFolders = [:]
            if !folderPresence.isEmpty { folderPresence = [:] }
            return
        }
        let paths = folderPaths(of: draft)
        if draft.id != askedDraftID {
            nameCheck?.cancel()
            nameCheck = nil
            let known = paths.compactMapValues { folders.keptPresence(of: $0) }
            answeredFolders = paths
            if folderPresence != known { folderPresence = known }
            askedDraftID = draft.id
            askFolders(paths, keeping: true)
            return
        } else if paths == askedFolders {
            return
        }
        askFolders(paths, keeping: false)
    }

    /// Asks about the draft's folders again, for changes made outside Batty.
    func checkFolders() {
        guard let draft else { return }
        askFolders(folderPaths(of: draft), keeping: false)
    }

    /// `keeping` false for folders that may only be typed so far: `LocalFolders`
    /// then doesn't remember one more folder for each keystroke.
    private func askFolders(_ paths: [ProjectEditorField: String], keeping: Bool) {
        askedFolders = paths
        folderCheck?.cancel()
        guard !paths.isEmpty else {
            folderCheck = nil
            if !folderPresence.isEmpty { folderPresence = [:] }
            return
        }
        let folders = folders
        let limits = Dictionary(paths.values.map { ($0, FolderReads.waitLimit) }, uniquingKeysWith: max)
        folderCheck = Task { [weak self] in
            let answers = await folders.presence(of: limits, keeping: keeping)
            guard !Task.isCancelled, let self else { return }
            let found = paths.compactMapValues { answers[$0] }
            self.answeredFolders = paths
            if self.folderPresence != found { self.folderPresence = found }
        }
    }

    func stopAskingFolders() {
        folderCheck?.cancel()
        folderCheck = nil
        nameCheck?.cancel()
        nameCheck = nil
        linkCheck?.cancel()
        linkCheck = nil
        askedLinks = FolderQuestions()
        stopCopying()
    }

    private func stopCopying() {
        copyTask?.cancel()
        copyTask = nil
        if isCopyingSession { isCopyingSession = false }
    }

    func validate() -> ProjectEditorValidation {
        guard let draft else { return ProjectEditorValidation() }
        var presences: [String: FolderPresence] = [:]
        // Fields can name the same folder. An answer for that very folder wins
        // over one a field still has from before, then the one that warns.
        let paths = folderPaths(of: draft)
        for (field, path) in paths {
            guard let presence = folderPresence[field], presences[path] == nil || presence != .folder else { continue }
            presences[path] = presence
        }
        for (field, path) in paths where answeredFolders[field] == path { presences[path] = folderPresence[field] }
        let projectPath = draft.background?.imagePath
        let project = draft.makeProject()
        var result = ProjectValidator.validate(
            project,
            others: store.projects,
            rootNeedsChoosing: draft.rootNeedsChoosing,
            presence: { presences[$0] ?? .folder },
            imageState: { [backgroundImageState, tabImageStates] path in
                path == projectPath ? backgroundImageState : tabImageStates[path] ?? .none
            },
            captureNotes: draft.captureNotes,
            origins: draft.captureOrigins,
            flags: featureFlags,
            remoteGateOpen: remoteGateOpen(),
            viewsReadServers: viewsReadServers(),
            isAnotherServer: isAnotherServer)
        result.warnings[.startupCommands] = missingCommandsWarning(project)
        return result
    }

    /// While the layout is in conflict: every stored command that Keep Mine
    /// would remove. Otherwise only for Update Project: the stored commands the
    /// Session's capture didn't have and the draft still doesn't. One the user
    /// clears here was in the capture, so it isn't reported.
    private func missingCommandsWarning(_ project: Project) -> String? {
        guard let baseline, let stored = store.project(id: project.id) else { return nil }
        var missing = stored.startupCommands(missingFrom: project.layout).map(\.command)
        if !Self.concernsCommands(openConflicts) {
            guard isHandedInDraft else { return nil }
            var stillMissing = missing
            missing = stored.startupCommands(missingFrom: baseline.layout).map(\.command).filter { command in
                guard let index = stillMissing.firstIndex(of: command) else { return false }
                stillMissing.remove(at: index)
                return true
            }
        }
        guard !missing.isEmpty else { return nil }
        let list = Self.quoted(missing)
        return String(localized: "Saving removes startup commands that aren't on any Tab here: \(list). To keep one, type it into its Tab.", comment: "Project Editor warning for Update Project; the argument lists the commands in quotes")
    }

    private static func concernsCommands(_ groups: Set<ProjectRebaseGroup>) -> Bool {
        groups.contains { if case .tabFolderAndCommand = $0 { true } else { $0 == .layout } }
    }

    private static func quoted(_ commands: [String]) -> String {
        commands.map { "\u{201C}\($0.components(separatedBy: .newlines).joined(separator: " "))\u{201D}" }.joined(separator: ", ")
    }

    static func commandProblem(_ command: String) -> String? {
        ProjectValidator.commandProblem(command)
    }

    // MARK: - Selection and navigation

    private func load(_ project: Project) {
        let loaded = ProjectDraft(stored: project)
        draft = loaded
        baseline = loaded.makeProject()
        backgroundImageState = imageState(of: loaded.background)
        refreshTabImageStates(fresh: true)
        selectedSlot = 0
        stash = [:]
        stashedFolders = [:]
        tabIdentities = [:]
        tabIdentityResets += 1
        isHandedInDraft = false
        forgetConflicts()
        nameIsAutoSuggested = false
        saveError = nil
        endReview()
        // Last: it may store a Tab's image path, which comes back through
        // `projectStoreDidChange()`.
        if !project.tabImages.isEmpty { projectLoaded(project) }
    }

    private func load(newDraft: ProjectDraft, handedIn: Bool = false, autoSuggestedName: Bool = false, review: ProjectReview? = nil) {
        draft = newDraft
        baseline = newDraft.makeProject()
        forgetConflicts()
        selectedSlot = 0
        stash = [:]
        stashedFolders = [:]
        tabIdentities = [:]
        tabIdentityResets += 1
        isHandedInDraft = handedIn
        nameIsAutoSuggested = autoSuggestedName
        saveError = nil
        let tookStored = rebaseOnStored()
        draft?.captureWasShown()
        if tookStored, draft?.comparesWithSession == true { showsStoredChanges = true }
        // Without a base, a Pane or Tab the Session doesn't have may be one the
        // user closed there, or one that is newer than the Session. After a
        // launch with Remote Terminals off it may be one that wasn't reopened.
        if let draft, draft.asksAboutLayoutLoss, let base = draft.base, !draft.layoutLoss(from: base).isEmpty {
            conflicts.insert(.layout)
        }
        backgroundImageState = imageState(of: draft?.background)
        refreshTabImageStates(fresh: true)
        endReview(replacingWith: review)
    }

    private func endReview(replacingWith next: ProjectReview? = nil) {
        let ended = review
        review = next
        ended?.end(.closed)
    }

    /// For a window that closes: nobody will answer for the loaded draft or the waiting one.
    func abandonReviews() {
        let waiting = pendingNavigation?.review
        if waiting != nil { pendingNavigation = nil }
        endReview()
        waiting?.end(.closed)
        dropConflictQuestion()
    }

    /// Brings the draft up to date with the stored Project, which may have
    /// changed since the draft was made: by a Save in the unsaved-changes
    /// question, or on another Mac. What the draft changed wins. The baseline
    /// follows, so taking over a stored value is no edit. Called when a draft
    /// loads, from the save action and when the store reports a change, never
    /// from a view update. Returns whether the draft now shows something else.
    @discardableResult
    private func rebaseOnStored() -> Bool {
        guard let current = draft, let base = current.base, let project = store.project(id: current.id) else { return false }
        let stored = ProjectDraft.normalized(project)
        guard stored != base else { return false }
        var rebased = current
        var all = conflicts
        rebased.rebase(onto: stored, conflicts: &all)
        if rebased.rootPath != current.rootPath || rebased.remote != current.remote || rebased.opensOn != current.opensOn { measureFromRoot(&rebased) }
        if all != conflicts { conflicts = all }
        baseline = baseline.map { current.rebasingBaseline($0, onto: stored) }
        return show(rebased, insteadOf: current)
    }

    /// Replaces the draft with one that took stored values, and keeps what
    /// belongs to its Tabs only where they are the same.
    private func show(_ taken: ProjectDraft, insteadOf current: ProjectDraft) -> Bool {
        let (before, after) = (current.makeProject(), taken.makeProject())
        draft = taken
        if !after.layout.keepsTabs(of: before.layout) {
            let identities = Self.identities(for: after.layout, from: before.layout, known: { tabIDs(slot: $0, count: $1) })
            stash = [:]
            stashedFolders = [:]
            tabIdentities = identities
            takenArrangements += 1
            let slot = min(selectedSlot, max(slotCount - 1, 0))
            if slot != selectedSlot { selectedSlot = slot }
        }
        if before.theme != after.theme { takenThemes += 1 }
        let old = [before.background] + before.layout.backgroundEntries.map(\.background)
        let new = [after.background] + after.layout.backgroundEntries.map(\.background)
        if old.count != new.count || zip(old, new).contains(where: Self.isAnotherBackground) { takenBackgrounds += 1 }
        if taken.background?.imagePath != current.background?.imagePath { backgroundImageState = imageState(of: taken.background) }
        refreshTabImageStates()
        return after.isDifferent(from: before)
    }

    /// Not when only an image arrived or went away.
    private static func isAnotherBackground(_ one: TerminalBackgroundSettings?, _ other: TerminalBackgroundSettings?) -> Bool {
        if one?.withImagePath(nil) != other?.withImagePath(nil) { return true }
        guard let path = one?.imagePath, let otherPath = other?.imagePath else { return false }
        return path != otherPath
    }

    /// A Tab found once in both layouts by its title and folder keeps its
    /// identity. Every other one gets a new identity, so a sheet that is open
    /// for a Tab that is gone can't write to the one now in its place.
    private static func identities(for new: ProjectLayout, from old: ProjectLayout, known: (_ slot: Int, _ count: Int) -> [UUID]) -> [Int: [UUID]] {
        var kept: [String: UUID] = [:]
        var ambiguous = Set<String>()
        for (slot, pane) in old.panes.enumerated() {
            for (tab, id) in zip(pane.tabs, known(slot, pane.tabs.count)) {
                if kept.updateValue(id, forKey: tab.placeKey) != nil { ambiguous.insert(tab.placeKey) }
            }
        }
        var seen = Set<String>()
        for tab in new.panes.flatMap(\.tabs) where !seen.insert(tab.placeKey).inserted { ambiguous.insert(tab.placeKey) }
        var result: [Int: [UUID]] = [:]
        for (slot, pane) in new.panes.enumerated() where !pane.tabs.isEmpty {
            result[slot] = pane.tabs.map { ambiguous.contains($0.placeKey) ? UUID() : kept[$0.placeKey] ?? UUID() }
        }
        return result
    }

    private func forgetConflicts() {
        conflicts = []
        dropConflictQuestion()
        showsStoredChanges = false
    }

    /// A question that was taken away is never answered, so what waits behind
    /// it won't happen.
    private func dropConflictQuestion() {
        if let navigation = takeConflictQuestion() { giveUp(navigation) }
    }

    /// Takes the question away and returns what waited behind it.
    private func takeConflictQuestion() -> ProjectEditorNavigation? {
        guard let conflict = pendingConflict else { return nil }
        pendingConflict = nil
        dismissConflict()
        return conflict.navigation
    }

    /// The user rearranged the draft's Tabs or Panes, so a place says nothing.
    private func conflictsLosePlaces() {
        guard conflicts.contains(where: \.isInLayout) else { return }
        conflicts = Set(conflicts.map { $0.isInLayout ? .layout : $0 })
    }

    /// The conflicts that are still ones: not those the user has settled by
    /// editing, and none once the stored Project is gone.
    var openConflicts: Set<ProjectRebaseGroup> {
        guard !conflicts.isEmpty, let draft, store.project(id: draft.id) != nil else { return [] }
        return draft.open(conflicts)
    }

    private func conflictSource(_ draft: ProjectDraft) -> ProjectEditorConflict.Source {
        if draft.lacksRestoredTabs, openConflicts.contains(.layout), let base = draft.base, !draft.layoutLoss(from: base).isEmpty {
            return draft.lacksHeldTabs ? .tabsNotReopened : .tabsNotSaved
        }
        if draft.baseIsRearranged, draft.comparesWithSession, openConflicts.contains(.layout) { return .rearranged }
        if draft.comparesWithSession { return .olderSession }
        return draft.sessionBaseIsUnknown && openConflicts == [.layout] ? .unknownSession : .edits
    }

    var notice: ProjectEditorNotice? {
        guard let draft, draft.base != nil else { return nil }
        if isNewDraft { return .deleted }
        guard isDirty else { return nil }
        let open = openConflicts
        if !open.isEmpty {
            switch conflictSource(draft) {
            case .edits: return .conflict(open)
            case .olderSession: return .conflictSinceOpened(open)
            case .unknownSession: return .unknownSession
            case .tabsNotReopened: return .tabsNotReopened
            case .tabsNotSaved: return .tabsNotSaved
            case .rearranged: return .rearranged
            }
        }
        guard showsStoredChanges else { return nil }
        return draft.comparesWithSession ? .changedSinceOpened : .changed
    }

    /// Runs `navigation` now, or after the user answers the unsaved-changes
    /// question. Returns true when it ran immediately.
    @discardableResult
    func requestNavigation(_ navigation: ProjectEditorNavigation) -> Bool {
        if case .select(let id) = navigation, id == draft?.id { return true }
        if isDirty {
            let dropped = takeConflictQuestion()
            if pendingNavigation == .terminate || dropped == .terminate, navigation != .terminate { replyToQuit(false) }
            let replaced = [pendingNavigation?.review, dropped?.review]
            pendingNavigation = navigation
            for review in replaced where review != navigation.review { review?.end(.closed) }
            return false
        }
        perform(navigation)
        return true
    }

    /// The app wants to quit. `reply(true)` lets it, `reply(false)` cancels
    /// it; it is called exactly once, at once when the draft is clean or the
    /// window cannot show the question, otherwise after the user answers the
    /// unsaved-changes question. A request that arrives while an earlier
    /// quit question is still up cancels both and dismisses the question.
    /// Discard replies true without touching the
    /// draft, so a quit cancelled later by another prompt loses nothing.
    func requestQuit(reply: @escaping @MainActor (Bool) -> Void) {
        replyToQuit(false)
        guard isDirty else {
            reply(true)
            return
        }
        if pendingNavigation == .terminate || pendingConflict?.navigation == .terminate {
            abandonQuit()
            reply(false)
            return
        }
        guard presentForQuit() else {
            reply(false)
            return
        }
        quitReply = reply
        requestNavigation(.terminate)
    }

    /// Ends a pending quit question as cancelled, for a window that closes
    /// or a model that is replaced while one is up.
    func abandonQuit() {
        if pendingNavigation == .terminate { pendingNavigation = nil }
        if pendingConflict?.navigation == .terminate { dropConflictQuestion() }
        replyToQuit(false)
    }

    private func replyToQuit(_ proceed: Bool) {
        guard let reply = quitReply else { return }
        quitReply = nil
        reply(proceed)
    }

    func requestSelect(_ id: UUID) { requestNavigation(.select(id)) }
    func requestNewProject() { requestNavigation(.newProject) }

    /// New Project from the New Session chord. Ignored while the
    /// unsaved-changes, conflict or delete question is up, so the chord cannot
    /// replace the question being asked.
    func requestNewProjectFromShortcut() {
        guard pendingNavigation == nil, pendingConflict == nil, pendingDeletion == nil else { return }
        requestNewProject()
    }

    func resolveUnsaved(_ choice: ProjectEditorUnsavedChoice) {
        guard let navigation = pendingNavigation else { return }
        switch choice {
        case .cancel:
            pendingNavigation = nil
            giveUp(navigation)
        case .discard:
            pendingNavigation = nil
            perform(navigation)
        case .save:
            let saved = save(then: navigation)
            pendingNavigation = nil
            goOn(with: navigation, afterSaving: saved != nil)
            showConflictQuestion()
        }
    }

    /// Last in an action: the answer may come before this returns.
    private func showConflictQuestion() {
        if let pendingConflict { presentConflict(pendingConflict) }
    }

    /// A conflict question holds `navigation` until it is answered.
    private func goOn(with navigation: ProjectEditorNavigation?, afterSaving saved: Bool) {
        guard pendingConflict == nil, let navigation else { return }
        if saved {
            perform(navigation)
        } else {
            giveUp(navigation)
        }
    }

    /// `shown` is the question the user answered. If it is another one by now,
    /// Keep Mine and Use the Saved Ones change nothing and the current one is
    /// asked, so nothing unseen is overwritten.
    func resolveConflict(_ choice: ProjectEditorConflictChoice, for shown: ProjectEditorConflict) {
        guard let conflict = pendingConflict else {
            if shown.navigation == .terminate { replyToQuit(false) }
            return
        }
        pendingConflict = nil
        switch choice {
        case .cancel:
            if let navigation = conflict.navigation { giveUp(navigation) }
        case .keepMine:
            // The conflicts stay until the save is stored, which loads the Project.
            goOn(with: conflict.navigation, afterSaving: save(then: conflict.navigation, accepting: shown) != nil)
            showConflictQuestion()
        case .useSaved:
            if let current = currentQuestion(navigation: conflict.navigation), !current.isSameQuestion(as: shown) {
                pendingConflict = current
                showConflictQuestion()
                return
            }
            // Shown, not saved, and nothing goes on, so the user sees what was taken.
            if let current = draft {
                var taken = current
                taken.takeStored(openConflicts)
                conflicts = []
                _ = show(taken, insteadOf: current)
            }
            if let navigation = conflict.navigation { giveUp(navigation) }
        }
    }

    /// Tells whoever waits for `navigation` that it won't happen.
    private func giveUp(_ navigation: ProjectEditorNavigation) {
        if navigation == .terminate { replyToQuit(false) }
        navigation.review?.end(.closed)
    }

    private func perform(_ navigation: ProjectEditorNavigation) {
        switch navigation {
        case .select(let id):
            if let project = store.project(id: id) { load(project) }
        case .newProject:
            let made = makeNewDraftReportingSuggestion()
            load(newDraft: made.draft, autoSuggestedName: made.suggested)
            askForNewProjectName()
        case .newDraft(let draft, let review):
            load(newDraft: draft, handedIn: true, review: review)
        case .closeWindow:
            closeWindow()
        case .terminate:
            replyToQuit(true)
        }
    }

    func makeNewDraft() -> ProjectDraft {
        makeNewDraftReportingSuggestion().draft
    }

    /// `suggested` is true when the name came from the root folder rather
    /// than the untitled default, so choosing another folder may replace it.
    private func makeNewDraftReportingSuggestion() -> (draft: ProjectDraft, suggested: Bool) {
        let root: String = {
            if let provided = defaultRoot(), provided.hasPrefix("/") { return provided }
            return NSHomeDirectory()
        }()
        let suggested = knownName(forRoot: root)
        let taken = Set(store.projects.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let name: String
        var usedSuggestion = false
        if let suggested, !taken.contains(suggested.lowercased()) {
            name = suggested
            usedSuggestion = true
        } else {
            var candidate = Self.untitledName
            var counter = 2
            while taken.contains(candidate.lowercased()) {
                candidate = "\(Self.untitledName) \(counter)"
                counter += 1
            }
            name = candidate
        }
        let colors = SessionColor.allCases
        return (ProjectDraft(name: name, rootPath: root, color: colors[store.projects.count % colors.count]), usedSuggestion)
    }

    /// What to call a Project in `root` without looking at a disk: the kept
    /// project name, else the folder's own.
    private func knownName(forRoot root: String) -> String? {
        if let suggestName { return suggestName(root) }
        return Self.suggestedName(forRoot: root, projectName: folders.keptNames(of: root)?.projectName)
    }

    /// Asks `root` for its project name and hands it to `apply` when it
    /// answers in time, nil otherwise. Nothing when the draft or its root has
    /// changed since.
    private func askForName(ofRoot root: String, _ apply: @escaping (String?) -> Void) {
        nameCheck?.cancel()
        nameCheck = nil
        // The home folder and its like name no Project, so they aren't looked at.
        guard suggestName == nil, let id = draft?.id, Self.suggestedName(forRoot: root, projectName: nil) != nil else { return }
        let folders = folders
        let shown = draft?.rootPath
        nameCheck = Task { [weak self] in
            let names = await folders.names(of: root)
            guard !Task.isCancelled, let self, self.draft?.id == id, self.draft?.rootPath == shown else { return }
            self.nameCheck = nil
            apply(names?.projectName)
        }
    }

    /// A New Project shows the folder's own name first. The project name
    /// replaces it once, as part of the new Project and not as an edit of it.
    private func askForNewProjectName() {
        guard let root = draft?.rootPath, let shown = draft?.name else { return }
        askForName(ofRoot: root) { [weak self] projectName in
            guard let self, projectName != nil, self.nameIsAutoSuggested || Self.isUntitled(shown), self.draft?.name == shown,
                  let name = Self.suggestedName(forRoot: root, projectName: projectName), name != shown,
                  !self.store.projects.contains(where: { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name.lowercased() })
            else { return }
            self.baseline?.name = name
            self.draft?.name = name
            self.nameIsAutoSuggested = true
        }
    }

    static func isUntitled(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return true }
        let base = untitledName.lowercased()
        if trimmed == base { return true }
        guard trimmed.hasPrefix(base + " ") else { return false }
        return Int(trimmed.dropFirst(base.count + 1)) != nil
    }

    // MARK: - Header edits

    // SwiftUI's TextField calls its setter with the same text when it loses
    // focus. That is not an edit, so the setters behind a field ignore it
    // where a write does more than set the value.

    func setName(_ name: String) {
        guard draft?.name != name else { return }
        nameIsAutoSuggested = false
        draft?.name = name
        saveError = nil
    }

    func setRootPath(_ path: String) {
        guard draft?.rootPath != path else { return }
        takeRoot(path)
        saveError = nil
    }

    private func takeRoot(_ path: String) {
        guard var edited = draft else { return }
        edited.rootPath = path
        edited.rootNeedsChoosing = false
        edited.captureNotes[.root] = nil
        measureFromRoot(&edited)
        draft = edited
    }

    /// The folder picked with Choose…. Pre-fills the name only when it is
    /// still empty or untitled.
    func applyChosenRoot(_ url: URL) {
        guard draft != nil else { return }
        let path = Project.standardizedRoot(url.path)
        takeRoot(path)
        saveError = nil
        nameCheck?.cancel()
        nameCheck = nil
        guard let current = draft?.name, nameIsAutoSuggested || Self.isUntitled(current) else { return }
        if suggestName != nil || folders.keptNames(of: path) != nil {
            if let suggested = knownName(forRoot: path) { draft?.name = suggested }
            return
        }
        // The name stays until the folder answers, then changes once.
        askForName(ofRoot: path) { [weak self] projectName in
            guard let self, self.draft?.name == current, let suggested = Self.suggestedName(forRoot: path, projectName: projectName) else { return }
            self.draft?.name = suggested
        }
    }

    /// A palette swatch. Clears any custom color.
    func setColor(_ color: SessionColor) {
        guard draft?.color != color || draft?.customColorHex != nil else { return }
        draft?.color = color
        draft?.customColorHex = nil
    }

    /// A color from the system color panel, as `#RRGGBB`. A value equal to a
    /// palette entry is stored as that entry. Ignores a malformed or
    /// unchanged value, because every write notifies observers.
    func setCustomColor(hex: String) {
        guard let draft, let normalized = ProjectAppearance.normalizedHex(hex) else { return }
        let resolved = ProjectAppearance.resolve(color: draft.color, customHex: normalized)
        guard resolved.color != draft.color || resolved.customHex != draft.customColorHex else { return }
        self.draft?.color = resolved.color
        self.draft?.customColorHex = resolved.customHex
    }

    /// A legacy symbol. Clears any custom symbol name.
    func setSymbol(_ symbol: ProjectSymbol) {
        guard draft?.symbol != symbol || draft?.customSymbolName != nil else { return }
        draft?.symbol = symbol
        draft?.customSymbolName = nil
    }

    /// Any SF Symbol name; one that matches a legacy symbol is stored as it.
    func setSymbolName(_ name: String) {
        guard let draft else { return }
        let resolved = ProjectAppearance.resolve(symbol: draft.symbol, customName: name)
        guard resolved.symbol != draft.symbol || resolved.customName != draft.customSymbolName else { return }
        self.draft?.symbol = resolved.symbol
        self.draft?.customSymbolName = resolved.customName
    }
    func setRunStartupCommandsOnOpen(_ value: Bool) { draft?.runStartupCommandsOnOpen = value }
    func setShared(_ value: Bool) { draft?.isShared = value }

    // MARK: - Layout

    func selectSlot(_ slot: Int) {
        guard slot != selectedSlot, panes.indices.contains(slot) else { return }
        selectedSlot = slot
    }

    func moveSelection(_ direction: ProjectPaneDirection) {
        if let next = ProjectLayoutGeometry.neighbor(of: selectedSlot, in: slotFrames, toward: direction) {
            selectedSlot = next
        }
    }

    static func hasConfiguration(_ pane: ProjectPane) -> Bool {
        switch pane.kind {
        case .terminal:
            if pane.tabs.count > 1 { return true }
            return pane.tabs.contains {
                $0.background != nil
                    || !($0.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    || !($0.startupCommand?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    || !["", "."].contains($0.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        case .gitStatus:
            return !["", "."].contains((pane.repositoryPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        case .processStatus, .systemMetrics, .lmStudioDashboard, .logs, .storage, .unavailable:
            return true
        }
    }

    /// Slot `i` keeps its configuration when it still exists. Slots that
    /// would go away and carry configuration need `confirmDrop`.
    @discardableResult
    func changePreset(to preset: PaneLayout, confirmDrop: Bool = false) -> ProjectPresetChange {
        guard let draft else { return .applied }
        if draft.layout.preset == preset { return .applied }
        let current = draft.layout.panes
        let newCount = preset.paneCount
        let dropped = current.indices.filter { $0 >= newCount && Self.hasConfiguration(current[$0]) }
        if !dropped.isEmpty && !confirmDrop { return .needsConfirmation(droppedSlots: dropped) }

        let kept = Array(current.prefix(newCount))
        var layout = ProjectLayout.preset(preset, kinds: kept.map(\.kind))
        layout.root = layout.root.withPanes(kept)
        self.draft?.layout = layout
        conflictsLosePlaces()
        self.draft?.sessionSource?.layoutRestructured = true
        self.draft?.captureNotes = [:]
        self.draft?.captureOrigins = CaptureOrigins()
        self.draft?.capturedFolders.release { field, _ in (field.folderSlot ?? 0) >= newCount }
        stash = stash.filter { $0.key < newCount }
        stashedFolders = stashedFolders.filter { $0.key < newCount }
        tabIdentities = [:]
        tabIdentityResets += 1
        selectedSlot = min(selectedSlot, newCount - 1)
        return .applied
    }

    /// For #0476's "Copy from current Session": takes a captured topology
    /// as the draft's layout. Every slot's configuration comes from
    /// `layout`; the preset highlight follows `layout.preset`.
    func applyLayout(_ layout: ProjectLayout) {
        guard draft != nil else { return }
        draft?.layout = layout
        draft?.captureNotes = [:]
        draft?.captureOrigins = CaptureOrigins()
        draft?.capturedFolders = CapturedFolders()
        layoutReplaced()
    }

    private func layoutReplaced() {
        conflictsLosePlaces()
        stash = [:]
        stashedFolders = [:]
        tabIdentities = [:]
        tabIdentityResets += 1
        selectedSlot = min(selectedSlot, max(slotCount - 1, 0))
    }

    /// "Copy from current Session": replaces the draft's layout, Pane kinds
    /// and Tabs with a capture of the content window's selected Session,
    /// made relative to the draft's root and Remote folder. A draft with no
    /// Remote takes the Session's server when all its terminals are on one
    /// (`SaveSessionAsProject.copy(of:into:store:)`). Name, color, the run
    /// toggle and the background stay.
    /// Asks first (`.needsConfirmation`) when that would discard configured
    /// Tabs, commands or views. A relative root takes the Session's folder, and
    /// so does an empty one unless the result has a Remote.
    @discardableResult
    func copyFromCurrentSession(confirmDiscard: Bool = false) -> ProjectCopyOutcome {
        guard let current = draft else { return .noSession }
        guard copyTask == nil else { return .waiting }
        guard let copy = copySession(current, FolderLinks(), nil) else {
            saveError = String(localized: "There is no Session to copy from.", comment: "Project Editor: Copy from current Session with no Session open")
            return .noSession
        }
        if !confirmDiscard, current.layout.panes.contains(where: Self.hasConfiguration) {
            return .needsConfirmation
        }
        saveError = nil
        guard !copy.capture.folders.questions.isEmpty else {
            take(copy, into: current)
            return .applied
        }
        let sessionID = copy.capture.folders.sessionID
        isCopyingSession = true
        copyTask = Task { [weak self, folders] in
            let links = await folders.links { [weak self] links in
                guard let self, let draft = self.draft else { return FolderQuestions() }
                return self.copySession(draft, links, sessionID)?.capture.folders.questions ?? FolderQuestions()
            }
            guard !Task.isCancelled, let self else { return }
            self.stopCopying()
            // Not into another draft, nor over what was set up meanwhile.
            guard let draft = self.draft, draft.id == current.id, draft.layout == current.layout,
                  let copy = self.copySession(draft, links, sessionID) else { return }
            self.take(copy, into: draft)
        }
        return .waiting
    }

    private func take(_ copy: SessionCopy, into current: ProjectDraft) {
        var edited = current
        edited.layout = copy.capture.layout
        edited.captureNotes = copy.capture.notes
        edited.captureNotes[.remoteServer] = copy.remoteNote
        edited.captureOrigins = copy.capture.origins
        edited.capturedFolders = copy.capture.folders
        edited.sessionSource = nil
        let root = ProjectDraft.normalizedRoot(current.rootPath)
        if root.isEmpty, (copy.remote ?? current.remote) != nil {
            edited.rootNeedsChoosing = false
        } else if !root.hasPrefix("/") {
            edited.rootPath = copy.capture.rootPath
            edited.rootNeedsChoosing = copy.capture.rootIsFallback
        }
        if let remote = copy.remote {
            if current.remote == nil { edited.opensOn = .remote }
            edited.remote = remote
        }
        if edited.remote != nil { edited.dropPlaceholderRoot() }
        draft = edited
        layoutReplaced()
    }

    /// The answer to `.needsConfirmation(droppedSlots:)`. Does nothing if other
    /// Panes would go by now than the question named, or the Panes changed
    /// places.
    func confirmPresetChange(to preset: PaneLayout, dropping asked: [Int], arrangement: Int) {
        guard arrangement == takenArrangements else { return }
        if case .needsConfirmation(let dropped) = changePreset(to: preset), dropped == asked {
            changePreset(to: preset, confirmDrop: true)
        }
    }

    private func updateSelectedPane(_ transform: (inout ProjectPane) -> Void) {
        updatePane(selectedSlot, transform)
    }

    private func updatePane(_ slot: Int, _ transform: (inout ProjectPane) -> Void) {
        guard let current = draft, current.layout.panes.indices.contains(slot) else { return }
        let root = current.layout.root.mappingPanes { index, pane in
            guard index == slot else { return pane }
            var edited = pane
            transform(&edited)
            return edited
        }
        draft?.layout.root = root
    }

    /// Terminal to Git Status and back keeps the Terminal Tabs: the draft
    /// remembers the Pane it left behind for this slot and kind until Save.
    func setKind(_ kind: PaneContentKind) {
        guard let pane = selectedPane, pane.kind != kind else { return }
        conflictsLosePlaces()
        let slot = selectedSlot
        draft?.captureNotes = [:]
        draft?.captureOrigins = CaptureOrigins()
        draft?.sessionSource?.layoutRestructured = true
        stash[slot, default: [:]][pane.kind] = pane
        let replacement = stash[slot]?[kind] ?? (kind == .terminal ? .terminal() : ProjectPane(kind: kind))
        // Not the ones derived from the place: a Tab that moved to another Pane
        // may have taken them along.
        tabIdentities[slot] = replacement.tabs.map { _ in UUID() }
        let folders = draft?.capturedFolders.take(slot: slot)
        stashedFolders[slot, default: [:]][pane.kind] = folders
        updateSelectedPane { $0 = replacement }
        if let taken = stashedFolders[slot]?.removeValue(forKey: kind), var edited = draft {
            let changes = edited.capturedFolders.putBack(taken)
            edited.apply(changes)
            draft = edited
        }
    }

    func addTab() {
        guard selectedPane?.kind == .terminal else { return }
        var ids = selectedTabIDs
        ids.append(UUID())
        tabIdentities[selectedSlot] = ids
        updateSelectedPane { $0.tabs.append(ProjectTab()) }
    }

    func removeTab(at index: Int) {
        guard let pane = selectedPane, pane.kind == .terminal, pane.tabs.count > 1, pane.tabs.indices.contains(index) else { return }
        conflictsLosePlaces()
        var ids = selectedTabIDs
        ids.remove(at: index)
        tabIdentities[selectedSlot] = ids
        draft?.captureNotes = [:]
        draft?.captureOrigins = CaptureOrigins()
        draft?.capturedFolders.removeTab(index, slot: selectedSlot)
        draft?.sessionSource?.layoutRestructured = true
        updateSelectedPane { $0.tabs.remove(at: index) }
    }

    func setTabTitle(_ index: Int, _ title: String) { updateTab(index) { $0.title = title } }
    func setTabDirectory(_ index: Int, _ path: String) { setTabDirectory(slot: selectedSlot, index, path) }
    private func setTabDirectory(slot: Int, _ index: Int, _ path: String) {
        guard panes.indices.contains(slot), panes[slot].tabs.indices.contains(index), panes[slot].tabs[index].workingDirectory != path else { return }
        draft?.captureNotes[.tabDirectory(slot: slot, tab: index)] = nil
        draft?.capturedFolders.release(.tabDirectory(slot: slot, tab: index))
        updateTab(slot: slot, index) { $0.workingDirectory = path }
    }
    func setTabCommand(_ index: Int, _ command: String) { updateTab(index) { $0.startupCommand = command } }

    /// For the card of one Tab. A text field can write once more after the Tabs
    /// changed places or its Tab went away.
    func editTab(_ id: UUID, _ edit: (_ index: Int) -> Void) {
        if let index = selectedTabIDs.firstIndex(of: id) { edit(index) }
    }

    /// The same for a field of the selected Pane, shown for `arrangement`.
    func editPane(in arrangement: Int, _ edit: () -> Void) {
        if arrangement == takenArrangements { edit() }
    }

    private func updateTab(_ index: Int, _ transform: (inout ProjectTab) -> Void) { updateTab(slot: selectedSlot, index, transform) }

    private func updateTab(slot: Int, _ index: Int, _ transform: (inout ProjectTab) -> Void) {
        updatePane(slot) { pane in
            guard pane.kind == .terminal, pane.tabs.indices.contains(index) else { return }
            transform(&pane.tabs[index])
        }
    }

    func setLogPredicate(_ predicate: String) {
        updateSelectedPane { pane in
            guard pane.kind == .logs else { return }
            pane.logPredicate = predicate
        }
    }

    func setLogLevel(_ level: LogsQueryLevel) {
        updateSelectedPane { pane in
            guard pane.kind == .logs else { return }
            pane.logLevel = level == .default ? nil : level.rawValue
        }
    }

    func setRepositoryPath(_ path: String) { setRepositoryPath(slot: selectedSlot, path) }
    private func setRepositoryPath(slot: Int, _ path: String) {
        guard panes.indices.contains(slot), (panes[slot].repositoryPath ?? "") != path else { return }
        draft?.captureNotes[.repository(slot: slot)] = nil
        draft?.capturedFolders.release(.repository(slot: slot))
        updatePane(slot) { pane in
            guard pane.kind == .gitStatus else { return }
            pane.repositoryPath = path
        }
    }

    /// The path of `url` relative to the draft's root, or nil when it lies
    /// outside the root. "." for the root itself. Compares the paths as they
    /// are; only when that fails are their links followed, off the main thread.
    func relativePath(of url: URL) async -> String? {
        guard let draft else { return nil }
        let typedRoot = ProjectDraft.normalizedRoot(draft.rootPath)
        guard typedRoot.hasPrefix("/") else { return nil }
        let chosen = Project.standardizedRoot(url.path)
        if let relative = Self.relativePath(of: chosen, inRoot: Project.standardizedRoot(typedRoot)) { return relative }
        guard let root = await folders.resolvedPath(typedRoot), let target = await folders.resolvedPath(chosen) else { return nil }
        return Self.relativePath(of: target, inRoot: root)
    }

    private static func relativePath(of target: String, inRoot root: String) -> String? {
        if target == root { return "." }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard target.hasPrefix(prefix) else { return nil }
        return String(target.dropFirst(prefix.count))
    }

    /// Taken when the panel opens: the Tab at `tab` of the selected Pane, or
    /// with nil the repository of a Git Status Pane.
    func folderTarget(tab: Int?) -> ProjectEditorFolderTarget? {
        guard let draft else { return nil }
        let place: ProjectEditorFolderTarget.Place
        if let tab {
            let ids = selectedTabIDs
            guard ids.indices.contains(tab) else { return nil }
            place = .tab(ids[tab])
        } else {
            place = .repository(slot: selectedSlot, arrangement: takenArrangements)
        }
        return ProjectEditorFolderTarget(draftID: draft.id, identityResets: tabIdentityResets, place: place)
    }

    /// Where the target is now; nil when it is gone.
    private func place(of target: ProjectEditorFolderTarget) -> (slot: Int, tab: Int?)? {
        guard draft?.id == target.draftID, tabIdentityResets == target.identityResets else { return nil }
        switch target.place {
        case .tab(let id):
            for slot in panes.indices {
                if let index = tabIndex(slot: slot, tabID: id) { return (slot, index) }
            }
            return nil
        case .repository(let slot, let arrangement):
            guard arrangement == takenArrangements, panes.indices.contains(slot), panes[slot].kind == .gitStatus else { return nil }
            return (slot, nil)
        }
    }

    /// The chooser's answer. Tests await `folderChoice`.
    func chooseDirectory(_ url: URL, for target: ProjectEditorFolderTarget) {
        folderChoice = Task { await applyChosenDirectory(url, for: target) }
    }

    /// The folder chooser for a Tab or repository is limited to the root.
    /// Returns false, and says why, for a folder outside it. Does nothing when
    /// the root has changed or the target is gone by the time it is known.
    @discardableResult
    func applyChosenDirectory(_ url: URL, for target: ProjectEditorFolderTarget) async -> Bool {
        guard place(of: target) != nil else { return false }
        let root = draft?.rootPath
        let relative = await relativePath(of: url)
        guard draft?.rootPath == root, let place = place(of: target) else { return false }
        guard let relative else {
            saveError = String(localized: "Choose a folder inside the Project's root folder.", comment: "Project Editor: a folder chooser result outside the root")
            return false
        }
        saveError = nil
        // Choosing the same folder is still a choice.
        if let tab = place.tab {
            draft?.captureNotes[.tabDirectory(slot: place.slot, tab: tab)] = nil
            draft?.capturedFolders.release(.tabDirectory(slot: place.slot, tab: tab))
            setTabDirectory(slot: place.slot, tab, relative)
        } else {
            draft?.captureNotes[.repository(slot: place.slot)] = nil
            draft?.capturedFolders.release(.repository(slot: place.slot))
            setRepositoryPath(slot: place.slot, relative)
        }
        return true
    }

    // MARK: - Save, open, revert, delete

    /// Writes the edited Project to the store, with what was stored since the
    /// draft loaded in every group the draft left alone. Nil, with
    /// `saveError`, the field messages or `pendingConflict` showing why, when
    /// it did not.
    @discardableResult
    func save() -> Project? {
        let saved = save(then: nil)
        showConflictQuestion()
        return saved
    }

    /// `navigation` waits in `pendingConflict` when Save has to ask, which it
    /// doesn't for the question answered with Keep Mine (`accepted`).
    /// `isSecondTry` when the Project changed under the first one.
    private func save(
        then navigation: ProjectEditorNavigation?, accepting accepted: ProjectEditorConflict? = nil, isSecondTry: Bool = false
    ) -> Project? {
        // A question was about a stored Project.
        let wasStored = accepted != nil || (self.draft.map { store.project(id: $0.id) != nil } ?? false)
        // Before anything reads the stored Project: what another copy, a
        // program or another Mac saved is then rebased on, and not overwritten.
        store.retryLoadIfNeeded()
        store.mergeRemote()
        // Before the checks, since the stored name may be the one that clashes now.
        if rebaseOnStored() { showsStoredChanges = true }
        guard let draft else { return nil }
        if wasStored, isNewDraft { return stopForDeletion() }
        // A name that arrives after this would be an edit of the saved Project.
        nameCheck?.cancel()
        nameCheck = nil
        let (source, merged) = (draft.sessionSource, draft.mergedSource)
        guard validationIssues.isEmpty else {
            saveError = String(localized: "Fix the highlighted fields before saving.", comment: "Project Editor")
            return nil
        }
        if !isDirty, !isNewDraft, let unchanged = store.project(id: draft.id) {
            saveError = nil
            return unchanged
        }
        let project = draft.makeProject()
        let previous = store.project(id: draft.id)
        if let question = currentQuestion(navigation: navigation), accepted.map({ question.isSameQuestion(as: $0) }) != true {
            saveError = nil
            pendingConflict = question
            return nil
        }
        do {
            guard try writingStore({ try store.upsert(project, replacing: previous) }) else {
                if previous != nil, isNewDraft { return stopForDeletion() }
                guard isSecondTry else { return save(then: navigation, accepting: accepted, isSecondTry: true) }
                saveError = String(localized: "This Project was changed somewhere else while it was being saved. Save again.", comment: "Project Editor")
                return nil
            }
        } catch let error as ProjectStoreError {
            saveError = Self.message(for: error)
            return nil
        } catch let error as ProjectSyncError {
            saveError = error.localizedDescription
            return nil
        } catch {
            logger.error("project save failed: \(error.localizedDescription, privacy: .public)")
            saveError = String(localized: "Could not save the Project: \(error.localizedDescription)", comment: "Project Editor")
            return nil
        }
        let stored = store.project(id: project.id) ?? project
        let slot = selectedSlot
        let review = review
        self.review = nil
        load(stored)
        selectedSlot = min(slot, max(stored.layout.paneCount - 1, 0))
        if let source {
            sessionSourceSaved(source, previous, stored)
        } else if let merged {
            mergedSourceSaved(merged, previous, stored)
        } else {
            projectSaved(previous, stored)
        }
        review?.end(.saved(stored))
        return stored
    }

    /// The stored Project went away under a Save. The draft stays, as one that
    /// the next Save adds again; `notice` says so.
    private func stopForDeletion() -> Project? {
        saveError = nil
        return nil
    }

    /// A write, failed or not, may have read what another program saved.
    private func writingStore<Result>(_ write: () throws -> Result) throws -> Result {
        isWritingStore = true
        do {
            let result = try write()
            isWritingStore = false
            projectStoreDidChange()
            return result
        } catch {
            isWritingStore = false
            projectStoreDidChange()
            throw error
        }
    }

    /// Nil when nothing is in conflict.
    private func currentQuestion(navigation: ProjectEditorNavigation?) -> ProjectEditorConflict? {
        let open = openConflicts
        guard !open.isEmpty, let draft, let stored = store.project(id: draft.id) else { return nil }
        let source = conflictSource(draft)
        let layout = draft.makeProject().layout
        return ProjectEditorConflict(
            saved: ProjectDraft.normalized(stored), groups: open,
            lostCommands: Self.concernsCommands(open) ? stored.startupCommands(missingFrom: layout).map(\.command) : [],
            navigation: navigation, source: source,
            layoutLoss: source != .edits && open.contains(.layout) ? draft.layoutLoss(from: stored) : ProjectLayoutLoss())
    }

    /// Opens the stored Project through `openProject`. Unavailable while
    /// the draft has unsaved changes, so what opens is what the editor shows.
    func openSelected() {
        guard canOpen, let id = draft?.id else { return }
        openProject(id)
    }

    var offersOnServer: Bool { openOnServer != nil && onServerOffered() }

    /// A stored Project the list's Open on Server can open: not one whose
    /// draft has unsaved changes, since the open uses what is stored.
    func canOpenOnServer(_ id: UUID) -> Bool {
        guard store.project(id: id) != nil else { return false }
        return id != draft?.id || !isDirty
    }

    func openOnServer(_ id: UUID) {
        guard offersOnServer, canOpenOnServer(id) else { return }
        openOnServer?(id)
    }

    /// Throws away the draft's edits by reloading the stored Project.
    /// Nothing is written. A Project that was never saved has nothing to
    /// go back to and is left alone.
    func revert() {
        guard canRevert, let id = draft?.id, let project = store.project(id: id) else { return }
        load(project)
    }

    func requestDelete(_ id: UUID) {
        if id == draft?.id, isNewDraft {
            discardNewDraft()
        } else if store.project(id: id) != nil {
            pendingDeletion = id
        }
    }

    func cancelDeletion() { pendingDeletion = nil }

    func confirmDeletion() {
        guard let id = pendingDeletion else { return }
        pendingDeletion = nil
        let wasSelected = draft?.id == id
        let index = store.projects.firstIndex { $0.id == id }
        do {
            try writingStore { try store.delete(id: id) }
        } catch {
            logger.error("project delete failed: \(error.localizedDescription, privacy: .public)")
            saveError = String(localized: "Could not delete the Project: \(error.localizedDescription)", comment: "Project Editor")
            return
        }
        guard wasSelected else { return }
        let projects = store.projects
        if let index, let next = projects.indices.contains(index) ? projects[index] : projects.last {
            load(next)
        } else {
            discardNewDraft()
        }
    }

    private func discardNewDraft() {
        draft = nil
        baseline = nil
        forgetConflicts()
        endReview()
    }

    func moveProjects(from source: IndexSet, to destination: Int) {
        var ids = store.projects.map(\.id)
        let movable = IndexSet(source.filter { ids.indices.contains($0) })
        guard !movable.isEmpty else { return }
        ids.move(fromOffsets: movable, toOffset: min(destination, ids.count))
        do {
            try store.reorder(ids)
        } catch {
            logger.error("project reorder failed: \(error.localizedDescription, privacy: .public)")
            saveError = String(localized: "Could not reorder Projects: \(error.localizedDescription)", comment: "Project Editor")
        }
    }

    /// Moves a stored Project one place up (`-1`) or down (`+1`), for the
    /// context menu; dragging is the other way to reorder.
    func moveProject(_ id: UUID, by offset: Int) {
        guard let index = store.projects.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard store.projects.indices.contains(target) else { return }
        moveProjects(from: IndexSet(integer: index), to: offset > 0 ? target + 1 : target)
    }

    func canMoveProject(_ id: UUID, by offset: Int) -> Bool {
        guard let index = store.projects.firstIndex(where: { $0.id == id }) else { return false }
        return store.projects.indices.contains(index + offset)
    }

    var unreadableFilePath: String? { store.unreadableFilePath }

    /// What the main area shows when no draft is loaded.
    var placeholder: ProjectEditorPlaceholder? {
        guard draft == nil else { return nil }
        if let path = unreadableFilePath { return .unreadable(path) }
        return store.projects.isEmpty ? .noProjects : .browse
    }

    static func message(for error: ProjectStoreError) -> String {
        switch error {
        case .emptyName:
            String(localized: "Give the Project a name.", comment: "Project Editor validation")
        case .duplicateName(let name):
            String(localized: "Another Project is already named \u{201C}\(name)\u{201D}.", comment: "Project Editor validation; names are unique ignoring case")
        case .applicationSupportUnavailable, .noFileURL:
            String(localized: "Projects cannot be saved because their storage location is unavailable.", comment: "Project Editor")
        case .unknownProject:
            String(localized: "That Project no longer exists.", comment: "Project Editor")
        case .fileUnreadable(let path):
            String(localized: "Batty can't read your saved Projects, so this wasn't saved and they haven't been changed. Check that Batty can read \(path), then try again.", comment: "Project Editor: a save refused because projects.json can't be read")
        }
    }
}

extension ProjectEditorViewModel: ProjectStoreObserver {
    /// The stored Project may have changed: on another Mac, by the CLI, in the
    /// picker, or an image arrived. An unedited draft becomes the stored
    /// Project; an edited one keeps its edits and shows the rest.
    func projectStoreDidChange() {
        guard !isWritingStore else { return }
        if let id = pendingDeletion, store.project(id: id) == nil { pendingDeletion = nil }
        guard let id = draft?.id, draft?.base != nil else { return }
        guard store.project(id: id) != nil else {
            // Deleted elsewhere. Edits stay, as a Project that isn't stored.
            if !isDirty { discardNewDraft() }
            return
        }
        let changed = rebaseOnStored()
        if changed, isDirty { showsStoredChanges = true }
        // The one on screen stays; an answer to it is checked against this.
        if let conflict = pendingConflict, let current = currentQuestion(navigation: conflict.navigation), current != conflict {
            pendingConflict = current
        }
    }
}

extension ProjectEditorViewModel {
    /// What a question or notice calls the groups, each once, in a fixed order.
    static func names(of groups: Set<ProjectRebaseGroup>) -> [String] {
        var parts = Set<Int>()
        for group in groups {
            let part = switch group {
            case .name: 0
            case .root: 1
            case .color: 2
            case .symbol: 3
            case .remote: 4
            case .theme: 5
            case .background: 6
            case .layout, .paneHidden, .repository, .logs, .unrecognizedPane: 7
            case .tabTitle: 8
            case .tabFolderAndCommand: 9
            case .paneBackground, .tabBackground: 10
            case .shared, .runStartupCommandsOnOpen, .notificationsMuted, .paneListExpanded: 11
            }
            parts.insert(part)
        }
        let names = [
            String(localized: "the name", comment: "Project Editor: a part of a Project that was changed in two places, in a list"),
            String(localized: "the folder", comment: "Project Editor: a part of a Project that was changed in two places, in a list"),
            String(localized: "the color", comment: "Project Editor: a part of a Project that was changed in two places, in a list"),
            String(localized: "the symbol", comment: "Project Editor: a part of a Project that was changed in two places, in a list"),
            String(localized: "the server", comment: "Project Editor: a part of a Project that was changed in two places, in a list"),
            String(localized: "the Theme", comment: "Project Editor: a part of a Project that was changed in two places, in a list"),
            String(localized: "the background", comment: "Project Editor: a part of a Project that was changed in two places, in a list"),
            String(localized: "the layout with its Tabs", comment: "Project Editor: a part of a Project that was changed in two places, in a list"),
            String(localized: "a Tab's title", comment: "Project Editor: a part of a Project that was changed in two places, in a list"),
            String(localized: "a Tab's folder and startup command", comment: "Project Editor: a part of a Project that was changed in two places, in a list"),
            String(localized: "the background of a Pane or Tab", comment: "Project Editor: a part of a Project that was changed in two places, in a list"),
            String(localized: "another setting", comment: "Project Editor: a part of a Project that was changed in two places, in a list"),
        ]
        return parts.sorted().map { names[$0] }
    }

    static func message(for notice: ProjectEditorNotice) -> String {
        switch notice {
        case .changed:
            String(localized: "This Project was changed somewhere else. Those changes are shown here together with yours.", comment: "Project Editor: the line above the header of an edited Project")
        case .conflict(let groups):
            String(localized: "The saved Project has changed too, and differs in: \(names(of: groups).formatted(.list(type: .and))). Save asks which to keep.", comment: "Project Editor: the line above the header; the argument is a list such as: the name and the color")
        case .deleted:
            String(localized: "This Project was deleted somewhere else. Save to add it again.", comment: "Project Editor: the line above the header of an edited Project")
        case .changedSinceOpened:
            String(localized: "This Project was changed after this Session was opened. Those changes are kept, together with this Session\u{2019}s.", comment: "Project Editor: the line above the header of an Update Project")
        case .conflictSinceOpened([.layout]):
            String(localized: "This Project was changed after this Session was opened, and this Session\u{2019}s layout was changed too. Saving asks which to keep.", comment: "Project Editor: the line above the header of an Update Project")
        case .conflictSinceOpened(let groups):
            String(localized: "This Project was changed after this Session was opened, and differs in: \(names(of: groups).formatted(.list(type: .and))). Saving asks which to keep.", comment: "Project Editor: the line above the header of an Update Project; the argument is a list such as: the name and the color")
        case .unknownSession:
            String(localized: "The saved Project has Panes or Tabs that this Session doesn\u{2019}t have, and Batty can\u{2019}t tell which of them is newer. Saving asks which to keep.", comment: "Project Editor: the line above the header of an Update Project")
        case .tabsNotReopened:
            String(localized: "Some of this Session\u{2019}s Tabs weren\u{2019}t reopened, because Remote Terminals was off when Batty started. Saving asks which layout to keep.", comment: "Project Editor: the line above the header of an Update Project")
        case .tabsNotSaved:
            String(localized: "Some of this Session\u{2019}s Tabs weren\u{2019}t reopened, because their terminals had ended or hadn\u{2019}t started when Batty quit. Saving asks which layout to keep.", comment: "Project Editor: the line above the header of an Update Project")
        case .rearranged:
            String(localized: "This Project\u{2019}s Panes or Tabs were changed while it was running. Saving asks which layout to keep.", comment: "Project Editor: the line above the header of an Update Project")
        }
    }

    static func title(for conflict: ProjectEditorConflict) -> String {
        switch conflict.source {
        case .edits:
            String(localized: "\u{201C}\(conflict.projectName)\u{201D} has changed since you started editing", comment: "Project Editor: title of the question Save asks when the same thing was changed in two places")
        case .olderSession:
            String(localized: "\u{201C}\(conflict.projectName)\u{201D} has changed since this Session was opened", comment: "Project Editor: title of the question Save asks for an Update Project from a Session older than the Project")
        case .unknownSession, .rearranged:
            String(localized: "\u{201C}\(conflict.projectName)\u{201D} has a different layout than this Session", comment: "Project Editor: title of the question Save asks for an Update Project from a Session that Batty can't compare, or from one of a running Project that was rearranged")
        case .tabsNotReopened, .tabsNotSaved:
            String(localized: "\u{201C}\(conflict.projectName)\u{201D} has Tabs that weren\u{2019}t reopened in this Session", comment: "Project Editor: title of the question Save asks for an Update Project from a Session whose remote Tabs weren't reopened")
        }
    }

    static func message(for conflict: ProjectEditorConflict) -> String {
        var parts: [String] = []
        var changed = conflict.groups
        if conflict.source == .tabsNotReopened {
            parts.append(String(localized: "Some of this Session\u{2019}s Tabs weren\u{2019}t reopened, because Remote Terminals was off when Batty started.", comment: "Project Editor conflict question for an Update Project"))
            changed.remove(.layout)
        }
        if conflict.source == .tabsNotSaved {
            parts.append(String(localized: "Some of this Session\u{2019}s Tabs weren\u{2019}t reopened, because their terminals had ended or hadn\u{2019}t started when Batty quit.", comment: "Project Editor conflict question for an Update Project"))
            changed.remove(.layout)
        }
        if conflict.source == .rearranged {
            parts.append(String(localized: "The Panes or Tabs were changed while the Project was running, here or on another Mac.", comment: "Project Editor conflict question for an Update Project"))
            changed.remove(.layout)
        }
        if conflict.source == .unknownSession {
            parts.append(String(localized: "Batty can\u{2019}t tell whether this Session or the saved Project is newer.", comment: "Project Editor conflict question for an Update Project"))
        } else if !changed.isEmpty {
            parts.append(String(localized: "Changed both here and in the saved Project: \(names(of: changed).formatted(.list(type: .and))).", comment: "Project Editor conflict question; the argument is a list such as: the name and the color"))
        }
        if !conflict.layoutLoss.isEmpty {
            let what = conflict.layoutLoss.localizedSummary
            let line = if let names = conflict.layoutLoss.localizedTabNames {
                String(localized: "Keep Mine removes \(what) from the saved Project: \(names).", comment: "Project Editor conflict question; the arguments are such as: 1 Pane (Git Status) and 2 Tabs, and the Tabs' names in quotes")
            } else {
                String(localized: "Keep Mine removes \(what) from the saved Project.", comment: "Project Editor conflict question; the argument is such as: 1 Pane (Git Status) and 2 Tabs")
            }
            parts.append(line)
        }
        if !conflict.lostCommands.isEmpty {
            parts.append(String(localized: "Keep Mine removes these startup commands of the saved Project: \(quoted(conflict.lostCommands)).", comment: "Project Editor conflict question; the argument lists the commands in quotes"))
        }
        return parts.joined(separator: "\n\n")
    }

    /// Reads files, so it runs only when a Project loads or a Tab path changes.
    /// `fresh` reads every path again, as a load must.
    func refreshTabImageStates(fresh: Bool = false) {
        let paths = Set(draft?.makeProject().tabBackgroundImagePaths ?? [])
        var states: [String: BackgroundImageState] = [:]
        for path in paths {
            states[path] = (fresh ? nil : tabImageStates[path]) ?? backgrounds.map { $0.imageState(ofPath: path) } ?? BackgroundImageState.none
        }
        guard states != tabImageStates else { return }
        tabImageStates = states
    }

    private func tabIndex(slot: Int, tabID: UUID) -> Int? {
        tabIDs(slot: slot).firstIndex(of: tabID)
    }

    func tabBackground(slot: Int, tabID: UUID) -> TerminalBackgroundSettings? {
        guard let index = tabIndex(slot: slot, tabID: tabID) else { return nil }
        return panes[slot].tabs[index].background
    }

    /// Writes nothing when the Tab has been removed since the sheet opened. A
    /// newly chosen path is copied into the Project folder, as the Project's is.
    /// `removingImage` also gives up one that isn't on this Mac.
    func setTabBackground(slot: Int, tabID: UUID, _ newValue: TerminalBackgroundSettings?, removingImage: Bool = false) {
        guard let current = draft, let index = tabIndex(slot: slot, tabID: tabID),
              panes[slot].kind == .terminal
        else { return }
        let field = ProjectEditorField.tabBackground(slot: slot, tab: index)
        let existing = panes[slot].tabs[index].background
        var value = newValue
        var adoptFailed = false
        if let backgrounds, let path = value?.imagePath, path != existing?.imagePath,
           !(baseline?.allBackgroundImagePaths.contains(path) ?? false) {
            let adopted = backgrounds.adopt(path: path)
            adoptFailed = adopted == nil
            value = value?.withImagePath(adopted)
        }
        let note = adoptFailed
            ? String(localized: "That image could not be copied, so this Tab has no image. Choose it again.", comment: "Project Editor: a Tab background image could not be copied into the Project")
            : nil
        let existingImage = panes[slot].tabs[index].image
        let image: ProjectTabImage? = if value == nil || (removingImage && value?.imagePath == nil) {
            nil
        } else if value?.imagePath == existing?.imagePath {
            existingImage
        } else {
            Self.tabImage(forPath: value?.imagePath, keeping: existingImage, previousPath: existing?.imagePath, identity: tabImageIdentity)
        }
        guard value != existing || image != existingImage || note != current.captureNotes[field] else { return }
        if value != existing || image != existingImage {
            draft?.layout.root = current.layout.root.mappingPanes { paneSlot, pane in
                guard paneSlot == slot, pane.tabs.indices.contains(index) else { return pane }
                var edited = pane
                edited.tabs[index].background = value
                edited.tabs[index].image = image
                return edited
            }
        }
        if note != current.captureNotes[field] { draft?.captureNotes[field] = note }
        if value?.imagePath != existing?.imagePath { refreshTabImageStates() }
    }

    /// Without an identity source, an image is named by its digest.
    static func tabImage(forPath path: String?, keeping: ProjectTabImage?, previousPath: String?, identity: TabImageIdentity?) -> ProjectTabImage? {
        if let identity { return identity.identity(forPath: path, keeping: keeping, previousPath: previousPath) }
        guard let path else { return nil }
        if let keeping, let previousPath, TerminalBackgroundImageImporter.digest(ofPath: previousPath) == TerminalBackgroundImageImporter.digest(ofPath: path) {
            return keeping
        }
        return ProjectTabImage.derive(path: path, hostedRecords: [], cacheEntries: [])
    }

    func projectTabBackgroundTarget(slot: Int, tabID: UUID) -> ProjectTabBackgroundTarget {
        ProjectTabBackgroundTarget(model: self, slot: slot, tabID: tabID)
    }

    func projectTabBackgroundScope(slot: Int) -> BackgroundOverrideScope {
        .projectTab(followsPane: panes.indices.contains(slot) && panes[slot].background != nil, projectHasBackground: draft?.background != nil)
    }

    func projectPaneBackgroundScope() -> BackgroundOverrideScope {
        .projectPane(projectHasBackground: draft?.background != nil)
    }

    func projectPaneBackgroundTarget(slot: Int) -> ProjectPaneBackgroundTarget {
        ProjectPaneBackgroundTarget(model: self, slot: slot)
    }

    func paneBackground(slot: Int) -> TerminalBackgroundSettings? {
        guard panes.indices.contains(slot), panes[slot].kind == .terminal else { return nil }
        return panes[slot].background
    }

    /// Like the runtime Pane gear, a write here replaces the Tabs' own values
    /// in this Pane. A newly chosen path is copied into the Project folder.
    /// `removingImage` also gives up one that isn't on this Mac.
    func setPaneBackground(slot: Int, _ newValue: TerminalBackgroundSettings?, removingImage: Bool = false) {
        guard let current = draft, panes.indices.contains(slot), panes[slot].kind == .terminal else { return }
        let field = ProjectEditorField.paneBackground(slot: slot)
        let pane = panes[slot]
        let existing = pane.background
        var value = newValue
        var adoptFailed = false
        if let backgrounds, let path = value?.imagePath, path != existing?.imagePath,
           !(baseline?.allBackgroundImagePaths.contains(path) ?? false) {
            let adopted = backgrounds.adopt(path: path)
            adoptFailed = adopted == nil
            value = value?.withImagePath(adopted)
        }
        let note = adoptFailed
            ? String(localized: "That image could not be copied, so this Pane has no image. Choose it again.", comment: "Project Editor: a Pane background image could not be copied into the Project")
            : nil
        // Seeded from a Tab's value, the Pane keeps that Tab's identity, so a
        // hosted image stays hosted.
        let levels = [ProjectBackgroundEntry(background: existing, image: pane.image)]
            + pane.tabs.map { ProjectBackgroundEntry(background: $0.background, image: $0.image) }
        let sameImage = levels.first { $0.image != nil && $0.background?.imagePath != nil && $0.background?.imagePath == value?.imagePath }?.image
        // One that isn't on this Mac has no path to find it by. The sheet
        // starts from the active Tab's value.
        let activeIndex = pane.activeTab.flatMap { pane.tabs.indices.contains($0) ? $0 : nil } ?? 0
        let active = pane.tabs.indices.contains(activeIndex) ? pane.tabs[activeIndex] : nil
        let shown = active?.background != nil ? ProjectBackgroundEntry(background: active?.background, image: active?.image) : levels[0]
        let image: ProjectTabImage? = if value == nil || (removingImage && value?.imagePath == nil) {
            nil
        } else if value?.imagePath == nil {
            shown.background?.imagePath == nil && !adoptFailed ? shown.image : nil
        } else if let sameImage {
            sameImage
        } else {
            Self.tabImage(forPath: value?.imagePath, keeping: pane.image, previousPath: existing?.imagePath, identity: tabImageIdentity)
        }
        let tabsHaveValues = pane.tabs.contains { $0.background != nil }
        guard value != existing || image != pane.image || tabsHaveValues || note != current.captureNotes[field] else { return }
        if value != existing || image != pane.image || tabsHaveValues {
            draft?.layout.root = current.layout.root.mappingPanes { paneSlot, pane in
                guard paneSlot == slot else { return pane }
                var edited = pane
                edited.background = value
                edited.image = value == nil ? nil : image
                for index in edited.tabs.indices {
                    edited.tabs[index].background = nil
                    edited.tabs[index].image = nil
                }
                return edited
            }
        }
        if note != current.captureNotes[field] { draft?.captureNotes[field] = note }
        refreshTabImageStates()
    }

    /// The images of a Pane (without `tabID`) or one of its Tabs, for Cancel.
    fileprivate func image(slot: Int, tabID: UUID? = nil) -> ProjectTabImage? {
        guard panes.indices.contains(slot) else { return nil }
        guard let tabID else { return panes[slot].image }
        return tabIndex(slot: slot, tabID: tabID).flatMap { panes[slot].tabs[$0].image }
    }

    /// The image that a Tab or Pane which stops following takes over from the
    /// level that `shown` comes from. Nil unless its file isn't on this Mac.
    fileprivate func waitedImage(from shown: EffectiveBackground, slot: Int) -> ProjectTabImage? {
        guard shown.value.imagePath == nil else { return nil }
        return switch shown.source {
        case .pane: image(slot: slot)
        case .project: .ofProject(sharedImage: draft?.sharedImage, path: nil, identity: nil)
        case .tab, .session, .settings: nil
        }
    }

    /// The background was put back, or taken over from the level it followed,
    /// and this is the image it had, which may have arrived meanwhile.
    fileprivate func putBackImage(_ image: ProjectTabImage?, slot: Int, tabID: UUID? = nil) {
        guard let image, let current = draft, panes.indices.contains(slot), panes[slot].kind == .terminal else { return }
        let index = tabID.flatMap { tabIndex(slot: slot, tabID: $0) }
        guard tabID == nil || index != nil else { return }
        let arrived = baseline?.layout.backgroundEntries.first { $0.image == image && $0.background?.imagePath != nil }?.background?.imagePath
        let root = current.layout.root.mappingPanes { paneSlot, pane in
            guard paneSlot == slot else { return pane }
            var edited = pane
            if let index {
                guard let background = pane.tabs[index].background else { return pane }
                edited.tabs[index].image = image
                edited.tabs[index].background = background.withImagePath(background.imagePath ?? arrived)
            } else if let background = pane.background {
                edited.image = image
                edited.background = background.withImagePath(background.imagePath ?? arrived)
            }
            return edited
        }
        guard root != current.layout.root else { return }
        draft?.layout.root = root
        refreshTabImageStates()
    }
}

/// The sheet's target for one Tab of the draft. Holds no state of its own, so
/// building one in `body` writes nothing.
@MainActor
final class ProjectTabBackgroundTarget: BackgroundOverrideHolder {
    weak var model: ProjectEditorViewModel?
    let slot: Int
    let tabID: UUID

    init(model: ProjectEditorViewModel, slot: Int, tabID: UUID) {
        self.model = model
        self.slot = slot
        self.tabID = tabID
    }

    var backgroundOverride: TerminalBackgroundSettings? { model?.tabBackground(slot: slot, tabID: tabID) }

    func setBackgroundOverride(_ newOverride: TerminalBackgroundSettings?) {
        model?.setTabBackground(slot: slot, tabID: tabID, newOverride)
    }

    func customizeBackground(from shown: EffectiveBackground) {
        let waited = model?.waitedImage(from: shown, slot: slot)
        setBackgroundOverride(shown.value)
        model?.putBackImage(waited, slot: slot, tabID: tabID)
    }

    var missingImageName: String? {
        guard let own = backgroundOverride, own.imagePath == nil else { return nil }
        return model?.image(slot: slot, tabID: tabID)?.name
    }

    func removeBackgroundImage(from shown: TerminalBackgroundSettings) {
        model?.setTabBackground(slot: slot, tabID: tabID, shown.withImagePath(nil), removingImage: true)
    }

    func pendingSnapshot() -> BackgroundPendingSnapshot {
        BackgroundPendingSnapshot(tabs: model?.image(slot: slot, tabID: tabID).map { [tabID: $0] } ?? [:])
    }

    func cancelRestore(_ value: TerminalBackgroundSettings?, replaced: [UUID: TerminalBackgroundSettings], pending: BackgroundPendingSnapshot) {
        setBackgroundOverride(value)
        model?.putBackImage(pending.tabs[tabID], slot: slot, tabID: tabID)
    }

    func effectiveBackground(appWide: TerminalBackgroundSettings) -> EffectiveBackground {
        .first([(backgroundOverride, .tab), (model?.paneBackground(slot: slot), .pane), (model?.draft?.background, .project)], appWide: appWide)
    }

    func isSavedImagePath(_ path: String) -> Bool { model?.isSavedImagePath(path) ?? false }
}

/// The sheet's target for one Pane of the draft, matching the runtime Pane
/// gear: customized while the Pane or any Tab in it has a value, showing the
/// active Tab's, and a write replaces the Tabs' own values.
@MainActor
final class ProjectPaneBackgroundTarget: BackgroundOverrideHolder {
    weak var model: ProjectEditorViewModel?
    let slot: Int
    /// An image import can end after the Panes changed places.
    private let arrangement: Int

    init(model: ProjectEditorViewModel, slot: Int) {
        self.model = model
        self.slot = slot
        arrangement = model.takenArrangements
    }

    private var pane: ProjectPane? {
        guard let panes = model?.panes, panes.indices.contains(slot) else { return nil }
        return panes[slot]
    }

    var backgroundOverride: TerminalBackgroundSettings? { model?.paneBackground(slot: slot) }

    var isCustomized: Bool {
        guard let pane else { return false }
        return pane.background != nil || pane.tabs.contains { $0.background != nil }
    }

    func setBackgroundOverride(_ newOverride: TerminalBackgroundSettings?) {
        guard let model, model.takenArrangements == arrangement else { return }
        model.setPaneBackground(slot: slot, newOverride)
    }

    func customizeBackground(from shown: EffectiveBackground) {
        guard let model, model.takenArrangements == arrangement else { return }
        let waited = model.waitedImage(from: shown, slot: slot)
        setBackgroundOverride(shown.value)
        model.putBackImage(waited, slot: slot)
    }

    var missingImageName: String? {
        guard let pane else { return nil }
        let index = pane.activeTab.flatMap { pane.tabs.indices.contains($0) ? $0 : nil } ?? 0
        let tab = pane.tabs.indices.contains(index) ? pane.tabs[index] : nil
        let (own, image) = tab?.background != nil ? (tab?.background, tab?.image) : (pane.background, pane.image)
        return own != nil && own?.imagePath == nil ? image?.name : nil
    }

    func removeBackgroundImage(from shown: TerminalBackgroundSettings) {
        guard let model, model.takenArrangements == arrangement else { return }
        model.setPaneBackground(slot: slot, shown.withImagePath(nil), removingImage: true)
    }

    func pendingSnapshot() -> BackgroundPendingSnapshot {
        guard let model else { return .empty }
        let tabs = model.tabIDs(slot: slot).compactMap { id in model.image(slot: slot, tabID: id).map { (id, $0) } }
        return BackgroundPendingSnapshot(pane: model.image(slot: slot), tabs: Dictionary(tabs, uniquingKeysWith: { first, _ in first }))
    }

    func cancelRestore(_ value: TerminalBackgroundSettings?, replaced: [UUID: TerminalBackgroundSettings], pending: BackgroundPendingSnapshot) {
        setBackgroundOverride(value)
        if !replaced.isEmpty { restoreReplacedOverrides(replaced) }
        guard let model, model.takenArrangements == arrangement else { return }
        model.putBackImage(pending.pane, slot: slot)
        for id in model.tabIDs(slot: slot) { model.putBackImage(pending.tabs[id], slot: slot, tabID: id) }
    }

    func effectiveBackground(appWide: TerminalBackgroundSettings) -> EffectiveBackground {
        let tabs = pane?.tabs ?? []
        let active = pane?.activeTab.flatMap { tabs.indices.contains($0) ? $0 : nil } ?? 0
        let tab = tabs.indices.contains(active) ? tabs[active].background : nil
        return .first([(tab, .tab), (pane?.background, .pane), (model?.draft?.background, .project)], appWide: appWide)
    }

    var narrowerLevelsNote: String? {
        guard let pane, pane.tabs.contains(where: { $0.background != nil }) else { return nil }
        return String(localized: "Tabs in this Pane have their own backgrounds. A change here replaces them.")
    }

    func isSavedImagePath(_ path: String) -> Bool { model?.isSavedImagePath(path) ?? false }

    func replacedOverrides() -> [UUID: TerminalBackgroundSettings] {
        guard let model, let pane else { return [:] }
        var result: [UUID: TerminalBackgroundSettings] = [:]
        for (id, tab) in zip(model.tabIDs(slot: slot), pane.tabs) {
            if let own = tab.background { result[id] = own }
        }
        return result
    }

    func restoreReplacedOverrides(_ overrides: [UUID: TerminalBackgroundSettings]) {
        guard let model else { return }
        for id in model.tabIDs(slot: slot) {
            if let own = overrides[id] { model.setTabBackground(slot: slot, tabID: id, own) }
        }
    }
}

extension ProjectEditorViewModel: BackgroundOverrideHolder {
    var backgroundOverride: TerminalBackgroundSettings? { draft?.background }

    /// A newly chosen path is copied into the Project folder, because the sheet
    /// seeds Custom from the app-wide value, whose copy the app-wide cleanup can
    /// delete. The baseline's own path stays as it is, so Cancel over a bad
    /// stored path leaves the draft clean. A slider edit keeps the path, so it
    /// reads no file.
    func setBackgroundOverride(_ newOverride: TerminalBackgroundSettings?) {
        guard let current = draft else { return }
        var value = newOverride
        var adoptFailed = false
        if let backgrounds, let path = value?.imagePath,
           path != current.background?.imagePath, path != baseline?.background?.imagePath {
            let adopted = backgrounds.adopt(path: path)
            adoptFailed = adopted == nil
            value = value?.withImagePath(adopted)
        }
        let note = adoptFailed
            ? String(localized: "That image could not be copied, so this Project has no image. Choose it again.", comment: "Project Editor: a background image could not be copied into the Project")
            : nil
        guard value != current.background || note != current.captureNotes[.background] else { return }
        if value != current.background { draft?.background = value }
        if note != current.captureNotes[.background] { draft?.captureNotes[.background] = note }
        if value?.imagePath != current.background?.imagePath {
            backgroundImageState = imageState(of: value)
        }
    }

    var missingImageName: String? {
        guard let own = draft?.background, own.imagePath == nil, case .named(_, let name)? = draft?.sharedImage else { return nil }
        return name
    }

    func removeBackgroundImage(from shown: TerminalBackgroundSettings) {
        // A published removal stays one, for a Mac that hasn't seen it yet.
        if draft?.sharedImage?.digest != nil { draft?.sharedImage = nil }
        setBackgroundOverride(shown.withImagePath(nil))
    }

    func pendingSnapshot() -> BackgroundPendingSnapshot { BackgroundPendingSnapshot(sharedImage: draft?.sharedImage) }

    func cancelRestore(_ value: TerminalBackgroundSettings?, replaced: [UUID: TerminalBackgroundSettings], pending: BackgroundPendingSnapshot) {
        setBackgroundOverride(value)
        if draft != nil, draft?.sharedImage == nil, let image = pending.sharedImage { draft?.sharedImage = image }
    }

    func effectiveBackground(appWide: TerminalBackgroundSettings) -> EffectiveBackground {
        .first([(backgroundOverride, .project)], appWide: appWide)
    }

    func isSavedImagePath(_ path: String) -> Bool {
        baseline?.allBackgroundImagePaths.contains(path) ?? false
    }

    /// The store has already cleared the saved Project, so the baseline follows
    /// it and a clean editor stays clean. If only the draft named the image,
    /// the user's edit is what changed, so it gets a note.
    func backgroundImageWasRemoved(digest: String) {
        func names(_ settings: TerminalBackgroundSettings?) -> Bool {
            settings?.imagePath.flatMap(TerminalBackgroundImageImporter.digest(ofPath:)) == digest
        }
        let baselineNamed = names(baseline?.background)
        let draftNamed = names(draft?.background)
        if baselineNamed {
            let cleared = baseline?.background?.withImagePath(nil)
            baseline?.background = cleared
        }
        tabBackgroundImageWasRemoved(names: names)
        guard draftNamed else { return }
        let cleared = draft?.background?.withImagePath(nil)
        draft?.background = cleared
        backgroundImageState = .none
        if !baselineNamed {
            draft?.captureNotes[.background] = String(localized: "The image you chose was removed, so this Project has no image.", comment: "Project Editor: the draft's background image was removed in the Background Images picker")
        }
    }

    private func tabBackgroundImageWasRemoved(names: (TerminalBackgroundSettings?) -> Bool) {
        func clear(_ settings: TerminalBackgroundSettings) -> TerminalBackgroundSettings? {
            names(settings) ? settings.withImagePath(nil) : settings
        }
        if let baseline, baseline.tabBackgroundImagePaths.contains(where: { names(TerminalBackgroundSettings(imagePath: $0)) }) {
            self.baseline?.layout = baseline.layout.mappingTabBackgrounds(clear)
        }
        guard let draft, draft.layout.backgroundEntries.contains(where: { names($0.background) }) else { return }
        let baselineTabs = self.baseline?.layout.panes.map(\.tabs) ?? []
        var notes: [ProjectEditorField] = []
        let baselinePanes = self.baseline?.layout.panes ?? []
        let root = draft.layout.root.mappingPanes { slot, pane in
            var edited = pane
            if names(pane.background) {
                edited.background = pane.background?.withImagePath(nil)
                let stored = baselinePanes.indices.contains(slot) ? baselinePanes[slot].background : nil
                if stored != edited.background { notes.append(.paneBackground(slot: slot)) }
            }
            for index in pane.tabs.indices where names(pane.tabs[index].background) {
                edited.tabs[index].background = pane.tabs[index].background?.withImagePath(nil)
                let stored = baselineTabs.indices.contains(slot) && baselineTabs[slot].indices.contains(index) ? baselineTabs[slot][index].background : nil
                if stored != edited.tabs[index].background { notes.append(.tabBackground(slot: slot, tab: index)) }
            }
            return edited
        }
        self.draft?.layout.root = root
        for field in notes {
            self.draft?.captureNotes[field] = if case .paneBackground = field {
                String(localized: "The image you chose was removed, so this Pane has no image.", comment: "Project Editor: a Pane's background image was removed in the Background Images picker")
            } else {
                String(localized: "The image you chose was removed, so this Tab has no image.", comment: "Project Editor: a Tab's background image was removed in the Background Images picker")
            }
        }
        refreshTabImageStates()
    }

    /// A Tab image was found or arrived. The baseline follows the store and a
    /// clean editor stays clean; a draft Tab still waiting for it gets it.
    func tabImageArrived(projectID: UUID, identity: ProjectTabImage, path: String) {
        guard let draft, draft.id == projectID, let baseline, baseline.id == projectID else { return }
        giveArrivedImage(at: path) { $0 == identity }
    }

    private func giveArrivedImage(at path: String, where matches: (ProjectTabImage) -> Bool) {
        guard let draft, let baseline else { return }
        func apply(_ layout: ProjectLayout) -> ProjectLayout {
            layout.mappingBackgroundEntries { entry in
                guard let image = entry.image, matches(image), let background = entry.background, background.imagePath == nil else { return entry }
                var entry = entry
                entry.background = background.withImagePath(path)
                return entry
            }
        }
        let newBaseline = apply(baseline.layout)
        if newBaseline != baseline.layout { self.baseline?.layout = newBaseline }
        let newDraft = apply(draft.layout)
        guard newDraft != draft.layout else { return }
        self.draft?.layout = newDraft
        refreshTabImageStates()
    }

    /// The user doesn't want the waiting image. Any earlier image goes with it,
    /// because a Save would otherwise publish that one instead of a removal.
    func declineSharedImage() {
        guard let background = draft?.background else { return }
        draft?.sharedImage = nil
        draft?.background = background.withImagePath(nil)
        backgroundImageState = .none
    }

    /// The store has already recorded the path, so the baseline follows it and a
    /// clean editor stays clean. A draft whose background the user has edited
    /// keeps its image. A Pane or Tab that took the wait over gets it either way.
    /// What arrived is the stored Project's image. An Update draft in conflict
    /// with it can wait for another one.
    func sharedImageArrived(projectID: UUID, path: String) {
        guard let digest = store.project(id: projectID)?.sharedImage?.digest else { return }
        guard let draft, draft.id == projectID, let baseline, baseline.id == projectID else { return }
        giveArrivedImage(at: path) { $0.digest == digest }
        guard baseline.sharedImage?.digest == digest else { return }
        let earlier = baseline.background?.imagePath
        self.baseline?.background = baseline.background?.withImagePath(path)
        guard draft.background?.imagePath == earlier, draft.sharedImage == baseline.sharedImage,
              let background = draft.background
        else { return }
        self.draft?.background = background.withImagePath(path)
        backgroundImageState = imageState(of: self.draft?.background)
    }
}
