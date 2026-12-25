// HostLayoutSnapshot.swift

import BelfryProtocol
import CoreGraphics
import Foundation
import HostProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostLayoutSnapshot")

/// The terminal layout Batty restores at launch when BattyHost keeps the
/// Terminal Sessions (#0696, decision 4): every Window, Session, split and Tab,
/// with each Tab's id, which is also its Terminal Session's id in the helper,
/// and each Session's pending Reminder (#0808). Pure Codable values, read and written only while the flag and the opt-in
/// are both on.
///
/// `windows` holds local terminal Panes only, the shape every earlier build
/// reads. Git Status, Process Status and System Metrics Panes go in a second
/// copy, `windowsWithViews`, written only when it differs: an older build
/// ignores that key and restores the terminals as before, rather than
/// rebuilding each view Pane as a new shell. A view Pane that reads a server
/// isn't captured, so it never comes back reading this Mac.
///
/// Remote Tabs go only in a third, fullest copy, `windowsWithRemote` (#0847),
/// also written only when it differs: a build that reads only the first two
/// never sees a remote record, so it can't rebuild one as a local shell. A
/// restore reads the fullest copy there is (`restorable`).
///
/// View Panes that read a server go only in that fullest copy too, under the
/// kind `remoteViewKind`, which no `PaneContentKind` matches, with their real
/// kind and the server's key pin in `remoteView` (#0880). A build that reads
/// the remote copy but not `remoteView` drops such a Pane rather than
/// rebuilding it as a view of this Mac.
///
/// An LM Studio Dashboard and a Pane of a kind this Batty doesn't know or
/// offer (#1223) go only in a fourth copy, `windowsWithAllPanes`, written only
/// when it differs. A build without it drops a Session from the remote copy
/// when it finds a Pane there that it can neither build nor hold back, and with
/// it the Session's remote Tabs. So it must never see these.
///
/// Every field added after schema 1 is optional, so a file written before it
/// still decodes, and an older Batty ignores the keys it doesn't know.
public nonisolated struct HostLayoutSnapshot: Codable, Sendable, Equatable {
    static let currentSchema = 1

    struct Rect: Codable, Sendable, Equatable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double

        init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        init(_ rect: CGRect) {
            self.init(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height)
        }

        var cgRect: CGRect {
            CGRect(x: x, y: y, width: width, height: height)
        }
    }

    struct Window: Codable, Sendable, Equatable {
        var id: UUID
        var frame: Rect?
        var sessions: [Session]
        var selectedSessionID: UUID?
    }

    struct Session: Codable, Sendable, Equatable {
        var id: UUID
        var title: String
        var titleOverride: Bool
        var colorIndex: Int
        var colorOverride: Bool
        var notificationsMuted: Bool
        var isPaneListExpanded: Bool
        var focusedPaneID: UUID?
        var layout: Node
        /// The Project the Session was opened from. Restore keeps it only
        /// while that Project still exists.
        var projectID: UUID?
        /// A `ProjectSymbol` raw value, kept as a string so an unknown one
        /// drops the symbol rather than the whole file.
        var projectSymbol: String?
        var projectSymbolName: String?
        var projectImagePending: Bool?
        var themeOverride: ThemePair?
        var background: TerminalBackgroundSettings?
        var reminder: Reminder?
        /// Written only when the settle pick (#0924) ran, so older files
        /// decode and unpicked Sessions encode as before.
        var appearancePicked: Bool?
        var pickedSymbolName: String?
        /// A one-off Open on Server's server and folder. Written only for
        /// such a Session, so older files decode and others encode as before.
        var remoteServerPin: String?
        var remoteServerName: String?
        var remoteRoot: String?
        /// `SessionRuntime.landedHere`, written only when there is one. Not
        /// `remoteServerPin`, which an older Batty reads as a one-off elsewhere.
        var landedServerPin: String?
        var landedServerName: String?
        var landedRoot: String?
        /// The symbol the user chose, unlike `pickedSymbolName`. Written only
        /// when there is one, so older files decode and others encode as
        /// before.
        var chosenSymbolName: String?
        /// `SessionRuntime.formerProjectLook`, written only when there is one.
        var formerProjectLook: Int?
    }

    /// A Session's pending Reminder. Every field decodes on its own, so a
    /// Reminder with no target this build knows drops only the Reminder, never
    /// the Session or the file.
    struct Reminder: Codable, Sendable, Equatable {
        var id: UUID?
        var createdAt: Date?
        var instant: Date?
        var wallClock: DateComponents?
        var note: String?
        /// Written only for a Reminder that a program asked for.
        var requesterName: String?
        var requesterPin: String?

        init(id: UUID?, createdAt: Date?, instant: Date?, wallClock: DateComponents?, note: String?) {
            self.id = id
            self.createdAt = createdAt
            self.instant = instant
            self.wallClock = wallClock
            self.note = note
        }

        init(_ reminder: SessionReminder) {
            switch reminder.target {
            case .instant(let date):
                self.init(id: reminder.id, createdAt: reminder.createdAt, instant: date, wallClock: nil, note: reminder.note)
            case .wallClock(let components):
                self.init(id: reminder.id, createdAt: reminder.createdAt, instant: nil, wallClock: components, note: reminder.note)
            }
            requesterName = reminder.requestedBy?.serverName
            requesterPin = reminder.requestedBy?.pin
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try? container.decodeIfPresent(UUID.self, forKey: .id)
            createdAt = try? container.decodeIfPresent(Date.self, forKey: .createdAt)
            instant = try? container.decodeIfPresent(Date.self, forKey: .instant)
            wallClock = try? container.decodeIfPresent(DateComponents.self, forKey: .wallClock)
            note = try? container.decodeIfPresent(String.self, forKey: .note)
            requesterName = try? container.decodeIfPresent(String.self, forKey: .requesterName)
            requesterPin = try? container.decodeIfPresent(String.self, forKey: .requesterPin)
        }

        /// Nil when the id, creation time or a target is missing.
        var sessionReminder: SessionReminder? {
            guard let id, let createdAt else { return nil }
            let target: SessionReminder.Target
            if let instant {
                target = .instant(instant)
            } else if let wallClock {
                target = .wallClock(wallClock)
            } else {
                return nil
            }
            return SessionReminder(id: id, createdAt: createdAt, target: target, note: note,
                                   requestedBy: ReminderRequester(storedName: requesterName, pin: requesterPin))
        }
    }

    /// `ProjectBackgroundSeed`: the Project slot a Pane or Tab opened as and
    /// the value it was given, so a Project save still reaches it.
    struct Seed: Codable, Sendable, Equatable {
        var slot: Int
        var tab: Int?
        var value: TerminalBackgroundSettings?
    }

    indirect enum Node: Codable, Sendable, Equatable {
        case pane(Pane)
        case split(id: UUID, direction: SplitDirection, ratio: Double, first: Node, second: Node)
    }

    struct Pane: Codable, Sendable, Equatable {
        var id: UUID
        var isHidden: Bool
        var activeTabID: UUID?
        var tabs: [Tab]
        var background: TerminalBackgroundSettings?
        var projectSeed: Seed?
        /// A `PaneContentKind` raw value; nil for a terminal Pane. Kept as a
        /// string so an unknown kind drops that Pane rather than the file.
        var kind: String?
        var gitStatusPath: String?
        var processTarget: ProcessTarget?
        var metricsSort: MetricsSort?
        /// A Logs Pane's predicate and level (`LogsQueryLevel` raw value);
        /// nil for an empty predicate or the default level.
        var logsPredicate: String?
        var logsLevel: String?
        /// Present only in `windowsWithRemote`, with `kind ==
        /// remoteViewKind`. A Pane with this key reads a server, even when
        /// the record can't be read: it is then dropped, never built local.
        var remoteView: RemoteView?
        /// The `ProjectPane` an `.unavailable` Pane stands for, as JSON text.
        /// Present only in `windowsWithAllPanes`. As text, a damaged one costs
        /// only its Pane.
        var storedPane: String?

        var isRemoteView: Bool { remoteView != nil }

        /// False for a Pane that only fills a place: a Session with no other
        /// Pane is neither captured nor restored. So is one of a kind this
        /// build can't name, which it never shows.
        var standsAlone: Bool {
            guard let kind, !isRemoteView else { return true }
            return PaneContentKind(rawValue: kind).map(HostLayoutSnapshot.standsAlone) ?? false
        }

        /// Nil when `storedPane` is missing or can't be read.
        @MainActor
        var unavailablePane: ProjectPane? {
            storedPane.flatMap { try? JSONDecoder().decode(ProjectPane.self, from: Data($0.utf8)) }
        }
    }

    static func standsAlone(_ kind: PaneContentKind) -> Bool {
        switch kind {
        case .lmStudioDashboard, .unavailable: false
        case .terminal, .gitStatus, .processStatus, .systemMetrics, .logs: true
        }
    }

    /// The `kind` a view Pane that reads a server is written under.
    static let remoteViewKind = "remote-view"

    /// The server a view Pane reads, found only by its key pin, and the
    /// Pane's real kind. Every field decodes on its own, so a malformed record drops
    /// only its Pane.
    struct RemoteView: Codable, Sendable, Equatable {
        /// Hex `KeyPin`, as `RemoteServerRef.pin`.
        var serverPin: String?
        /// A `PaneContentKind` raw value.
        var kind: String?
        /// As `RemoteTab.serverName`.
        var serverName: String?

        init(serverPin: String?, kind: String?, serverName: String? = nil) {
            self.serverPin = serverPin
            self.kind = kind
            self.serverName = serverName
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            serverPin = try? container.decodeIfPresent(String.self, forKey: .serverPin)
            kind = try? container.decodeIfPresent(String.self, forKey: .kind)
            serverName = try? container.decodeIfPresent(String.self, forKey: .serverName)
        }

        struct Record: Sendable, Equatable {
            var pin: String
            var kind: PaneContentKind
        }

        /// The kinds a server view Pane can be.
        static let kinds: Set<PaneContentKind> = [.gitStatus, .processStatus, .systemMetrics, .logs]

        /// Nil when the pin is missing or the kind isn't one of `kinds`.
        var record: Record? {
            guard let serverPin, !serverPin.isEmpty,
                  let kind = kind.flatMap(PaneContentKind.init(rawValue:)), Self.kinds.contains(kind)
            else { return nil }
            return Record(pin: serverPin, kind: kind)
        }
    }

    /// A Process Status Pane's target. Every field decodes on its own, so a
    /// malformed one drops only the target.
    struct ProcessTarget: Codable, Sendable, Equatable {
        var pid: Int32?
        var tabID: UUID?
        var name: String?
        /// The pinned process's identity, so a pid reused while Batty was
        /// closed isn't taken for it.
        var startSeconds: UInt64?
        var startMicroseconds: UInt64?
        var listedName: String?

        init(pid: Int32? = nil, tabID: UUID? = nil, name: String? = nil, startSeconds: UInt64? = nil, startMicroseconds: UInt64? = nil, listedName: String? = nil) {
            self.pid = pid
            self.tabID = tabID
            self.name = name
            self.startSeconds = startSeconds
            self.startMicroseconds = startMicroseconds
            self.listedName = listedName
        }

        init(_ target: ProcessStatusPaneContent.Target, pinnedIdentity: ProcessInspector.ListedIdentity?) {
            switch target {
            case .pinned(let pid):
                self.init(pid: pid, startSeconds: pinnedIdentity?.startSeconds, startMicroseconds: pinnedIdentity?.startMicroseconds, listedName: pinnedIdentity?.name)
            case .followingTab(let id):
                self.init(tabID: id)
            case .followingName(let name):
                self.init(name: name)
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            pid = try? container.decodeIfPresent(Int32.self, forKey: .pid)
            tabID = try? container.decodeIfPresent(UUID.self, forKey: .tabID)
            name = try? container.decodeIfPresent(String.self, forKey: .name)
            startSeconds = try? container.decodeIfPresent(UInt64.self, forKey: .startSeconds)
            startMicroseconds = try? container.decodeIfPresent(UInt64.self, forKey: .startMicroseconds)
            listedName = try? container.decodeIfPresent(String.self, forKey: .listedName)
        }

        var target: ProcessStatusPaneContent.Target? {
            if let pid { return .pinned(pid) }
            if let tabID { return .followingTab(tabID) }
            if let name { return .followingName(name) }
            return nil
        }

        /// A process pinned on a server: its start time goes in the start
        /// fields, as Belfry sent it, and its name in `listedName`.
        init(pid: Int32, remote: RemotePinnedProcess?) {
            var startSeconds: UInt64?
            var startMicroseconds: UInt64?
            if let interval = remote?.startedAt?.timeIntervalSince1970, interval >= 0 {
                let seconds = interval.rounded(.down)
                startSeconds = UInt64(seconds)
                startMicroseconds = UInt64(min(999_999, ((interval - seconds) * 1_000_000).rounded()))
            }
            self.init(pid: pid, startSeconds: startSeconds, startMicroseconds: startMicroseconds, listedName: remote?.name)
        }

        /// A server pin's process; nil for another target or when nothing
        /// identifies it.
        var remotePinned: RemotePinnedProcess? {
            guard pid != nil else { return nil }
            let startedAt = startSeconds.map { Date(timeIntervalSince1970: Double($0) + Double(startMicroseconds ?? 0) / 1_000_000) }
            guard startedAt != nil || listedName != nil else { return nil }
            return RemotePinnedProcess(name: listedName, startedAt: startedAt)
        }

        @MainActor
        var pinnedIdentity: ProcessInspector.ListedIdentity? {
            guard pid != nil, let listedName, let startSeconds, let startMicroseconds else { return nil }
            return ProcessInspector.ListedIdentity(name: listedName, startSeconds: startSeconds, startMicroseconds: startMicroseconds)
        }
    }

    /// A System Metrics Pane's process sort; `field` is a
    /// `ProcessRowSort.Field` raw value.
    struct MetricsSort: Codable, Sendable, Equatable {
        var field: String
        var ascending: Bool

        init(field: String, ascending: Bool) {
            self.field = field
            self.ascending = ascending
        }

        init(_ sort: ProcessRowSort) {
            self.init(field: sort.field.rawValue, ascending: sort.ascending)
        }

        var sort: ProcessRowSort {
            ProcessRowSort.Field(rawValue: field).map { ProcessRowSort(field: $0, ascending: ascending) } ?? .default
        }
    }

    struct Tab: Codable, Sendable, Equatable {
        var id: UUID
        var titleOverride: String?
        var workingDirectory: String?
        var background: TerminalBackgroundSettings?
        var projectSeed: Seed?
        /// Present only in `windowsWithRemote`. A Tab with this key is
        /// remote, even when the record can't be read: it is then dropped,
        /// never built as a local shell.
        var remote: RemoteTab?
        /// Always present for a Project Session's Tab whose saved startup
        /// command is known or known to be unsure; absent in older files.
        var startup: Startup?
        /// Present only for a Tab that opened in the root because its folder
        /// was missing. An older Batty ignores it.
        var unopenedFolder: UnopenedProjectFolder?
        /// `TabRuntime.openedByAgent`, written only when true. An older file
        /// has no such key, and `pane output` keeps refusing its Tabs.
        var openedByAgent: Bool?
        /// How the command the Tab was started with ran. Absent for a Tab
        /// without one, in older files, and for a remote Tab.
        var command: Command?

        var isRemote: Bool { remote != nil }
    }

    /// `CommandRunTracker` over a relaunch. Never the command's text, which
    /// can hold a password. Every field decodes on its own, and none costs
    /// more than what Batty can say about the command.
    struct Command: Codable, Sendable, Equatable {
        enum State: String { case pending, running, exited, notRun }

        /// A `State` raw value; anything else is "not known".
        var state: String?
        /// Typed into the Tab's shell (`--wait`), so the helper knows only the
        /// shell.
        var typed: Bool?
        var startedAt: Date?
        var endedAt: Date?
        var durationNanos: UInt64?
        var exitCode: Int?
        /// Its process in the helper, so that a shell started since in the
        /// same Tab isn't taken for it. Nil when the helper didn't hold it.
        var pid: Int32?

        init(state: State? = nil, typed: Bool? = nil, startedAt: Date? = nil, endedAt: Date? = nil, durationNanos: UInt64? = nil, exitCode: Int? = nil, pid: Int32? = nil) {
            self.state = state?.rawValue
            self.typed = typed
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.durationNanos = durationNanos
            self.exitCode = exitCode
            self.pid = pid
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            state = try? container.decodeIfPresent(String.self, forKey: .state)
            typed = try? container.decodeIfPresent(Bool.self, forKey: .typed)
            startedAt = Self.usable(try? container.decodeIfPresent(Date.self, forKey: .startedAt))
            endedAt = Self.usable(try? container.decodeIfPresent(Date.self, forKey: .endedAt))
            durationNanos = try? container.decodeIfPresent(UInt64.self, forKey: .durationNanos)
            exitCode = try? container.decodeIfPresent(Int.self, forKey: .exitCode)
            pid = try? container.decodeIfPresent(Int32.self, forKey: .pid)
            // Taken for a `-c` command, its shell's status would be its own.
            if typed == nil, container.contains(.typed), state == State.running.rawValue || state == State.pending.rawValue { state = nil }
        }

        /// Durations are made from these, and an absurd one would trap.
        private static func usable(_ date: Date?) -> Date? {
            date.flatMap { (0..<10_000_000_000).contains($0.timeIntervalSinceReferenceDate) ? $0 : nil }
        }
    }

    struct Startup: Codable, Sendable, Equatable {
        var command: String?
        var unsure: Bool?
    }

    /// A remote Tab's terminal on a paired Belfry server. The server is found
    /// only by its key pin, never by an address or its name. Every field
    /// decodes on its own, so a malformed record drops only its Tab.
    struct RemoteTab: Codable, Sendable, Equatable {
        /// Hex `KeyPin`, as `RemoteServerRef.pin`.
        var serverPin: String?
        var terminalID: String?
        /// A `TerminalRole` raw value: the role the Tab held when saved.
        var role: String?
        /// The modes the program had set; nil when none are known. Without
        /// them the server's buffer alone decides, as before.
        var modes: SavedTerminalModes?
        /// Batty told the user of every alert up to this output offset, so what
        /// rang after it is new to them. Absent in older files, and then all of
        /// the server's kept output counts as told.
        var alertsReportedTo: UInt64?
        /// The user's short name for the server when saved, shown until the
        /// paired servers load. Absent in older files.
        var serverName: String?
        /// The user allowed the Tab for a terminal that another program may
        /// have started (`RemoteTabSpec.isAgreed`). Written only when true. An
        /// older Batty ignores it and stops such a Tab as not its own.
        var agreed: Bool?
        /// That agreement was to type (`RemoteTabSpec.isAgreedToControl`). Written only when true.
        var agreedToControl: Bool?
        /// The terminal belongs to a running Project (`FeatureFlags.projectRuns`),
        /// also when nothing in here can be read. Written only for such a Tab.
        /// An older Batty ignores it and restores the Tab by `role` alone.
        var runMember: RunMember?

        struct RunMember: Codable, Sendable, Equatable {
            /// `TabRuntime.runSlot`.
            var slot: String?
            /// `TabRuntime.isAddedToRun`. Written only when true.
            var added: Bool?

            init(slot: String? = nil, added: Bool? = nil) {
                self.slot = slot
                self.added = added
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                slot = try? container.decodeIfPresent(String.self, forKey: .slot)
                added = try? container.decodeIfPresent(Bool.self, forKey: .added)
            }
        }

        init(serverPin: String?, terminalID: String?, role: String?, modes: SavedTerminalModes? = nil, alertsReportedTo: UInt64? = nil, agreed: Bool? = nil, agreedToControl: Bool? = nil, serverName: String? = nil, runMember: RunMember? = nil) {
            self.serverPin = serverPin
            self.serverName = serverName
            self.terminalID = terminalID
            self.role = role
            self.modes = modes
            self.alertsReportedTo = alertsReportedTo
            self.agreed = agreed
            self.agreedToControl = agreedToControl
            self.runMember = runMember
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            serverPin = try? container.decodeIfPresent(String.self, forKey: .serverPin)
            terminalID = try? container.decodeIfPresent(String.self, forKey: .terminalID)
            role = try? container.decodeIfPresent(String.self, forKey: .role)
            modes = try? container.decodeIfPresent(SavedTerminalModes.self, forKey: .modes)
            alertsReportedTo = try? container.decodeIfPresent(UInt64.self, forKey: .alertsReportedTo)
            serverName = try? container.decodeIfPresent(String.self, forKey: .serverName)
            agreed = try? container.decodeIfPresent(Bool.self, forKey: .agreed)
            agreedToControl = try? container.decodeIfPresent(Bool.self, forKey: .agreedToControl)
            runMember = container.contains(.runMember) ? (try? container.decode(RunMember.self, forKey: .runMember)) ?? RunMember() : nil
        }

        struct Record: Sendable, Equatable {
            var pin: String
            var terminalID: String
            var role: TerminalRole
        }

        /// Nil when any field is missing or unknown.
        var record: Record? {
            guard let serverPin, !serverPin.isEmpty, let terminalID, !terminalID.isEmpty,
                  let role = role.flatMap(TerminalRole.init(rawValue:))
            else { return nil }
            return Record(pin: serverPin, terminalID: terminalID, role: role)
        }
    }

    /// What a Session shows of a Project that runs on a server
    /// (`FeatureFlags.projectRuns`). Every field decodes on its own; a damaged
    /// one costs only what it says.
    struct ProjectRun: Codable, Sendable, Equatable {
        /// Hex `KeyPin`, as `RemoteServerRef.pin`.
        var serverPin: String?
        /// The Session's Project. An entry of another one says nothing.
        var projectID: String?
        /// Absent for a Session that only watches (`SessionRuntime.showsWhatRuns`
        /// without a `run`).
        var runID: String?
        /// `SessionRunPlace.folder`.
        var folder: String?
        /// `SessionRuntime.runClosed`; absent when that isn't known.
        var closed: [String]?
        /// The images that Panes and Tabs are still waiting for, by their ids.
        /// Without them an Update would take each for one that the user removed.
        /// Absent when that isn't known, which must never be taken for "none".
        var pendingImages: [String: ProjectTabImage]?

        init(serverPin: String? = nil, projectID: String? = nil, runID: String? = nil, folder: String? = nil, closed: [String]? = nil, pendingImages: [String: ProjectTabImage]? = nil) {
            self.serverPin = serverPin
            self.projectID = projectID
            self.runID = runID
            self.folder = folder
            self.closed = closed
            self.pendingImages = pendingImages
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func text(_ key: CodingKeys) -> String? {
                (try? container.decodeIfPresent(String.self, forKey: key)).flatMap { $0.isEmpty ? nil : $0 }
            }
            serverPin = text(.serverPin)
            projectID = text(.projectID)
            runID = text(.runID)
            folder = text(.folder)
            closed = try? container.decodeIfPresent([String].self, forKey: .closed)
            if let stored = try? container.nestedContainer(keyedBy: SessionKey.self, forKey: .pendingImages) {
                let images = stored.allKeys.compactMap { key in (try? stored.decode(ProjectTabImage.self, forKey: key)).map { (key.stringValue, $0) } }
                if images.count == stored.allKeys.count { pendingImages = Dictionary(images, uniquingKeysWith: { first, _ in first }) }
            }
        }
    }

    var schema: Int = Self.currentSchema
    var windows: [Window]
    var windowsWithViews: [Window]?
    var windowsWithRemote: [Window]?
    var windowsWithAllPanes: [Window]?
    /// `SessionProjectBase.text` by Session id. Here and not in `Session`, so
    /// it is written once and not in each copy of the Windows. As text, a
    /// damaged one fails alone, when it is used.
    var projectBases: [String: String]?
    /// What waited for the user, once for all copies of the Windows. Written
    /// only when something did; an older Batty ignores it.
    var unread: Unread?
    /// The ids of the Project Sessions that had a remote Tab which no copy
    /// has, as `SessionRuntime.lacksUnsavedTabs`. Written only when there are
    /// any. An older Batty ignores it and drops it at its next write.
    var sessionsLackingTabs: [String]?
    /// By Session id, once for all copies of the Windows. An empty one says
    /// that no Session shows a running Project, though a Tab of one is in the
    /// layout. Never written with the flag off. An older Batty ignores it.
    var projectRuns: [String: ProjectRun]?

    /// `projectRuns`. A file without it, from before the key or damaged, only
    /// says by its Tabs which Project Sessions show something that runs.
    var shownRuns: [String: ProjectRun] {
        if let projectRuns { return projectRuns }
        let marked = restorable.flatMap(\.sessions).filter { $0.projectID != nil && $0.hasRunMember }
        return Dictionary(marked.map { ($0.id.uuidString, ProjectRun()) }, uniquingKeysWith: { first, _ in first })
    }

    /// What a restore builds: the fullest copy there is.
    var restorable: [Window] {
        windowsWithAllPanes ?? windowsWithRemote ?? windowsWithViews ?? windows
    }

    var isEmpty: Bool {
        restorable.allSatisfy { $0.sessions.isEmpty }
    }

    /// Local Tabs only.
    var allTabIDs: [UUID] {
        restorable.flatMap { $0.sessions.flatMap { $0.layout.panes.flatMap { $0.tabs.filter { !$0.isRemote }.map(\.id) } } }
    }

    var terminalPaneIDs: [UUID] {
        restorable.flatMap { $0.sessions.flatMap { $0.layout.panes.filter { $0.kind == nil }.map(\.id) } }
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// Nil for unreadable data or another schema.
    static func decode(_ data: Data) -> HostLayoutSnapshot? {
        guard case .loaded(let snapshot, _) = load(data) else { return nil }
        return snapshot
    }

    private struct SchemaProbe: Decodable {
        var schema: Int?

        init(from decoder: Decoder) throws {
            schema = try? decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Int.self, forKey: .schema)
        }
    }

    /// Reads what can be read of `data`. Another schema's Windows aren't
    /// guessed at: a kind this build doesn't know could come back as a local
    /// shell.
    static func load(_ data: Data) -> HostLayoutFile.Loaded {
        let losses = LayoutDecodingLosses()
        let decoder = JSONDecoder()
        decoder.userInfo[LayoutDecodingLosses.userInfoKey] = losses
        do {
            if let schema = try decoder.decode(SchemaProbe.self, from: data).schema, schema != currentSchema {
                return .failed(.otherSchema(schema))
            }
            let snapshot = try decoder.decode(HostLayoutSnapshot.self, from: data)
            if losses.count > 0 {
                logger.error("layout snapshot: \(losses.count, privacy: .public) unreadable value(s) left out: \(losses.paths.prefix(20).joined(separator: ", "), privacy: .public)")
                if snapshot.isEmpty { return .failed(.damaged) }
            }
            return .loaded(snapshot, losses: losses.count)
        } catch {
            return .failed(.damaged)
        }
    }
}

nonisolated extension HostLayoutSnapshot {
    /// Every copy is read element by element. A copy that isn't an array
    /// falls back to the next one, so it never costs the terminals, and a
    /// Session the fullest copy lost is taken from the next that has it.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = decoder.lossy(container, .schema) ?? Self.currentSchema
        let losses = decoder.layoutLosses

        // Fullest first; each copy's losses are a range of their own.
        var copies: [(key: CodingKeys, windows: [Window]?, losses: Range<Int>)] = []
        for key in [CodingKeys.windowsWithAllPanes, .windowsWithRemote, .windowsWithViews, .windows] {
            let before = losses?.count ?? 0
            // The fuller copies are written only when they differ.
            let isPresent = key == .windows || container.contains(key)
            let windows: [Window]? = isPresent ? decoder.lossyArray(container, key) : nil
            copies.append((key, windows, before..<(losses?.count ?? before)))
        }
        guard let fullest = copies.firstIndex(where: { $0.windows != nil }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "no readable copy of the layout"))
        }
        if copies[fullest].losses.isEmpty {
            // Nothing is read from the leaner copies.
            for copy in copies[(fullest + 1)...].reversed() { losses?.forget(copy.losses) }
        } else {
            var filled = copies[fullest].windows ?? []
            for copy in copies[(fullest + 1)...] { Self.fill(&filled, from: copy.windows ?? []) }
            copies[fullest].windows = filled
        }
        if let unique = Self.withoutRepeats(copies[fullest].windows ?? []) {
            decoder.recordLayoutLoss(copies[fullest].key)
            copies[fullest].windows = unique
        }
        windowsWithAllPanes = copies[0].windows
        windowsWithRemote = copies[1].windows
        windowsWithViews = copies[2].windows
        windows = copies[3].windows ?? []
        projectBases = Self.readableBases(container)
        unread = (try? container.decode(Unread.self, forKey: .unread)).flatMap { $0.isEmpty ? nil : $0 }
        // Not a loss of the layout either.
        sessionsLackingTabs = try? container.decodeIfPresent([String].self, forKey: .sessionsLackingTabs)
        projectRuns = Self.readableRuns(container)
    }

    /// One that can't be read costs nothing the user sees: the Session is only
    /// compared differently. So it isn't a loss of the layout.
    private static func readableBases(_ container: KeyedDecodingContainer<CodingKeys>) -> [String: String]? {
        guard let stored = try? container.nestedContainer(keyedBy: SessionKey.self, forKey: .projectBases) else { return nil }
        var texts: [String: String] = [:]
        for key in stored.allKeys {
            if let text = try? stored.decode(String.self, forKey: key) { texts[key.stringValue] = text }
        }
        return texts.isEmpty ? nil : texts
    }

    /// One that can't be read costs only the run, and still says that its
    /// Session shows one. So it isn't a loss of the layout either.
    private static func readableRuns(_ container: KeyedDecodingContainer<CodingKeys>) -> [String: ProjectRun]? {
        guard let stored = try? container.nestedContainer(keyedBy: SessionKey.self, forKey: .projectRuns) else { return nil }
        return Dictionary(stored.allKeys.map { ($0.stringValue, (try? stored.decode(ProjectRun.self, forKey: $0)) ?? ProjectRun()) }, uniquingKeysWith: { first, _ in first })
    }

    private nonisolated struct SessionKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }

        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    /// Adds each of `source`'s Sessions that `windows` has neither by id nor
    /// by any Tab or Pane, after the Session it follows in `source`. Checking
    /// Tabs keeps one terminal from getting two of them.
    private static func fill(_ windows: inout [Window], from source: [Window]) {
        for window in source {
            for (offset, session) in window.sessions.enumerated() {
                let present = windows.flatMap(\.sessions)
                let panes = session.layout.panes
                guard !present.contains(where: { $0.id == session.id }),
                      Set(present.flatMap(\.layout.panes).map(\.id)).isDisjoint(with: panes.map(\.id)),
                      Set(present.flatMap(\.layout.panes).flatMap(\.tabs).map(\.id)).isDisjoint(with: panes.flatMap(\.tabs).map(\.id))
                else { continue }
                // A Window whose own id was lost is found by its Sessions.
                let siblings = Set(window.sessions.map(\.id))
                let target = windows.firstIndex { $0.id == window.id }
                    ?? windows.firstIndex { $0.sessions.contains { siblings.contains($0.id) } }
                guard let target else {
                    var added = window
                    added.sessions = [session]
                    windows.append(added)
                    continue
                }
                let earlier = Set(window.sessions[..<offset].map(\.id))
                let index = windows[target].sessions.lastIndex { earlier.contains($0.id) }.map { $0 + 1 } ?? 0
                windows[target].sessions.insert(session, at: index)
            }
        }
    }

    /// `windows` with every repeated Session, Pane and Tab left out (the first
    /// one stays) and a repeated Window id replaced; nil when nothing repeats.
    private static func withoutRepeats(_ windows: [Window]) -> [Window]? {
        var seenWindows: Set<UUID> = [], seenSessions: Set<UUID> = [], seenPanes: Set<UUID> = [], seenTabs: Set<UUID> = []
        var changed = false
        func unique(_ node: Node) -> Node? {
            switch node {
            case .pane(var pane):
                guard seenPanes.insert(pane.id).inserted else {
                    changed = true
                    return nil
                }
                let tabs = pane.tabs.filter { seenTabs.insert($0.id).inserted }
                if tabs.count != pane.tabs.count {
                    changed = true
                    // An empty terminal Pane would open a shell nobody had.
                    if tabs.isEmpty { return nil }
                    pane.tabs = tabs
                }
                return .pane(pane)
            case .split(let id, let direction, let ratio, let first, let second):
                switch (unique(first), unique(second)) {
                case let (first?, second?): return .split(id: id, direction: direction, ratio: ratio, first: first, second: second)
                case let (first?, nil): return first
                case let (nil, second?): return second
                case (nil, nil): return nil
                }
            }
        }
        let result = windows.map { window in
            var window = window
            if !seenWindows.insert(window.id).inserted {
                changed = true
                window.id = UUID()
            }
            window.sessions = window.sessions.compactMap { session in
                guard seenSessions.insert(session.id).inserted, let layout = unique(session.layout) else {
                    changed = true
                    return nil
                }
                var session = session
                session.layout = layout
                return session
            }
            return window
        }
        return changed ? result : nil
    }
}

nonisolated extension HostLayoutSnapshot.Window {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = decoder.lossy(container, .id) ?? UUID()
        frame = decoder.lossy(container, .frame)
        sessions = decoder.lossyArray(container, .sessions) ?? []
        selectedSessionID = decoder.lossy(container, .selectedSessionID)
    }
}

nonisolated extension HostLayoutSnapshot.Session {
    /// Only an unreadable id, or a layout with no readable Pane, drops the
    /// Session.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        layout = try container.decode(HostLayoutSnapshot.Node.self, forKey: .layout)
        let title: String? = decoder.lossy(container, .title)
        let titleOverride: Bool? = decoder.lossy(container, .titleOverride)
        self.title = title ?? "Session"
        // Not pinned without the name it pinned, so naming can replace it.
        self.titleOverride = title != nil && titleOverride == true
        let colorIndex: Int? = decoder.lossy(container, .colorIndex)
        let colorOverride: Bool? = decoder.lossy(container, .colorOverride)
        self.colorIndex = colorIndex ?? 0
        self.colorOverride = colorIndex != nil && colorOverride == true
        notificationsMuted = decoder.lossy(container, .notificationsMuted) ?? false
        isPaneListExpanded = decoder.lossy(container, .isPaneListExpanded) ?? false
        focusedPaneID = decoder.lossy(container, .focusedPaneID)
        projectID = decoder.lossy(container, .projectID)
        projectSymbol = decoder.lossy(container, .projectSymbol)
        projectSymbolName = decoder.lossy(container, .projectSymbolName)
        projectImagePending = decoder.lossy(container, .projectImagePending)
        themeOverride = decoder.lossy(container, .themeOverride)
        background = decoder.lossy(container, .background)
        reminder = decoder.lossy(container, .reminder)
        appearancePicked = decoder.lossy(container, .appearancePicked)
        pickedSymbolName = decoder.lossy(container, .pickedSymbolName)
        remoteServerPin = decoder.lossy(container, .remoteServerPin)
        remoteServerName = decoder.lossy(container, .remoteServerName)
        remoteRoot = decoder.lossy(container, .remoteRoot)
        landedServerPin = decoder.lossy(container, .landedServerPin)
        landedServerName = decoder.lossy(container, .landedServerName)
        landedRoot = decoder.lossy(container, .landedRoot)
        chosenSymbolName = decoder.lossy(container, .chosenSymbolName)
        formerProjectLook = decoder.lossy(container, .formerProjectLook)
        // Otherwise Update Project would save the gap over the Project's image.
        if background == nil, container.contains(.background), projectID != nil {
            projectImagePending = true
        }
    }
}

nonisolated extension HostLayoutSnapshot.Node {
    /// Reads what the synthesized encoder writes. An unreadable side of a
    /// split collapses to the other.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.pane) {
            self = .pane(try container.nestedContainer(keyedBy: PaneCodingKeys.self, forKey: .pane).decode(HostLayoutSnapshot.Pane.self, forKey: ._0))
            return
        }
        let split = try container.nestedContainer(keyedBy: SplitCodingKeys.self, forKey: .split)
        let first = Self.side(split, .first, decoder), second = Self.side(split, .second, decoder)
        switch (first, second) {
        case let (first?, second?):
            self = .split(
                id: decoder.lossy(split, .id) ?? UUID(),
                direction: decoder.lossy(split, .direction) ?? .horizontal,
                ratio: decoder.lossy(split, .ratio) ?? 0.5,
                first: first,
                second: second
            )
        case let (side?, nil), let (nil, side?):
            self = side
        case (nil, nil):
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "a split with no readable side"))
        }
    }

    private static func side(_ split: KeyedDecodingContainer<SplitCodingKeys>, _ key: SplitCodingKeys, _ decoder: Decoder) -> Self? {
        if !split.contains(key) { decoder.recordLayoutLoss(key) }
        return decoder.lossy(split, key)
    }
}

nonisolated extension HostLayoutSnapshot.Tab {
    /// Only an unreadable id drops the Tab. A `remote` key that can't be read
    /// still marks the Tab remote.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        titleOverride = decoder.lossy(container, .titleOverride)
        workingDirectory = decoder.lossy(container, .workingDirectory)
        background = decoder.lossy(container, .background)
        projectSeed = decoder.lossy(container, .projectSeed)
        if container.contains(.remote) {
            remote = decoder.lossy(container, .remote)
                ?? HostLayoutSnapshot.RemoteTab(serverPin: nil, terminalID: nil, role: nil)
        } else {
            remote = nil
        }
        if container.contains(.startup) {
            startup = decoder.lossy(container, .startup) ?? HostLayoutSnapshot.Startup(unsure: true)
        } else {
            startup = nil
        }
        // Not `lossy`: without it the Tab is saved where it is, which is no
        // reason to set the whole file aside.
        unopenedFolder = try? container.decodeIfPresent(UnopenedProjectFolder.self, forKey: .unopenedFolder)
        // Not `lossy`: a mark that can't be read is no mark, and no reason to
        // set the whole file aside.
        openedByAgent = (try? container.decodeIfPresent(Bool.self, forKey: .openedByAgent)) == true ? true : nil
        // Not `lossy` either. One that can't be read still says that there was
        // a command, so nothing answers that there was none.
        command = container.contains(.command) ? (try? container.decode(HostLayoutSnapshot.Command.self, forKey: .command)) ?? HostLayoutSnapshot.Command() : nil
    }

    /// Whether an unreadable Tab was, or could have been, remote. Only the two
    /// fullest copies have remote Tabs, so elsewhere one with no `remote` key was
    /// local.
    static func mayBeRemote(_ decoder: Decoder) -> Bool {
        if let container = try? decoder.container(keyedBy: CodingKeys.self) { return container.contains(.remote) }
        return HostLayoutSnapshot.isInCopyWithRemote(decoder)
    }
}

nonisolated extension HostLayoutSnapshot {
    fileprivate static func isInCopyWithRemote(_ decoder: Decoder) -> Bool {
        let copy = decoder.codingPath.first?.stringValue
        return copy == CodingKeys.windowsWithRemote.stringValue || copy == CodingKeys.windowsWithAllPanes.stringValue
    }
}

nonisolated extension HostLayoutSnapshot.Pane {
    /// No `PaneContentKind` has this name, so the Pane isn't built.
    static let unreadableKind = "unreadable"

    /// A `remoteView` key that can't be read still marks the Pane remote, and
    /// an unreadable `kind` is an unknown one: neither is ever built as a
    /// local terminal.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        isHidden = decoder.lossy(container, .isHidden) ?? false
        activeTabID = decoder.lossy(container, .activeTabID)
        var lostRemoteTab = false
        let tabs: [HostLayoutSnapshot.Tab]? = decoder.lossyArray(container, .tabs) { lost in
            if HostLayoutSnapshot.Tab.mayBeRemote(lost) { lostRemoteTab = true }
        }
        self.tabs = tabs ?? []
        background = decoder.lossy(container, .background)
        projectSeed = decoder.lossy(container, .projectSeed)
        kind = container.contains(.kind) ? decoder.lossy(container, .kind) ?? Self.unreadableKind : nil
        gitStatusPath = decoder.lossy(container, .gitStatusPath)
        processTarget = decoder.lossy(container, .processTarget)
        metricsSort = decoder.lossy(container, .metricsSort)
        logsPredicate = decoder.lossy(container, .logsPredicate)
        logsLevel = decoder.lossy(container, .logsLevel)
        if container.contains(.remoteView) {
            remoteView = decoder.lossy(container, .remoteView)
                ?? HostLayoutSnapshot.RemoteView(serverPin: nil, kind: nil)
        } else {
            remoteView = nil
        }
        // Not `lossy`: it costs only this Pane, which older files don't have at
        // all, and no reason to set the whole file aside.
        storedPane = try? container.decodeIfPresent(String.self, forKey: .storedPane)
        // A terminal Pane that lost every Tab opens a fresh shell, which is
        // wrong where a remote Tab was.
        if tabs == nil, HostLayoutSnapshot.isInCopyWithRemote(decoder) { lostRemoteTab = true }
        if kind == nil, remoteView == nil, self.tabs.isEmpty, lostRemoteTab {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "the Pane's remote Tabs are unreadable"))
        }
    }

    /// A terminal Pane whose every Tab is remote.
    var isAllRemote: Bool {
        kind == nil && !tabs.isEmpty && tabs.allSatisfy(\.isRemote)
    }
}

nonisolated extension HostLayoutSnapshot.Node {
    var panes: [HostLayoutSnapshot.Pane] {
        switch self {
        case .pane(let pane): [pane]
        case .split(_, _, _, let first, let second): first.panes + second.panes
        }
    }
}

// MARK: - Capture

extension HostLayoutSnapshot {
    /// The layout of `windows` right now. `windows` keeps only terminal
    /// Panes: a split whose other side isn't a terminal collapses to the
    /// terminal side, and a Session with no terminal Pane is left out.
    /// `windowsWithViews` also keeps Git Status, Process Status and System
    /// Metrics Panes, and is nil when it would be the same.
    /// `windowsWithRemote` also keeps remote Tabs, and is nil when it would
    /// be the same as the views copy. `windowsWithAllPanes` also keeps the
    /// Panes that only fill a place (`standsAlone`), and is nil when there are
    /// none.
    ///
    /// `held` is the launch's remote copy when remote Tabs or remote view
    /// Panes were held back because their gate was closed; its records of
    /// those kinds are put back into the two fullest copies (`mergingHeld`).
    @MainActor
    static func capture(windows: [WindowRuntime], frame: (WindowID) -> CGRect?, held: HeldRemote? = nil) -> HostLayoutSnapshot {
        let terminals = capture(windows: windows, frame: frame, include: Include(views: false, remote: false))
        let views = capture(windows: windows, frame: frame, include: Include(views: true, remote: false))
        var remote = capture(windows: windows, frame: frame, include: Include(views: true, remote: true))
        var all = capture(windows: windows, frame: frame, include: Include(views: true, remote: true, all: true))
        if let held {
            all = mergingHeld(all, held: held)
            remote = mergingHeld(remote, held: held.standingAlone)
        }
        var snapshot = HostLayoutSnapshot(
            windows: terminals,
            windowsWithViews: views == terminals ? nil : views,
            windowsWithRemote: remote == views ? nil : remote,
            windowsWithAllPanes: all == remote ? nil : all
        )
        snapshot.projectBases = projectBases(of: windows, held: held, in: snapshot)
        snapshot.unread = Unread.capture(windows: windows, held: held?.unread, in: snapshot)
        snapshot.sessionsLackingTabs = sessionsLackingTabs(windows, held: held, in: snapshot)
        snapshot.projectRuns = projectRuns(of: windows, held: held, in: snapshot)
        return snapshot
    }

    /// Those of the Sessions in `snapshot`, a held one's from its launch.
    @MainActor
    private static func sessionsLackingTabs(_ windows: [WindowRuntime], held: HeldRemote?, in snapshot: HostLayoutSnapshot) -> [String]? {
        var lacking = Set(held?.sessionsLackingTabs ?? [])
        for session in windows.flatMap(\.sessions) {
            let lacks = session.projectID != nil && (session.lacksUnsavedTabs || leavesOutATab(of: session))
            if lacks { lacking.insert(session.id.uuidString) } else { lacking.remove(session.id.uuidString) }
        }
        guard !lacking.isEmpty else { return nil }
        lacking.formIntersection(snapshot.restorable.flatMap(\.sessions).map(\.id.uuidString))
        return lacking.isEmpty ? nil : lacking.sorted()
    }

    /// Whether an open remote Tab of `session` goes into no copy.
    @MainActor
    private static func leavesOutATab(of session: SessionRuntime) -> Bool {
        session.tree.allPanes.contains { $0.tabs.contains { $0.isRemote && $0.remoteBridge?.persistedRecord == nil } }
    }

    /// Those of the Sessions in `snapshot`: an open one's own, and for a held
    /// one the text it had.
    @MainActor
    private static func projectBases(of windows: [WindowRuntime], held: HeldRemote?, in snapshot: HostLayoutSnapshot) -> [String: String]? {
        var bases = held?.projectBases ?? [:]
        for session in windows.flatMap(\.sessions) {
            bases[session.id.uuidString] = session.projectID == nil ? nil : session.projectBase?.text
        }
        guard !bases.isEmpty else { return nil }
        let kept = Set(snapshot.restorable.flatMap(\.sessions).map(\.id.uuidString))
        bases = bases.filter { kept.contains($0.key) }
        return bases.isEmpty ? nil : bases
    }

    /// The same for what runs.
    @MainActor
    private static func projectRuns(of windows: [WindowRuntime], held: HeldRemote?, in snapshot: HostLayoutSnapshot) -> [String: ProjectRun]? {
        var runs = held?.projectRuns ?? [:]
        for session in windows.flatMap(\.sessions) {
            var run = session.showsWhatRuns ? session.projectID.map { ProjectRun(session, of: $0) } : nil
            if let held, held.holds(sessionID: session.id) { run?.addPendingImages(of: held.projectRuns[session.id.uuidString], besides: session) }
            runs[session.id.uuidString] = run
        }
        let kept = snapshot.restorable.flatMap(\.sessions).filter { $0.projectID != nil }
        runs = runs.filter { run in kept.contains { $0.id.uuidString == run.key } }
        return runs.isEmpty && !kept.contains(where: \.hasRunMember) ? nil : runs
    }

    private struct Include {
        var views: Bool
        var remote: Bool
        /// Also Panes that only fill a place.
        var all = false
        var startup = false
    }

    @MainActor
    private static func capture(windows: [WindowRuntime], frame: (WindowID) -> CGRect?, include: Include) -> [Window] {
        windows.compactMap { window in
            let sessions = window.sessions.compactMap { capture(session: $0, include: include) }
            guard !sessions.isEmpty else { return nil }
            let selected = window.selectedSessionID.flatMap { id in sessions.contains { $0.id == id } ? id : nil }
            return Window(id: window.id.value, frame: frame(window.id).map(Rect.init), sessions: sessions, selectedSessionID: selected)
        }
    }

    @MainActor
    private static func capture(session: SessionRuntime, include: Include) -> Session? {
        var include = include
        include.startup = session.projectID != nil
        guard let layout = capture(node: session.tree.root, include: include),
              layout.panes.contains(where: \.standsAlone) else { return nil }
        return Session(
            id: session.id,
            title: session.title,
            titleOverride: session.titleOverride,
            colorIndex: session.colorIndex,
            colorOverride: session.colorOverride,
            notificationsMuted: session.notificationsMuted,
            isPaneListExpanded: session.isPaneListExpanded,
            focusedPaneID: session.tree.focusedPaneID,
            layout: layout,
            projectID: session.projectID,
            projectSymbol: session.projectSymbol?.rawValue,
            projectSymbolName: session.projectSymbolName,
            projectImagePending: session.pendingProjectImage ? true : nil,
            themeOverride: session.themeOverride,
            background: session.backgroundOverride,
            reminder: session.reminder.map(Reminder.init),
            appearancePicked: session.appearancePicked ? true : nil,
            pickedSymbolName: session.pickedSymbolName,
            remoteServerPin: session.remoteOverride?.serverKeyHash,
            remoteServerName: session.remoteOverride?.serverName,
            remoteRoot: session.remoteOverride?.rootPath,
            landedServerPin: session.landedHere?.serverKeyHash,
            landedServerName: session.landedHere?.serverName,
            landedRoot: session.landedHere?.rootPath,
            chosenSymbolName: session.projectID == nil && session.symbolOverride ? session.sessionSymbolName : nil,
            formerProjectLook: session.formerProjectLook.isEmpty ? nil : session.formerProjectLook.rawValue
        )
    }

    /// Whether `capture` keeps `session`: it has a terminal Pane, a remote
    /// Tab or a view Pane that is restored.
    @MainActor
    static func keepsSession(_ session: SessionRuntime) -> Bool {
        capture(node: session.tree.root, include: Include(views: true, remote: true)) != nil
    }

    @MainActor
    private static func capture(node: SplitTreeNode, include: Include) -> Node? {
        switch node {
        case .leaf(let pane):
            return capture(pane: pane, include: include).map(Node.pane)
        case .split(let id, let direction, let ratio, let left, let right):
            switch (capture(node: left, include: include), capture(node: right, include: include)) {
            case let (first?, second?):
                return .split(id: id, direction: direction, ratio: ratio.value, first: first, second: second)
            case let (first?, nil):
                return first
            case let (nil, second?):
                return second
            case (nil, nil):
                return nil
            }
        }
    }

    /// A view Pane is kept only when its content is the local one of its
    /// kind, so a placeholder standing in for a server's view isn't restored
    /// as a local one. The one for an unknown kind keeps the stored Pane. One whose source is a server is kept
    /// only in the remote copy (`remoteViewPane`); one whose content reads a
    /// server under a source of this Mac is never kept.
    @MainActor
    private static func capture(pane: PaneRuntime, include: Include) -> Pane? {
        let includeViews = include.views
        if pane.kind != .terminal, case .server(let server) = pane.source {
            return include.remote ? remoteViewPane(pane, server: server) : nil
        }
        switch pane.kind {
        case .terminal:
            let tabs = pane.tabs.compactMap { capture(tab: $0, include: include) }
            guard let first = tabs.first else { return nil }
            let activeTabID = tabs.contains { $0.id == pane.activeTabID } ? pane.activeTabID : first.id
            return Pane(
                id: pane.id,
                isHidden: pane.isHidden,
                activeTabID: activeTabID,
                tabs: tabs,
                background: pane.backgroundOverride,
                projectSeed: pane.projectBackgroundSeed.map(Seed.init)
            )
        case .gitStatus:
            guard includeViews, let content = pane.content as? GitStatusPaneContent, content.server == nil else { return nil }
            return viewPane(pane, gitStatusPath: content.directoryPath)
        case .processStatus:
            guard includeViews else { return nil }
            guard let content = pane.content else { return viewPane(pane) }
            guard let process = content as? ProcessStatusPaneContent, process.server == nil else { return nil }
            return viewPane(pane, processTarget: process.target.map { ProcessTarget($0, pinnedIdentity: process.pinnedIdentity) })
        case .systemMetrics:
            guard includeViews else { return nil }
            guard let content = pane.content else { return viewPane(pane) }
            guard let metrics = content as? SystemMetricsPaneContent, metrics.server == nil else { return nil }
            return viewPane(pane, metricsSort: metrics.processSort == .default ? nil : MetricsSort(metrics.processSort))
        case .logs:
            guard includeViews, let logs = pane.content as? LogsPaneContent else { return nil }
            let settings = logs.settings
            return viewPane(
                pane,
                logsPredicate: settings.isPredicateBlank ? nil : settings.predicate,
                logsLevel: settings.level == .default ? nil : settings.level.rawValue
            )
        case .lmStudioDashboard:
            return include.all ? viewPane(pane) : nil
        case .unavailable:
            guard include.all, let text = (pane.content as? UnavailableViewPaneContent)?.storedText else { return nil }
            var kept = viewPane(pane)
            kept.storedPane = text
            return kept
        }
    }

    /// A remote Tab is kept only in the remote copy, and only while its
    /// bridge has something to come back to (`persistedRecord`).
    @MainActor
    private static func capture(tab: TabRuntime, include: Include) -> Tab? {
        let startup: Startup? = switch tab.startupCommandRecord {
        case .sure: include.startup ? Startup(command: tab.projectStartupCommand) : nil
        case .unsure: include.startup ? Startup(command: tab.projectStartupCommand, unsure: true) : nil
        case .notRecorded: nil
        }
        guard tab.isRemote else {
            return Tab(
                id: tab.id,
                titleOverride: tab.titleOverride,
                workingDirectory: tab.workingDirectory ?? tab.terminal.configuration.workingDirectory,
                background: tab.backgroundOverride,
                projectSeed: tab.projectBackgroundSeed.map(Seed.init),
                startup: startup,
                unopenedFolder: include.startup ? tab.unopenedProjectFolder.flatMap { $0.openedAt == nil ? nil : $0 } : nil,
                openedByAgent: tab.openedByAgent ? true : nil,
                command: tab.commandRun.record(programPID: tab.hostBridge?.programPID)
            )
        }
        guard include.remote, let bridge = tab.remoteBridge, let record = bridge.persistedRecord else { return nil }
        let runMember = bridge.isRunMember || tab.runSlot != nil ? RemoteTab.RunMember(slot: tab.runSlot, added: tab.isAddedToRun ? true : nil) : nil
        return Tab(
            id: tab.id,
            titleOverride: tab.titleOverride,
            workingDirectory: nil,
            background: tab.backgroundOverride,
            projectSeed: tab.projectBackgroundSeed.map(Seed.init),
            remote: RemoteTab(serverPin: bridge.server.pin, terminalID: record.terminalID, role: record.role.rawValue, modes: bridge.persistedModes, alertsReportedTo: bridge.persistedAlertPosition, agreed: record.agreed ? true : nil,
                              agreedToControl: record.agreedToControl ? true : nil, serverName: tab.remote?.server.savedName,
                              runMember: runMember),
            startup: startup,
            openedByAgent: tab.openedByAgent ? true : nil
        )
    }

    /// A view Pane that reads `server`, captured only while its content
    /// reads the same server: the live content of its kind, or a restored
    /// record not yet resolved, which is saved again unchanged.
    @MainActor
    private static func remoteViewPane(_ pane: PaneRuntime, server: RemoteServerRef) -> Pane? {
        guard HostLayoutSnapshot.RemoteView.kinds.contains(pane.kind) else { return nil }
        let fields: RemoteViewFields
        switch pane.content {
        case let restoring as RemoteViewRestoringPaneContent:
            guard restoring.restored.record.pin == server.pin, restoring.restored.record.kind == pane.kind else { return nil }
            fields = RemoteViewFields(restoring.restored)
        case let git as GitStatusPaneContent:
            guard git.server?.pin == server.pin else { return nil }
            fields = RemoteViewFields(gitStatusPath: git.directoryPath.isEmpty ? nil : git.directoryPath)
        case let process as ProcessStatusPaneContent:
            guard process.server?.pin == server.pin else { return nil }
            fields = RemoteViewFields(processTarget: process.target.map { target in
                if case .pinned(let pid) = target { return ProcessTarget(pid: pid, remote: process.remotePinnedProcess) }
                return ProcessTarget(target, pinnedIdentity: nil)
            })
        case let metrics as SystemMetricsPaneContent:
            guard metrics.server?.pin == server.pin else { return nil }
            fields = RemoteViewFields(metricsSort: metrics.processSort == .default ? nil : MetricsSort(metrics.processSort))
        case let logs as LogsPaneContent:
            guard logs.server?.pin == server.pin else { return nil }
            fields = RemoteViewFields(logs: logs.settings)
        default:
            return nil
        }
        return Pane(
            id: pane.id,
            isHidden: pane.isHidden,
            activeTabID: nil,
            tabs: [],
            kind: remoteViewKind,
            gitStatusPath: fields.gitStatusPath,
            processTarget: fields.processTarget,
            metricsSort: fields.metricsSort,
            logsPredicate: fields.logsPredicate,
            logsLevel: fields.logsLevel,
            remoteView: RemoteView(serverPin: server.pin, kind: pane.kind.rawValue, serverName: server.savedName)
        )
    }

    private struct RemoteViewFields {
        var gitStatusPath: String?
        var processTarget: ProcessTarget?
        var metricsSort: MetricsSort?
        var logsPredicate: String?
        var logsLevel: String?

        init(gitStatusPath: String? = nil, processTarget: ProcessTarget? = nil, metricsSort: MetricsSort? = nil) {
            self.gitStatusPath = gitStatusPath
            self.processTarget = processTarget
            self.metricsSort = metricsSort
        }

        init(logs settings: LogsStreamSettings) {
            logsPredicate = settings.isPredicateBlank ? nil : settings.predicate
            logsLevel = settings.level == .default ? nil : settings.level.rawValue
        }

        @MainActor
        init(_ restored: HostLayoutRestorer.RestoredRemoteView) {
            switch restored.spec {
            case .gitStatus(let path):
                self.init(gitStatusPath: path)
            case .processStatus(let target, _):
                self.init(processTarget: target.map { target in
                    if case .pinned(let pid) = target { return ProcessTarget(pid: pid, remote: restored.pinned) }
                    return ProcessTarget(target, pinnedIdentity: nil)
                })
            case .systemMetrics(let sort):
                self.init(metricsSort: sort == .default ? nil : MetricsSort(sort))
            case .logs(let settings):
                self.init(logs: settings)
            case .lmStudioDashboard, .unavailable:
                // `RemoteView.kinds` has neither.
                self.init()
            }
        }
    }

    @MainActor
    private static func viewPane(
        _ pane: PaneRuntime,
        gitStatusPath: String? = nil,
        processTarget: ProcessTarget? = nil,
        metricsSort: MetricsSort? = nil,
        logsPredicate: String? = nil,
        logsLevel: String? = nil
    ) -> Pane {
        Pane(
            id: pane.id,
            isHidden: pane.isHidden,
            activeTabID: nil,
            tabs: [],
            kind: pane.kind.rawValue,
            gitStatusPath: gitStatusPath,
            processTarget: processTarget,
            metricsSort: metricsSort,
            logsPredicate: logsPredicate,
            logsLevel: logsLevel
        )
    }
}

extension HostLayoutSnapshot.Session {
    /// Whether a Tab of it showed a running Project's terminal.
    nonisolated var hasRunMember: Bool {
        layout.panes.contains { $0.tabs.contains { $0.remote?.runMember != nil } }
    }
}

extension HostLayoutSnapshot.ProjectRun {
    /// What `session`, one of Project `projectID`, shows.
    init(_ session: SessionRuntime, of projectID: UUID) {
        let pin = session.runPlace?.pin ?? session.run?.pin
        let panes = session.tree.allPanes, tabs = panes.flatMap(\.tabs)
        let shown = tabs.filter { $0.remote?.server.pin == pin }.compactMap { $0.remote?.terminalID }
        let images = panes.map { ($0.id, $0.pendingImage) } + tabs.map { ($0.id, $0.pendingTabImage) }
        let pending = Dictionary(images.compactMap { id, image in image.map { (id.uuidString, $0) } }, uniquingKeysWith: { first, _ in first })
        self.init(
            serverPin: pin, projectID: projectID.uuidString, runID: session.run?.runID, folder: session.runPlace?.folder,
            closed: session.runClosed.map { $0.subtracting(shown).sorted() }, pendingImages: pending)
    }

    /// Those of the Tabs and Panes of `session` that this launch didn't build.
    mutating func addPendingImages(of held: Self?, besides session: SessionRuntime) {
        guard let waiting = held?.pendingImages else {
            pendingImages = nil
            return
        }
        let panes = session.tree.allPanes
        let shown = Set((panes.map(\.id) + panes.flatMap(\.tabs).map(\.id)).map(\.uuidString))
        pendingImages?.merge(waiting.filter { !shown.contains($0.key) }) { own, _ in own }
    }

    /// Without a readable run of its own Project `session` has none, and still
    /// shows what runs: an Update then asks rather than guesses.
    func restore(to session: SessionRuntime) {
        session.showsWhatRuns = true
        guard let projectID = session.projectID, let serverPin, self.projectID.flatMap(UUID.init(uuidString:)) == projectID else {
            session.runClosed = nil
            return
        }
        session.runClosed = closed.map(Set.init)
        session.runPlace = folder.map { SessionRunPlace(pin: serverPin, folder: $0) }
        session.run = runID.map { SessionRun(pin: serverPin, projectID: projectID, runID: $0) }
    }

    /// `session` shows an image neither while it waits for it nor when its file
    /// is gone. Nobody removed either, so the first is waited for again, and
    /// the second is no difference from what the Session is compared with.
    func restoreImages(of session: SessionRuntime, stored: HostLayoutSnapshot.Session, checkBackground: HostLayoutRestorer.CheckBackground) {
        let entries = session.projectBase?.project.layout.backgroundEntries ?? []
        let identities = Dictionary(entries.compactMap { entry -> (String, ProjectTabImage)? in
            guard let image = entry.image,
                  let digest = image.digest ?? entry.background?.imagePath.flatMap(TerminalBackgroundImageImporter.digest(ofPath:)) else { return nil }
            return (digest, image)
        }, uniquingKeysWith: { first, _ in first })
        let known = projectID.flatMap(UUID.init(uuidString:)) == session.projectID ? pendingImages : nil
        let places = known == nil ? UnsaidImages(session) : nil
        func pending(_ id: UUID, _ was: TerminalBackgroundSettings?, _ own: TerminalBackgroundSettings, _ slot: Int, _ index: Int?) -> ProjectTabImage? {
            if let image = known?[id.uuidString] { return image }
            guard let path = was?.imagePath else { return places?.image(for: own, slot: slot, tab: index) }
            return TerminalBackgroundImageImporter.digest(ofPath: path).flatMap { identities[$0] }
        }
        let stored = Dictionary(stored.layout.panes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (slot, pane) in session.tree.allPanes.enumerated() where pane.kind == .terminal {
            guard let was = stored[pane.id] else { continue }
            if let own = pane.backgroundOverride, own.imagePath == nil { pane.pendingImage = pending(pane.id, was.background, own, slot, nil) }
            for (index, tab) in pane.tabs.enumerated() {
                guard let own = tab.backgroundOverride, own.imagePath == nil else { continue }
                tab.pendingTabImage = pending(tab.id, was.tabs.first { $0.id == tab.id }?.background, own, slot, index)
            }
        }
        guard var base = session.projectBase?.project else { return }
        base.layout = base.layout.mappingBackgroundEntries { entry in
            guard entry.image == nil, let background = entry.background, background.imagePath != nil else { return entry }
            return checkBackground(background).settings.imagePath == nil ? ProjectBackgroundEntry(background: background.withImagePath(nil)) : entry
        }
        session.setProjectBase(base)
    }
}

/// What the Panes and Tabs of a Session wait for when the layout file doesn't
/// say it: an image that hadn't arrived either when the Session was last
/// compared, and whose background is otherwise as it was. A wrong guess keeps
/// an image; none would remove it from the Project without a question.
private struct UnsaidImages {
    private let entries: [ProjectBackgroundEntry]
    /// The compared Panes, if the Session still has the same places.
    private let panes: [ProjectPane]?

    init?(_ session: SessionRuntime) {
        guard let layout = session.projectBase?.project.layout else { return nil }
        entries = layout.backgroundEntries.filter { $0.image != nil && $0.background != nil && $0.background?.imagePath == nil }
        guard !entries.isEmpty else { return nil }
        let shown = session.tree.allPanes, compared = layout.panes
        let isSame = shown.count == compared.count && zip(shown, compared).allSatisfy { $0.kind == $1.kind && ($0.kind != .terminal || $0.tabs.count == $1.tabs.count) }
        panes = isSame ? compared : nil
    }

    func image(for own: TerminalBackgroundSettings, slot: Int, tab: Int?) -> ProjectTabImage? {
        if let pane = panes?[slot] {
            let (background, image) = tab.map { (pane.tabs[$0].background, pane.tabs[$0].image) } ?? (pane.background, pane.image)
            return background == own ? image : nil
        }
        let images = Set(entries.filter { $0.background == own }.compactMap(\.image))
        return images.count == 1 ? images.first : nil
    }
}

// MARK: - Held remote records

nonisolated extension HostLayoutSnapshot {
    /// A launch's remote copy and which kinds of remote record in it a
    /// closed gate kept from being built. A kind that was built follows what
    /// the user did to it, so its records are never put back.
    struct HeldRemote: Equatable, Sendable {
        var windows: [Window]
        /// Remote Tabs, held while the remote terminals gate is closed.
        var tabs: Bool
        /// View Panes that read a server, held while the remote views gate is closed.
        var views: Bool
        /// `HostLayoutSnapshot.projectBases` of that launch.
        var projectBases: [String: String] = [:]
        /// The launch's unread rows and due Reminders that have no Tab or
        /// Session here, among them those of the held ones.
        var unread: Unread?
        /// `HostLayoutSnapshot.sessionsLackingTabs` of that launch.
        var sessionsLackingTabs: [String] = []
        /// `HostLayoutSnapshot.shownRuns` of that launch.
        var projectRuns: [String: ProjectRun] = [:]

        /// For a Batty that doesn't show running Projects, so that it writes
        /// no key of theirs back.
        mutating func dropRunMembers() {
            projectRuns = [:]
            for (w, window) in windows.enumerated() {
                for (s, session) in window.sessions.enumerated() {
                    for pane in session.layout.panes where pane.tabs.contains(where: { $0.remote?.runMember != nil }) {
                        windows[w].sessions[s].layout.updatePane(id: pane.id) { pane in
                            for index in pane.tabs.indices { pane.tabs[index].remote?.runMember = nil }
                        }
                    }
                }
            }
        }

        /// Whether something of Session `id` was held back, which the open
        /// Session then lacks.
        func holds(sessionID id: UUID) -> Bool {
            guard let session = windows.flatMap(\.sessions).first(where: { $0.id == id }) else { return false }
            return session.layout.panes.contains { pane in
                (views && pane.remoteView?.record != nil) || (tabs && pane.tabs.contains { $0.remote?.record != nil })
            }
        }

        /// Without the Panes that only fill a place, for the remote copy.
        var standingAlone: HeldRemote {
            var held = self
            held.windows = windows.map { window in
                var window = window
                window.sessions = window.sessions.compactMap { session in
                    guard let layout = session.layout.standingAlone else { return nil }
                    var session = session
                    session.layout = layout
                    return session
                }
                return window
            }
            return held
        }
    }

    /// Puts the remote records of `held` (a launch's remote copy that the
    /// closed gate kept from being built) back into `fresh`. Content that was
    /// all remote was never shown, so the user can't have closed it, and it
    /// goes back; remote Tabs inside a Pane or Session that had local content
    /// follow what the user did to it.
    ///
    /// - A held remote Tab whose Pane is in `fresh` goes back at its stored
    ///   index, clamped; the Pane's active Tab stays.
    /// - A held all-remote Pane, or split of them, goes back beside its held
    ///   sibling when `fresh` has it, with the held direction, ratio and
    ///   order; otherwise the Session's root splits with it at 0.5.
    /// - A held all-remote Session goes back into its Window, else the first
    ///   Window, else a Window of its own.
    /// - Anything else held whose Pane or Session is gone is dropped.
    ///
    /// A held remote view Pane goes back by the same rules as an all-remote
    /// Pane. Only records of a kind `held` names are put back.
    ///
    /// A Pane that only fills a place (`Pane.standsAlone`) goes back with an
    /// all-remote Session, which was never shown. In any other Session it was
    /// shown, so it follows what the user did to it.
    ///
    /// A held record is skipped when `fresh` already has its Tab id or a
    /// remote Tab on the same server and terminal, or its Pane id; a record
    /// that can't be rebuilt is never put back.
    static func mergingHeld(_ fresh: [Window], held: HeldRemote) -> [Window] {
        var merger = HeldMerger(fresh: fresh, tabs: held.tabs, views: held.views)
        for window in held.windows {
            for session in window.sessions {
                merger.merge(session, from: window)
            }
        }
        return merger.windows
    }

    private struct HeldMerger {
        var windows: [Window]
        private let holdsTabs: Bool
        private let holdsViews: Bool
        private var tabIDs: Set<UUID>
        private var terminals: Set<String>
        private var paneIDs: Set<UUID>

        init(fresh: [Window], tabs holdsTabs: Bool, views holdsViews: Bool) {
            windows = fresh
            self.holdsTabs = holdsTabs
            self.holdsViews = holdsViews
            let panes = fresh.flatMap { $0.sessions.flatMap(\.layout.panes) }
            let tabs = panes.flatMap(\.tabs)
            tabIDs = Set(tabs.map(\.id))
            terminals = Set(tabs.compactMap { $0.remote?.record.map(Self.key) })
            paneIDs = Set(panes.map(\.id))
        }

        /// Every Pane of `node` is a held record: a remote view while views
        /// are held, or a terminal Pane of remote Tabs only while Tabs are.
        private func isAllHeld(_ node: Node) -> Bool {
            node.panes.allSatisfy { pane in
                pane.isRemoteView ? holdsViews : holdsTabs && pane.isAllRemote
            }
        }

        /// `isAllHeld` for a whole Session: it was never shown, whatever Panes
        /// that only fill a place it also has.
        private func isHeldSession(_ layout: Node) -> Bool {
            layout.standingAlone.map(isAllHeld) ?? false
        }

        private static func key(_ record: RemoteTab.Record) -> String {
            "\(record.pin)/\(record.terminalID)"
        }

        /// Takes a held remote Tab when it is new and can be rebuilt.
        private mutating func take(_ tab: Tab) -> Tab? {
            guard let record = tab.remote?.record, !tabIDs.contains(tab.id), !terminals.contains(Self.key(record)) else { return nil }
            tabIDs.insert(tab.id)
            terminals.insert(Self.key(record))
            return tab
        }

        /// The held all-remote subtree with only the Tabs that go back.
        private mutating func taken(_ node: Node) -> Node? {
            switch node {
            case .pane(let pane) where pane.isRemoteView:
                guard holdsViews, pane.remoteView?.record != nil, !paneIDs.contains(pane.id) else { return nil }
                paneIDs.insert(pane.id)
                return .pane(pane)
            case .pane(let pane) where !pane.standsAlone:
                return paneIDs.insert(pane.id).inserted ? .pane(pane) : nil
            case .pane(var pane):
                pane.tabs = pane.tabs.compactMap { take($0) }
                guard let first = pane.tabs.first else { return nil }
                if !pane.tabs.contains(where: { $0.id == pane.activeTabID }) { pane.activeTabID = first.id }
                return .pane(pane)
            case .split(let id, let direction, let ratio, let first, let second):
                switch (taken(first), taken(second)) {
                case let (a?, b?): return .split(id: id, direction: direction, ratio: ratio, first: a, second: b)
                case let (a?, nil): return a
                case let (nil, b?): return b
                case (nil, nil): return nil
                }
            }
        }

        mutating func merge(_ session: Session, from window: Window) {
            if isHeldSession(session.layout) {
                guard !windows.contains(where: { $0.sessions.contains { $0.id == session.id } }) else { return }
                guard let layout = taken(session.layout), layout.panes.contains(where: \.standsAlone) else { return }
                var restored = session
                restored.layout = layout
                if !layout.panes.contains(where: { $0.id == session.focusedPaneID }) { restored.focusedPaneID = nil }
                if let index = windows.firstIndex(where: { $0.id == window.id }) ?? windows.indices.first {
                    windows[index].sessions.append(restored)
                } else {
                    windows.append(Window(id: window.id, frame: window.frame, sessions: [restored], selectedSessionID: restored.id))
                }
                return
            }
            guard let (w, s) = locate(session: session.id) else {
                logDropped(session.layout, reason: "its session is gone")
                return
            }
            var layout = windows[w].sessions[s].layout
            // One that is gone is no sibling to put a held Pane beside.
            let open = Set(layout.panes.map(\.id))
            guard let held = session.layout.keeping({ $0.standsAlone || open.contains($0.id) }) else { return }
            mergeNode(held, into: &layout)
            windows[w].sessions[s].layout = layout
        }

        private mutating func mergeNode(_ held: Node, into layout: inout Node) {
            switch held {
            case .pane(let pane):
                mergeTabs(of: pane, into: &layout)
            case .split(let id, let direction, let ratio, let first, let second):
                switch (isAllHeld(first), isAllHeld(second)) {
                case (true, false):
                    insert(first, beside: second, split: (id, direction, ratio), heldFirst: true, into: &layout)
                    mergeNode(second, into: &layout)
                case (false, true):
                    mergeNode(first, into: &layout)
                    insert(second, beside: first, split: (id, direction, ratio), heldFirst: false, into: &layout)
                case (false, false):
                    mergeNode(first, into: &layout)
                    mergeNode(second, into: &layout)
                case (true, true):
                    // Only a whole Session is all remote at its root.
                    break
                }
            }
        }

        private mutating func mergeTabs(of pane: Pane, into layout: inout Node) {
            guard holdsTabs else { return }
            let remote = pane.tabs.enumerated().filter { $0.element.isRemote }
            guard !remote.isEmpty else { return }
            guard layout.panes.contains(where: { $0.id == pane.id }) else {
                logDropped(.pane(pane), reason: "its pane is gone")
                return
            }
            var taken: [(Int, Tab)] = []
            for (index, tab) in remote {
                if let tab = take(tab) { taken.append((index, tab)) }
            }
            guard !taken.isEmpty else { return }
            layout.updatePane(id: pane.id) { target in
                for (index, tab) in taken {
                    target.tabs.insert(tab, at: min(index, target.tabs.count))
                }
            }
        }

        private mutating func insert(_ held: Node, beside sibling: Node, split: (id: UUID, direction: SplitDirection, ratio: Double), heldFirst: Bool, into layout: inout Node) {
            guard !layout.containsNode(id: held.nodeID), let subtree = taken(held) else { return }
            func joined(_ other: Node, ratio: Double) -> Node {
                heldFirst
                    ? .split(id: split.id, direction: split.direction, ratio: ratio, first: subtree, second: other)
                    : .split(id: split.id, direction: split.direction, ratio: ratio, first: other, second: subtree)
            }
            if layout.replaceNode(id: sibling.nodeID, with: { joined($0, ratio: split.ratio) }) { return }
            layout = joined(layout, ratio: 0.5)
        }

        private func locate(session id: UUID) -> (Int, Int)? {
            for (w, window) in windows.enumerated() {
                if let s = window.sessions.firstIndex(where: { $0.id == id }) { return (w, s) }
            }
            return nil
        }

        private func logDropped(_ node: Node, reason: String) {
            for pane in node.panes where holdsViews {
                guard let view = pane.remoteView else { continue }
                logger.notice("dropping held remote view pane \(pane.id, privacy: .public) on \(view.serverPin?.prefix(8) ?? "-", privacy: .public): \(reason, privacy: .public)")
            }
            for tab in node.panes.flatMap(\.tabs) where holdsTabs {
                guard let remote = tab.remote else { continue }
                logger.notice("dropping held remote tab \(tab.id, privacy: .public) on \(remote.serverPin?.prefix(8) ?? "-", privacy: .public): \(reason, privacy: .public)")
            }
        }
    }
}

nonisolated extension HostLayoutSnapshot.Node {
    var nodeID: UUID {
        switch self {
        case .pane(let pane): pane.id
        case .split(let id, _, _, _, _): id
        }
    }

    /// Without the Panes that only fill a place; nil when nothing is left.
    var standingAlone: Self? { keeping(\.standsAlone) }

    /// Without the Panes that `isKept` refuses; nil when nothing is left.
    func keeping(_ isKept: (HostLayoutSnapshot.Pane) -> Bool) -> Self? {
        switch self {
        case .pane(let pane):
            return isKept(pane) ? self : nil
        case .split(let id, let direction, let ratio, let first, let second):
            switch (first.keeping(isKept), second.keeping(isKept)) {
            case let (first?, second?): return .split(id: id, direction: direction, ratio: ratio, first: first, second: second)
            case let (side?, nil), let (nil, side?): return side
            case (nil, nil): return nil
            }
        }
    }

    /// Every Pane is a terminal Pane whose every Tab is remote.
    var isAllRemote: Bool {
        panes.allSatisfy(\.isAllRemote)
    }

    func containsNode(id: UUID) -> Bool {
        if nodeID == id { return true }
        if case .split(_, _, _, let first, let second) = self {
            return first.containsNode(id: id) || second.containsNode(id: id)
        }
        return false
    }

    /// Replaces the node with `id`; false when there is none.
    mutating func replaceNode(id: UUID, with make: (Self) -> Self) -> Bool {
        if nodeID == id {
            self = make(self)
            return true
        }
        guard case .split(let splitID, let direction, let ratio, var first, var second) = self else { return false }
        if first.replaceNode(id: id, with: make) || second.replaceNode(id: id, with: make) {
            self = .split(id: splitID, direction: direction, ratio: ratio, first: first, second: second)
            return true
        }
        return false
    }

    mutating func updatePane(id: UUID, _ change: (inout HostLayoutSnapshot.Pane) -> Void) {
        _ = replaceNode(id: id) { node in
            guard case .pane(var pane) = node else { return node }
            change(&pane)
            return .pane(pane)
        }
    }
}

extension HostLayoutSnapshot.Seed {
    init(_ seed: ProjectBackgroundSeed) {
        self.init(slot: seed.slot, tab: seed.tab, value: seed.value)
    }
}

// MARK: - Restore

/// Builds Window, Session, Pane and Tab runtimes from a snapshot. Every Tab is
/// made by `makeTab`, given the Session's Theme so it starts in it, so the
/// restore pass can give it a waiting bridge. Every view Pane's content is
/// made by `makeViewContent`.
///
/// `checkBackground` vets every stored background before it is applied, as
/// `openProject` does, and returns it without an image that can't be shown.
/// A Session keeps its stored Project link here; the caller drops the links
/// whose Project is gone (`SessionRuntime.unlinkProject`).
///
/// A remote Tab is made by `remote.makeTab`, only while the remote terminals
/// gate is open; otherwise it is skipped, and a Pane left with no Tab is
/// dropped rather than built as a fresh local shell.
///
/// A view Pane that read a server gets its content from `remote.makeView`,
/// only while the remote views gate is open (`viewsOpen`); otherwise it is
/// skipped. It is never given `makeViewContent`'s local content.
@MainActor
enum HostLayoutRestorer {
    typealias MakeTab = (HostLayoutSnapshot.Tab, ThemePair?) -> TabRuntime
    /// The second argument finds a Tab of the restored Session by id.
    typealias MakeRemoteView = @MainActor (RestoredRemoteView, @escaping (UUID) -> TabRuntime?) -> (any PaneContentLifecycle)?

    /// What a restored view Pane that reads a server shows: its record, the
    /// spec of its real kind, and for a pinned process its start time and name.
    struct RestoredRemoteView: Equatable {
        var record: HostLayoutSnapshot.RemoteView.Record
        var spec: ViewSpec
        var pinned: RemotePinnedProcess?
    }

    struct RemoteRestore {
        var terminalsOpen: Bool
        var viewsOpen: Bool
        var makeView: MakeRemoteView
        var makeTab: (HostLayoutSnapshot.Tab, HostLayoutSnapshot.RemoteTab.Record, ThemePair?) -> TabRuntime?

        init(
            terminalsOpen: Bool,
            viewsOpen: Bool = false,
            makeView: @escaping MakeRemoteView = { _, _ in nil },
            makeTab: @escaping (HostLayoutSnapshot.Tab, HostLayoutSnapshot.RemoteTab.Record, ThemePair?) -> TabRuntime?
        ) {
            self.terminalsOpen = terminalsOpen
            self.viewsOpen = viewsOpen
            self.makeView = makeView
            self.makeTab = makeTab
        }

        static let closed = RemoteRestore(terminalsOpen: false) { _, _, _ in nil }

        func builds(_ tab: HostLayoutSnapshot.Tab) -> Bool {
            guard let remote = tab.remote else { return true }
            return terminalsOpen && remote.record != nil
        }
    }
    typealias CheckBackground = (TerminalBackgroundSettings) -> (settings: TerminalBackgroundSettings, problem: BackgroundImageState?)
    /// The second argument finds a Tab of the restored Session by id.
    typealias MakeViewContent = @MainActor (ViewSpec, @escaping (UUID) -> TabRuntime?) -> (any PaneContentLifecycle)?

    /// What a restored view Pane shows.
    enum ViewSpec: Equatable {
        case gitStatus(path: String)
        case processStatus(target: ProcessStatusPaneContent.Target?, pinnedIdentity: ProcessInspector.ListedIdentity?)
        case systemMetrics(sort: ProcessRowSort)
        case logs(LogsStreamSettings)
        case lmStudioDashboard
        /// The stored Pane of a kind this build doesn't know or offer.
        case unavailable(ProjectPane)
    }

    static func liveViewContent(_ spec: ViewSpec, tabLookup: @escaping (UUID) -> TabRuntime?) -> (any PaneContentLifecycle)? {
        switch spec {
        case .gitStatus(let path):
            if path == Project.noLocalFolderPath { return MissingFolderGitStatusSource.content(path: path) }
            return GitStatusPaneContent(directoryPath: path)
        case .processStatus(let target, let pinnedIdentity):
            return ProcessStatusPaneContent(target: target, restoredPin: .init(identity: pinnedIdentity), tabLookup: tabLookup)
        case .systemMetrics(let sort):
            let content = SystemMetricsPaneContent()
            content.setProcessSort(sort)
            return content
        case .logs(let settings):
            return LogsPaneContent(settings: settings)
        case .lmStudioDashboard:
            return PaneRuntime.makeContent(for: .lmStudioDashboard)
        case .unavailable(let stored):
            return UnavailableViewPaneContent(storedPane: stored)
        }
    }

    static func makeWindows(
        _ snapshot: HostLayoutSnapshot,
        bellFeed: BellFeedStore,
        firedReminders: FiredReminderStore,
        nameCache: SessionNameCache,
        localFolders: LocalFolders = LocalFolders(),
        checkBackground: @escaping CheckBackground = { ($0, nil) },
        makeViewContent: @escaping MakeViewContent = liveViewContent,
        flags: FeatureFlags = FeatureFlags(sharedProjectImages: false),
        remote: RemoteRestore = .closed,
        makeTab: @escaping MakeTab
    ) -> [WindowRuntime] {
        let runs = flags.projectRuns ? snapshot.shownRuns : [:]
        return snapshot.restorable.compactMap { window in
            // The Session that ends up selected, worked out first so only its
            // view Panes are resumed and every other Session's stay suspended.
            let buildable = window.sessions.filter { $0.layout.panes.contains { $0.standsAlone && isBuildable($0, flags: flags, remote: remote) } }
            let selected = window.selectedSessionID.flatMap { id in buildable.contains { $0.id == id } ? id : nil } ?? buildable.first?.id
            let sessions = window.sessions.compactMap {
                makeSession($0, isSelected: $0.id == selected, checkBackground: checkBackground, makeViewContent: makeViewContent, flags: flags, remote: remote, makeTab: makeTab)
            }
            guard !sessions.isEmpty else { return nil }
            for session in sessions where session.projectID != nil {
                session.lacksUnsavedTabs = snapshot.sessionsLackingTabs?.contains(session.id.uuidString) == true
                let run = runs[session.id.uuidString]
                run?.restore(to: session)
                if let base = snapshot.projectBases?[session.id.uuidString].flatMap(SessionProjectBase.init(text:)),
                   base.project.id == session.projectID {
                    session.projectBase = base
                }
                if let run, let stored = window.sessions.first(where: { $0.id == session.id }) {
                    run.restoreImages(of: session, stored: stored, checkBackground: checkBackground)
                }
            }
            let runtime = WindowRuntime(id: WindowID(window.id), sessions: sessions, bellFeed: bellFeed, firedReminders: firedReminders, nameCache: nameCache, localFolders: localFolders)
            if let selected, sessions.contains(where: { $0.id == selected }) {
                // Arrange first, select last: every Session's tree is built.
                runtime.selectedSessionID = selected
            }
            return runtime
        }
    }

    /// Nil when no Pane of `session` that stands alone can be built. Every view Pane is made
    /// suspended; when `isSelected`, the visible ones are resumed once the
    /// Session's tree exists.
    static func makeSession(
        _ session: HostLayoutSnapshot.Session,
        isSelected: Bool = true,
        checkBackground: @escaping CheckBackground = { ($0, nil) },
        makeViewContent: @escaping MakeViewContent = liveViewContent,
        flags: FeatureFlags = FeatureFlags(sharedProjectImages: false),
        remote: RemoteRestore = .closed,
        makeTab: @escaping MakeTab
    ) -> SessionRuntime? {
        let built = session.layout.panes.filter { isBuildable($0, flags: flags, remote: remote) }
        guard built.contains(where: \.standsAlone) else {
            logger.notice("not restoring session \(session.id, privacy: .public): no Pane of a kind this build restores")
            return nil
        }
        // At least one Pane must stay visible.
        let unhideAll = built.allSatisfy(\.isHidden)
        // The tree doesn't exist while its Panes are made.
        let box = TreeBox()
        let context = NodeContext(
            unhideAll: unhideAll,
            theme: session.themeOverride,
            keepsSeeds: session.projectID != nil,
            checkBackground: checkBackground,
            makeViewContent: makeViewContent,
            flags: flags,
            tabLookup: { tabID in box.tree?.allPanes.flatMap(\.tabs).first(where: { $0.id == tabID }) },
            makeTab: makeTab,
            remote: remote
        )
        guard let root = makeNode(session.layout, context),
              root.allLeafPanes.contains(where: { HostLayoutSnapshot.standsAlone($0.kind) }) else { return nil }
        let colorIndex = SessionColor.allCases.indices.contains(session.colorIndex) ? session.colorIndex : 0
        let runtime = SessionRuntime(
            id: session.id,
            title: session.title,
            tree: SplitTree(root: root),
            notificationsMuted: session.notificationsMuted,
            titleOverride: session.titleOverride,
            colorIndex: colorIndex,
            colorOverride: session.colorOverride
        )
        box.tree = runtime.tree
        // View Panes were made suspended, since a Process Status Pane can't
        // find the Tab it follows until the tree exists.
        if isSelected {
            for pane in runtime.tree.allPanes where pane.kind != .terminal && !pane.isHidden {
                pane.content?.setVisible(true)
            }
        }
        if let focused = session.focusedPaneID,
           let pane = runtime.tree.allPanes.first(where: { $0.id == focused }), !pane.isHidden {
            runtime.tree.focusedPaneID = focused
        } else if let visible = root.firstVisibleLeafPaneID {
            // `SplitTree.init` focuses the first Pane, hidden or not.
            runtime.tree.focusedPaneID = visible
        }
        runtime.isPaneListExpanded = session.isPaneListExpanded
        if let stored = session.reminder {
            if let reminder = stored.sessionReminder {
                runtime.reminder = reminder
            } else {
                logger.notice("dropping a stored reminder with no known target on session \(session.id, privacy: .public)")
            }
        }
        if session.appearancePicked == true {
            runtime.appearancePicked = true
        }
        if session.projectID == nil, let picked = session.pickedSymbolName {
            runtime.pickedSymbolName = picked
            runtime.sessionSymbolName = picked
        }
        // After the automatic pick, so the user's own symbol is what shows. A
        // name this Mac doesn't have stays: another macOS version may have it.
        if session.projectID == nil, let chosen = session.chosenSymbolName, !chosen.isEmpty {
            runtime.sessionSymbolName = chosen
            runtime.symbolOverride = true
        }
        if session.projectID == nil, let look = session.formerProjectLook {
            runtime.formerProjectLook = SessionLook(rawValue: look)
        }
        if let projectID = session.projectID {
            runtime.linkProject(id: projectID, symbol: session.projectSymbol.flatMap(ProjectSymbol.init(rawValue:)), symbolName: session.projectSymbolName)
            if let pin = session.remoteServerPin, !pin.isEmpty {
                runtime.remoteOverride = ProjectRemote(serverKeyHash: pin, serverName: session.remoteServerName ?? "", rootPath: RemoteCreateRule.nonEmpty(session.remoteRoot) ?? "~")
            }
            if let pin = session.landedServerPin, !pin.isEmpty, let root = RemoteCreateRule.nonEmpty(session.landedRoot) {
                runtime.landedHere = ProjectRemote(serverKeyHash: pin, serverName: session.landedServerName ?? "", rootPath: root)
            }
        }
        if let theme = session.themeOverride {
            runtime.themeOverride = theme
        }
        if let stored = session.background {
            let checked = checkBackground(stored)
            // A Project Session that lost its image keeps waiting for it, so
            // Update Project doesn't save the gap over the Project's image.
            let lostImage = checked.problem != nil && session.projectID != nil
            runtime.restoreBackgroundOverride(
                checked.settings,
                pending: session.projectImagePending == true || lostImage,
                problem: session.projectID != nil ? checked.problem : nil
            )
        } else if session.projectImagePending == true, session.projectID != nil {
            runtime.restoreBackgroundOverride(nil, pending: true, problem: nil)
        }
        return runtime
    }

    private final class TreeBox {
        weak var tree: SplitTree?
    }

    private struct NodeContext {
        let unhideAll: Bool
        let theme: ThemePair?
        let keepsSeeds: Bool
        let checkBackground: CheckBackground
        let makeViewContent: MakeViewContent
        let flags: FeatureFlags
        let tabLookup: (UUID) -> TabRuntime?
        let makeTab: MakeTab
        let remote: RemoteRestore

        func seed(_ stored: HostLayoutSnapshot.Seed?) -> ProjectBackgroundSeed? {
            guard keepsSeeds, let stored else { return nil }
            return ProjectBackgroundSeed(slot: stored.slot, tab: stored.tab, value: stored.value.map { checkBackground($0).settings })
        }
    }

    /// The view kinds a restore rebuilds; a nil kind is a terminal Pane. A
    /// Logs Pane is rebuilt only in a build that offers the kind.
    private static func viewKind(_ pane: HostLayoutSnapshot.Pane, flags: FeatureFlags) -> PaneContentKind? {
        guard let raw = pane.kind, let kind = PaneContentKind(rawValue: raw), isRestorable(kind, flags: flags) else { return nil }
        return kind
    }

    private static func isRestorable(_ kind: PaneContentKind, flags: FeatureFlags) -> Bool {
        switch kind {
        case .gitStatus, .processStatus, .systemMetrics, .lmStudioDashboard, .unavailable: true
        case .logs: kind.isOffered(flags: flags)
        case .terminal: false
        }
    }

    private static func isBuildable(_ pane: HostLayoutSnapshot.Pane, flags: FeatureFlags, remote: RemoteRestore) -> Bool {
        if let view = pane.remoteView {
            guard remote.viewsOpen, let record = view.record else { return false }
            return isRestorable(record.kind, flags: flags)
        }
        guard pane.kind == nil else { return viewKind(pane, flags: flags).flatMap { viewSpec(pane, kind: $0) } != nil }
        return pane.tabs.isEmpty || pane.tabs.contains { remote.builds($0) }
    }

    /// `home` is the Git Status folder when none was saved: this Mac's home
    /// for a local Pane, `~` (the server's) for one that reads a server.
    private static func viewSpec(_ pane: HostLayoutSnapshot.Pane, kind: PaneContentKind, home: String = NSHomeDirectory()) -> ViewSpec? {
        switch kind {
        case .gitStatus: .gitStatus(path: pane.gitStatusPath ?? home)
        case .processStatus: .processStatus(target: pane.processTarget?.target, pinnedIdentity: pane.processTarget?.pinnedIdentity)
        case .systemMetrics: .systemMetrics(sort: pane.metricsSort?.sort ?? .default)
        case .logs: .logs(LogsStreamSettings(
            predicate: pane.logsPredicate ?? "",
            level: pane.logsLevel.flatMap(LogsQueryLevel.init(rawValue:)) ?? .default
        ))
        case .lmStudioDashboard: .lmStudioDashboard
        case .unavailable: pane.unavailablePane.map { .unavailable($0) }
        case .terminal: nil
        }
    }

    private static func makeNode(_ node: HostLayoutSnapshot.Node, _ context: NodeContext) -> SplitTreeNode? {
        switch node {
        case .pane(let pane):
            if pane.isRemoteView {
                return makeRemoteViewPane(pane, context).map(SplitTreeNode.leaf)
            }
            if pane.kind != nil {
                return makeViewPane(pane, context).map(SplitTreeNode.leaf)
            }
            let tabs = pane.tabs.compactMap { stored -> TabRuntime? in
                guard let tab = makeTab(stored, context) else { return nil }
                if stored.openedByAgent == true { tab.markOpenedByAgent() }
                if !tab.isRemote, let command = stored.command { tab.commandRun.restore(command) }
                if let background = stored.background {
                    tab.restoreBackgroundOverride(context.checkBackground(background).settings, pendingImage: nil)
                }
                tab.projectBackgroundSeed = context.seed(stored.projectSeed)
                if context.keepsSeeds {
                    if !tab.isRemote { tab.unopenedProjectFolder = stored.unopenedFolder }
                    tab.projectStartupCommand = stored.startup?.command
                    tab.startupCommandRecord = stored.startup.map { $0.unsure == true ? .unsure : .sure } ?? .notRecorded
                }
                return tab
            }
            // Every Tab was a remote one that can't be built: a Pane with no
            // Tabs would start a local shell.
            if tabs.isEmpty, !pane.tabs.isEmpty { return nil }
            let runtime = PaneRuntime(id: pane.id, tabs: tabs.isEmpty ? nil : tabs, isHidden: pane.isHidden && !context.unhideAll)
            if let active = pane.activeTabID, tabs.contains(where: { $0.id == active }) {
                runtime.activeTabID = active
            }
            if let background = pane.background {
                runtime.restoreBackgroundOverride(context.checkBackground(background).settings)
            }
            runtime.projectBackgroundSeed = context.seed(pane.projectSeed)
            return .leaf(runtime)
        case .split(let id, let direction, let ratio, let first, let second):
            switch (makeNode(first, context), makeNode(second, context)) {
            case let (left?, right?):
                return .split(id: id, direction: direction, ratio: SplitRatio(min(max(ratio, 0.05), 0.95)), left: left, right: right)
            case let (left?, nil):
                return left
            case let (nil, right?):
                return right
            case (nil, nil):
                return nil
            }
        }
    }

    private static func makeTab(_ stored: HostLayoutSnapshot.Tab, _ context: NodeContext) -> TabRuntime? {
        guard let remote = stored.remote else { return context.makeTab(stored, context.theme) }
        guard let record = remote.record else {
            logger.notice("not restoring remote tab \(stored.id, privacy: .public): its record is incomplete")
            return nil
        }
        guard context.remote.terminalsOpen else {
            logger.notice("not restoring remote tab \(stored.id, privacy: .public) on \(record.pin.prefix(8), privacy: .public): remote terminals are off")
            return nil
        }
        guard let tab = context.remote.makeTab(stored, record, context.theme) else { return nil }
        logger.notice("restoring remote tab \(stored.id, privacy: .public) on \(record.pin.prefix(8), privacy: .public) terminal \(record.terminalID, privacy: .public) as \(record.role.rawValue, privacy: .public)")
        return tab
    }

    private static func makeViewPane(_ pane: HostLayoutSnapshot.Pane, _ context: NodeContext) -> PaneRuntime? {
        guard let kind = viewKind(pane, flags: context.flags), let spec = viewSpec(pane, kind: kind) else {
            logger.notice("not restoring a Pane of kind \(pane.kind ?? "", privacy: .public)")
            return nil
        }
        return PaneRuntime(
            id: pane.id,
            isHidden: pane.isHidden && !context.unhideAll,
            kind: kind,
            isSessionSelected: false,
            contentFactory: { _ in context.makeViewContent(spec, context.tabLookup) }
        )
    }

    /// The Pane reads its server from the start: its source is the server
    /// under its saved name until the paired servers load, and its
    /// content comes only from `remote.makeView`.
    private static func makeRemoteViewPane(_ pane: HostLayoutSnapshot.Pane, _ context: NodeContext) -> PaneRuntime? {
        guard let record = pane.remoteView?.record else {
            logger.notice("not restoring a remote view Pane \(pane.id, privacy: .public): its record is incomplete")
            return nil
        }
        guard context.remote.viewsOpen else {
            logger.notice("not restoring a remote \(record.kind.rawValue, privacy: .public) Pane on \(record.pin.prefix(8), privacy: .public): remote views are off")
            return nil
        }
        guard isRestorable(record.kind, flags: context.flags),
              let spec = viewSpec(pane, kind: record.kind, home: "~") else {
            logger.notice("not restoring a remote Pane of kind \(record.kind.rawValue, privacy: .public)")
            return nil
        }
        let pinned = record.kind == .processStatus ? pane.processTarget?.remotePinned : nil
        // The local identity check doesn't apply to a server's pid.
        let remoteSpec: ViewSpec = if case .processStatus(let target, _) = spec { .processStatus(target: target, pinnedIdentity: nil) } else { spec }
        let restored = RestoredRemoteView(record: record, spec: remoteSpec, pinned: pinned)
        logger.notice("restoring a remote \(record.kind.rawValue, privacy: .public) Pane \(pane.id, privacy: .public) on \(record.pin.prefix(8), privacy: .public)")
        return PaneRuntime(
            id: pane.id,
            isHidden: pane.isHidden && !context.unhideAll,
            kind: record.kind,
            source: .server(RemoteServerRef(pin: record.pin, savedName: pane.remoteView?.serverName)),
            isSessionSelected: false,
            contentFactory: { _ in context.remote.makeView(restored, context.tabLookup) }
        )
    }
}

// MARK: - Restored images

/// Vets a restored background's image. A Project's copy and a downloaded copy
/// live in folders that outlast a quit, so they are kept when intact. A copy a
/// Session, Pane or Tab picked lives in a folder named for the process that
/// picked it, which the first import of a later process deletes, so it is
/// copied into this process's folder. Anything else loses its image, the way
/// `ProjectBackgroundLibrary.checked` drops one at a Project open.
@MainActor
struct HostLayoutImageCheck {
    let library: ProjectBackgroundLibrary
    /// This process's folder for picked copies; its siblings are earlier
    /// processes'.
    let processFolder: URL

    func callAsFunction(_ value: TerminalBackgroundSettings) -> (settings: TerminalBackgroundSettings, problem: BackgroundImageState?) {
        guard let path = value.imagePath else { return (value, nil) }
        let state = library.imageState(ofPath: path)
        if state == .usable { return (value, nil) }
        if let adopted = adoptPickedCopy(path) { return (value.withImagePath(adopted), nil) }
        let problem: BackgroundImageState = FileManager.default.fileExists(atPath: path) ? state : .missing
        logger.error("restored background image not used (\(String(describing: problem), privacy: .public)): \(path, privacy: .private)")
        return (value.withImagePath(nil), problem)
    }

    private func adoptPickedCopy(_ path: String) -> String? {
        let parent = processFolder.deletingLastPathComponent()
        let root = (parent.path as NSString).pathComponents
        let components = (path as NSString).pathComponents
        guard components.count == root.count + 3, Array(components.prefix(root.count)) == root,
              Int32(components[root.count]) != nil
        else { return nil }
        let source = parent.appendingPathComponent(components[root.count], isDirectory: true)
        guard TerminalBackgroundImageImporter.inspect(path: path, directory: source) == .usable,
              TerminalBackgroundImageImporter.isWithinPixelLimit(path: path)
        else { return nil }
        return TerminalBackgroundImageImporter.adopt(path: path, from: [source], into: processFolder)
    }
}

// MARK: - File

/// Where the snapshot lives: `terminal-layout.json` in the variant's
/// Application Support folder (`Batty Beta` for the experiment).
nonisolated struct HostLayoutFile: Sendable {
    static let fileName = "terminal-layout.json"

    /// The two steps a full or read-only disk makes fail, so a test can.
    struct Operations: Sendable {
        var write: @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
        var move: @Sendable (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }
    }

    let url: URL
    private let operations: Operations

    init(url: URL, operations: Operations = Operations()) {
        UserDataFolders.checkNotRealUserData(url, "HostLayoutFile")
        self.url = url
        self.operations = operations
    }

    @MainActor
    static func standard(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> HostLayoutFile? {
        standardURL(bundleIdentifier: bundleIdentifier).map { HostLayoutFile(url: $0) }
    }

    @MainActor
    static func standardURL(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        processBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> URL? {
        guard let support = UserDataFolders.applicationSupport(processBundleIdentifier: processBundleIdentifier) else { return nil }
        return support
            .appendingPathComponent(SessionNameCache.resolvedDirectoryName(bundleIdentifier: bundleIdentifier), isDirectory: true)
            .appendingPathComponent(fileName)
    }

    enum Problem: Error, Sendable, Equatable {
        /// The file is there but its bytes can't be read.
        case unreadable
        case damaged
        case otherSchema(Int)
    }

    enum Loaded: Sendable, Equatable {
        case missing
        /// `losses` is how many values had to be left out.
        case loaded(HostLayoutSnapshot, losses: Int)
        case failed(Problem)

        /// Whether overwriting or removing the file loses nothing.
        var isClean: Bool {
            switch self {
            case .missing: true
            case .loaded(_, let losses): losses == 0
            case .failed: false
            }
        }
    }

    func load() -> Loaded {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch {
            logger.error("layout snapshot can't be read: \(error.localizedDescription, privacy: .public)")
            return .failed(.unreadable)
        }
        let loaded = HostLayoutSnapshot.load(data)
        if case .failed(let problem) = loaded {
            logger.error("layout snapshot at \(url.path, privacy: .public) not used: \(String(describing: problem), privacy: .public)")
        }
        return loaded
    }

    func read() -> HostLayoutSnapshot? {
        guard case .loaded(let snapshot, _) = load() else { return nil }
        return snapshot
    }

    func write(_ data: Data) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try operations.write(data, url)
        // It holds unread texts (`HostLayoutSnapshot.unread`). Each atomic
        // write makes a new file.
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            logger.error("layout snapshot can't be made private: \(error.localizedDescription, privacy: .public)")
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Set aside

    static let setAsidePrefix = "terminal-layout.unreadable-"
    static let setAsideLimit = 3

    /// Renames the file to `terminal-layout.unreadable-<date>.json` beside
    /// itself, which needs neither read access nor free space, and keeps the
    /// newest three. Batty never reads them back.
    func setAside(now: Date = Date()) throws {
        let folder = url.deletingLastPathComponent()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now)
        var number = 1
        var target: URL
        repeat {
            target = folder.appendingPathComponent(Self.setAsidePrefix + stamp + (number == 1 ? "" : "-\(number)") + ".json")
            number += 1
        } while FileManager.default.fileExists(atPath: target.path)
        try operations.move(url, target)
        logger.notice("layout snapshot set aside as \(target.lastPathComponent, privacy: .public)")
        for old in setAsideFiles().dropLast(Self.setAsideLimit) {
            try? FileManager.default.removeItem(at: old)
        }
    }

    /// Oldest first.
    func setAsideFiles() -> [URL] {
        let folder = url.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.compactMap { name -> (stamp: String, number: Int, url: URL)? in
            guard name.hasPrefix(Self.setAsidePrefix), name.hasSuffix(".json") else { return nil }
            let parts = name.dropFirst(Self.setAsidePrefix.count).dropLast(5).split(separator: "-")
            guard parts.count == 2 || parts.count == 3, parts.allSatisfy({ Int($0) != nil }) else { return nil }
            return ("\(parts[0])-\(parts[1])", parts.count == 3 ? Int(parts[2]) ?? 1 : 1, folder.appendingPathComponent(name))
        }
        .sorted { ($0.stamp, $0.number) < ($1.stamp, $1.number) }
        .map(\.url)
    }
}
