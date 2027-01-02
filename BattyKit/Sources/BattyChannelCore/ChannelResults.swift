// ChannelResults.swift

import Foundation

/// `hello`: what the answering Batty can do here.
public nonisolated struct ChannelHello: Codable, Sendable, Equatable {
    public struct Verb: Codable, Sendable, Equatable {
        public let verb: String
        /// Whether the user is asked first. Always false; 1.6.7 to 1.6.10 asked, and read this.
        public let asks: Bool
    }

    public let verbs: [Verb]

    /// Pass the verbs that have a handler, not `ChannelVerb.allCases`.
    public init(handled: [ChannelVerb]) {
        verbs = handled.map { Verb(verb: $0.rawValue, asks: false) }
    }
}

/// `id`: the ids as `batty id --json` names them, and the server's name on this Mac.
public nonisolated struct ChannelIdentity: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let paneID: UUID
    public let tabID: UUID
    public let server: String?

    public init(sessionID: UUID, paneID: UUID, tabID: UUID, server: String?) {
        self.sessionID = sessionID
        self.paneID = paneID
        self.tabID = tabID
        self.server = server
    }
}

/// `project.create` and `project.edit`: what was saved, for what the request named. Names no path
/// on this Mac. A Batty before 1.6.11 had the user save, and leaves out a value that they changed
/// to one the request couldn't name.
public nonisolated struct ChannelProject: Codable, Sendable, Equatable {
    public struct Background: Codable, Sendable, Equatable {
        public let set: String
        public let image: String
        public let opacity: Int?

        public init(set: String, image: String, opacity: Int?) {
            self.set = set
            self.image = image
            self.opacity = opacity
        }
    }

    public let created: Bool
    /// False when the Project was already as asked.
    public let changed: Bool
    /// `this-mac`: the Mac that answers.
    public let storedOn: String
    /// From a Batty before 1.6.11 also there when the user typed another name for a new Project.
    public var name: String?
    /// A palette color, else `colorHex`. The same goes for `symbol` and `symbolName`.
    public var color: String?
    public var colorHex: String?
    public var symbol: String?
    public var symbolName: String?
    public var themeDark: String?
    public var themeLight: String?
    public var shared: Bool?
    public var background: Background?
    public var terminalOpacity: Int?
    /// The asking server, its folder there, and whether the Project opens there.
    public var remote: String?
    public var remoteRoot: String?
    public var opensOn: String?
    /// About what the request asked for, and which of the Session's Tabs a new Project doesn't have
    /// as they are.
    public var warnings: [String]?

    public init(created: Bool, changed: Bool, storedOn: String = "this-mac") {
        self.created = created
        self.changed = changed
        self.storedOn = storedOn
    }
}

/// `project.list`: the saved Projects that the user has opened on the asking server or saved from it. Nothing in it tells whether
/// there are others.
public nonisolated struct ChannelProjectList: Codable, Sendable, Equatable {
    public struct Project: Codable, Sendable, Equatable {
        public let id: UUID
        public let name: String
        /// On the server, from `~` in the home folder there; `batty` prints it whole in its JSON.
        public let folder: String
        /// The nearest palette color.
        public let color: String
        public let symbol: String
        public let panes: Int
        /// In a Session on the asking server.
        public let isOpen: Bool
        /// False when it has views of the user's Mac: only the user opens it.
        public let opens: Bool

        public init(id: UUID, name: String, folder: String, color: String, symbol: String, panes: Int, isOpen: Bool, opens: Bool) {
            self.id = id
            self.name = name
            self.folder = folder
            self.color = color
            self.symbol = symbol
            self.panes = panes
            self.isOpen = isOpen
            self.opens = opens
        }
    }

    public let projects: [Project]
    /// The asking server's name on the Mac that answers.
    public let server: String
    /// How many of these `fitted` left out.
    public let omitted: Int?

    public init(projects: [Project], server: String, omitted: Int? = nil) {
        self.projects = projects
        self.server = server
        self.omitted = omitted
    }

    /// The first Projects that fit an answer of `maxBytes`.
    public func fitted(maxBytes: Int = ChannelLimits.maxBytes) -> ChannelProjectList {
        var left = maxBytes - ChannelLimits.envelopeBytes - ((try? ChannelJSON.compactData(server).count) ?? 0)
        let kept = projects.prefix { project in
            // One more for the comma.
            left -= ((try? ChannelJSON.compactData(project).count) ?? left) + 1
            return left >= 0
        }
        return kept.count == projects.count ? self : ChannelProjectList(projects: Array(kept), server: server, omitted: projects.count - kept.count)
    }
}

/// `project.open`.
public nonisolated struct ChannelProjectOpened: Codable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    /// False when it was open there already.
    public let created: Bool
    /// Whether its Session is in front in its Window.
    public let focused: Bool
    /// What the program can't take for granted: not all of it runs or can be used.
    public let note: String?

    public init(id: UUID, name: String, created: Bool, focused: Bool, note: String? = nil) {
        self.id = id
        self.name = name
        self.created = created
        self.focused = focused
        self.note = note
    }
}

/// `session.rename` and `session.set`: only what the request named. A value that is automatic or
/// cleared now is left out.
public nonisolated struct ChannelSessionEdit: Codable, Sendable, Equatable {
    public let sessionID: UUID
    /// False when the Session was already as asked.
    public let changed: Bool
    /// `name` and `title` are the same, as in the local reply.
    public var name: String?
    public var title: String?
    public var color: String?
    public var symbol: String?
    public var symbolName: String?
    public var themeDark: String?
    public var themeLight: String?

    public init(sessionID: UUID, changed: Bool) {
        self.sessionID = sessionID
        self.changed = changed
    }
}

/// `tab.rename`: `title` is left out after a reset, because Batty may make the automatic one from
/// folders on this Mac.
public nonisolated struct ChannelTabEdit: Codable, Sendable, Equatable {
    public let tabID: UUID
    public let changed: Bool
    public let title: String?

    public init(tabID: UUID, changed: Bool, title: String?) {
        self.tabID = tabID
        self.changed = changed
        self.title = title
    }
}

/// `background.apply`: what the request named, never where a picture is kept.
public nonisolated struct ChannelBackgroundEdit: Codable, Sendable, Equatable {
    /// `session`, `pane` or `tab`.
    public let level: String
    public let id: UUID
    public let changed: Bool
    public var set: String?
    public var image: String?
    public var imageOpacityPercent: Int?
    public var terminalOpacityPercent: Int?
    public let followsNextLevel: Bool

    public init(level: String, id: UUID, changed: Bool, followsNextLevel: Bool) {
        self.level = level
        self.id = id
        self.changed = changed
        self.followsNextLevel = followsNextLevel
    }
}

/// `background.list`: the names of all of Batty's own pictures, with their descriptions only when the
/// request names a set. All of them would not fit an answer. Nothing in it depends on which
/// pictures are downloaded.
public nonisolated struct ChannelBackgroundList: Codable, Sendable, Equatable {
    public struct Image: Codable, Sendable, Equatable {
        public let set: String
        public let title: String
        public let description: String?

        public init(set: String, title: String, description: String? = nil) {
            self.set = set
            self.title = title
            self.description = description
        }
    }

    /// Why there are no pictures, when Batty has no catalog of them.
    public static let notLoadedNote = "Batty hasn't loaded its Background Sets. They load when the user opens Background Sets in Batty on their Mac."
    public static let nameASetNote = "Name a set to get a description of each of its images too."

    public let images: [Image]
    /// How many `fitted` left out.
    public let omitted: Int?
    public let note: String?

    public init(images: [Image], omitted: Int? = nil, note: String? = nil) {
        self.images = images
        self.omitted = omitted
        self.note = note
    }

    /// The first pictures that fit an answer of `maxBytes`.
    public func fitted(maxBytes: Int = ChannelLimits.maxBytes) -> ChannelBackgroundList {
        var left = maxBytes - ChannelLimits.envelopeBytes - ((try? ChannelJSON.compactData(note).count) ?? 0)
        let kept = images.prefix { image in
            // One more for the comma.
            left -= ((try? ChannelJSON.compactData(image).count) ?? left) + 1
            return left >= 0
        }
        return kept.count == images.count ? self : ChannelBackgroundList(images: Array(kept), omitted: images.count - kept.count, note: note)
    }
}

/// One Reminder of the requesting terminal's Session.
public nonisolated struct ChannelReminder: Codable, Sendable, Equatable {
    public let id: UUID
    public var sessionID: UUID?
    /// `pending` or `due`.
    public var state: String?
    /// `instant` or `tomorrow`; pending ones only.
    public var kind: String?
    /// ISO 8601 UTC. Left out when only the user's own settings decide the time.
    public var dueAt: String?
    public var note: String?
    /// True for every Reminder that no program on the asking server set, whether it has a text or
    /// not: what the user wrote is never told.
    public var noteWithheld: Bool?
    /// Due ones only.
    public var read: Bool?

    public init(id: UUID) {
        self.id = id
    }
}

/// `reminder.list`: at most one due and one pending Reminder.
public nonisolated struct ChannelReminderList: Codable, Sendable, Equatable {
    public let reminders: [ChannelReminder]

    public init(reminders: [ChannelReminder]) {
        self.reminders = reminders
    }
}

/// `session.remind` and `reminder.cancel`. Never holds the text of a Reminder that was there.
public nonisolated struct ChannelReminderEdit: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let changed: Bool
    /// The Reminder set.
    public var reminder: ChannelReminder?
    /// `session.remind` with `cancel`: whether one was pending.
    public var cancelled: Bool?
    /// `reminder.cancel`: the Reminder's id, and `cancelled`, or `removed` for a due one.
    public var id: UUID?
    public var result: String?

    public init(sessionID: UUID, changed: Bool) {
        self.sessionID = sessionID
        self.changed = changed
    }
}

/// `session.mute` and `session.unmute`.
public nonisolated struct ChannelMuteEdit: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let muted: Bool
    public let changed: Bool

    public init(sessionID: UUID, muted: Bool, changed: Bool) {
        self.sessionID = sessionID
        self.muted = muted
        self.changed = changed
    }
}

/// `pane.split`: the new view's Pane, or the one that `unique` found. Never what the view shows.
public nonisolated struct ChannelPaneCreated: Codable, Sendable, Equatable {
    public let paneID: UUID
    /// False when `unique` found it.
    public let created: Bool

    public init(paneID: UUID, created: Bool) {
        self.paneID = paneID
        self.created = created
    }
}

/// `pane.focus`, `tab.focus`, `session.focus`, `pane.hide` and `pane.show`.
public nonisolated struct ChannelPaneEdit: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let paneID: UUID
    /// The Tab in front there, when the server may learn of it. Only for a focus.
    public let tabID: UUID?
    /// False when it was already so.
    public let changed: Bool

    public init(sessionID: UUID, paneID: UUID, tabID: UUID?, changed: Bool) {
        self.sessionID = sessionID
        self.paneID = paneID
        self.tabID = tabID
        self.changed = changed
    }
}

/// `tab.close`. Closing disconnects: the terminal goes on running on its server.
public nonisolated struct ChannelTabClosed: Codable, Sendable, Equatable {
    public let tabID: UUID
    /// The Tab was its Pane's only one, and that Pane its Session's.
    public let paneClosed: Bool
    public let sessionClosed: Bool

    public init(tabID: UUID, paneClosed: Bool, sessionClosed: Bool) {
        self.tabID = tabID
        self.paneClosed = paneClosed
        self.sessionClosed = sessionClosed
    }
}

/// `session.close`, which disconnects every Tab of the Session.
public nonisolated struct ChannelSessionClosed: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let closedPaneIDs: [UUID]
    public let closedTabIDs: [UUID]
    /// Always false: the terminals go on running.
    public let ended: Bool

    public init(sessionID: UUID, closedPaneIDs: [UUID], closedTabIDs: [UUID]) {
        ended = false
        self.sessionID = sessionID
        self.closedPaneIDs = closedPaneIDs
        self.closedTabIDs = closedTabIDs
    }
}

/// `bell.list`: the Bell Feed's rows for the Tabs that `list` gives, newest first.
public nonisolated struct ChannelBellFeed: Codable, Sendable, Equatable {
    public struct Row: Codable, Sendable, Equatable {
        public let id: UUID
        /// ISO 8601 UTC.
        public let time: String
        public let firstTime: String
        public let paneID: UUID
        public let tabID: UUID
        /// Made only of what `list` gives.
        public let path: String
        public let title: String?
        public let body: String?
        /// True when the text isn't known to come from the asking server.
        public let textWithheld: Bool?
        /// A `BellSource`; a string, so that one added later still decodes.
        public let source: String
        public let repeatCount: Int
        public let seen: Bool

        public init(
            id: UUID, time: String, firstTime: String, paneID: UUID, tabID: UUID, path: String, title: String?, body: String?,
            textWithheld: Bool?, source: String, repeatCount: Int, seen: Bool
        ) {
            self.id = id
            self.time = time
            self.firstTime = firstTime
            self.paneID = paneID
            self.tabID = tabID
            self.path = path
            self.title = title
            self.body = body
            self.textWithheld = textWithheld
            self.source = source
            self.repeatCount = repeatCount
            self.seen = seen
        }
    }

    public let entries: [Row]
    public let sessionID: UUID
    public let unreadOnly: Bool
    /// How many rows the Session's Tabs on this Mac and on other servers have.
    public let others: Int
    /// How many of the oldest rows `fitted` left out.
    public let omitted: Int?

    public init(entries: [Row], sessionID: UUID, unreadOnly: Bool, others: Int, omitted: Int? = nil) {
        self.entries = entries
        self.sessionID = sessionID
        self.unreadOnly = unreadOnly
        self.others = others
        self.omitted = omitted
    }

    /// The newest rows that fit an answer of `maxBytes`.
    public func fitted(maxBytes: Int = ChannelLimits.maxBytes) -> ChannelBellFeed {
        var left = maxBytes - ChannelLimits.envelopeBytes
        let kept = entries.prefix { row in
            // One more for the comma.
            left -= ((try? ChannelJSON.compactData(row).count) ?? left) + 1
            return left >= 0
        }
        guard kept.count < entries.count else { return self }
        return ChannelBellFeed(entries: Array(kept), sessionID: sessionID, unreadOnly: unreadOnly, others: others, omitted: entries.count - kept.count)
    }
}

/// `bell.clear`: how many rows it marked read.
public nonisolated struct ChannelBellsCleared: Codable, Sendable, Equatable {
    public let marked: Int
    public let sessionID: UUID
    public let tabID: UUID?

    public init(marked: Int, sessionID: UUID, tabID: UUID?) {
        self.marked = marked
        self.sessionID = sessionID
        self.tabID = tabID
    }
}

/// `bell.jump`: the row whose Tab has the focus now. Without an unread one `jumped` is false and
/// there are no ids.
public nonisolated struct ChannelBellJump: Codable, Sendable, Equatable {
    public let jumped: Bool
    public let id: UUID?
    public let sessionID: UUID?
    public let paneID: UUID?
    public let tabID: UUID?

    public init(jumped: Bool, id: UUID? = nil, sessionID: UUID? = nil, paneID: UUID? = nil, tabID: UUID? = nil) {
        self.jumped = jumped
        self.id = id
        self.sessionID = sessionID
        self.paneID = paneID
        self.tabID = tabID
    }
}

/// `pane.close`. `closed` is false when the requesting terminal opened no view with that id and no
/// Tab for that terminal, whatever the reason.
public nonisolated struct ChannelPaneClosed: Codable, Sendable, Equatable {
    public let closed: Bool

    public init(closed: Bool) { self.closed = closed }
}

/// `terminal.show`, `tab.new` and `session.new`: what became of each terminal, in the order of the request.
public nonisolated struct ChannelTerminalsShown: Codable, Sendable, Equatable {
    public struct Terminal: Codable, Sendable, Equatable {
        public enum State: String, Sendable {
            /// The user allowed it, and it has a new Tab.
            case opened
            /// The requesting terminal's Session showed it already.
            case shown
            case notShown
        }

        public enum Reason: String, Sendable { case notListed, ended, unknownKind, changed, declined }

        public let terminalID: String
        /// A `State`; a string, so that one added later still decodes. So is `reason`.
        public let state: String
        public let tabID: UUID?
        public let paneID: UUID?
        /// `controller` or `observer`: what the Tab was opened to be, or is when it was there already.
        public let role: String?
        /// Only for `notShown`.
        public let reason: String?
        /// Batty's words for why it isn't shown, or why `focused` is false.
        public let message: String?
        /// The new Session. Only for `session.new`.
        public let sessionID: UUID?
        /// Whether it is in front in its Window, with the keys. For `session.new`, and for the first one that
        /// `terminal.show` shows; nil for the others, and from a Batty before 1.6.11.
        public let focused: Bool?

        public init(
            terminalID: String, tabID: UUID, paneID: UUID, role: String, isNew: Bool, sessionID: UUID? = nil, focused: Bool? = nil, message: String? = nil
        ) {
            self.terminalID = terminalID
            state = (isNew ? State.opened : .shown).rawValue
            self.tabID = tabID
            self.paneID = paneID
            self.role = role
            reason = nil
            self.message = message
            self.sessionID = sessionID
            self.focused = focused
        }

        public init(terminalID: String, notShown reason: Reason, message: String) {
            self.terminalID = terminalID
            state = State.notShown.rawValue
            (tabID, paneID, role, sessionID, focused) = (nil, nil, nil, nil, nil)
            self.reason = reason.rawValue
            self.message = message
        }
    }

    /// Whether anything was opened.
    public let changed: Bool
    public let terminals: [Terminal]

    public init(terminals: [Terminal]) {
        changed = terminals.contains { $0.state == Terminal.State.opened.rawValue }
        self.terminals = terminals
    }
}

/// `list` and `session.info`: the requesting terminal's Session, with only the Tabs that are on
/// its server.
public nonisolated struct ChannelSession: Codable, Sendable, Equatable {
    public struct Tab: Codable, Sendable, Equatable {
        public let id: UUID
        public fileprivate(set) var title: String
        /// A folder on the server.
        public fileprivate(set) var workingDirectory: String?
        public let isActive: Bool

        public init(id: UUID, title: String, workingDirectory: String?, isActive: Bool) {
            self.id = id
            self.title = title
            self.workingDirectory = workingDirectory
            self.isActive = isActive
        }
    }

    public struct Pane: Codable, Sendable, Equatable {
        public let id: UUID
        /// A `PaneContentKind` raw value; a string, so that a kind added later still decodes.
        public let kind: String
        public let isHidden: Bool
        public fileprivate(set) var tabs: [Tab]
        /// How many Tabs of this Mac or of another server the Pane also has.
        public let otherTabs: Int

        public init(id: UUID, kind: String, isHidden: Bool, tabs: [Tab], otherTabs: Int) {
            self.id = id
            self.kind = kind
            self.isHidden = isHidden
            self.tabs = tabs
            self.otherTabs = otherTabs
        }
    }

    public let id: UUID
    public private(set) var name: String
    public let color: String?
    public let symbol: String?
    public private(set) var project: String?
    public private(set) var panes: [Pane]
    /// True when `fitted` left something out.
    public private(set) var trimmed: Bool?
    public private(set) var omittedTabs: Int?

    public init(id: UUID, name: String, color: String?, symbol: String?, project: String?, panes: [Pane]) {
        self.id = id
        self.name = name
        self.color = color
        self.symbol = symbol
        self.project = project
        self.panes = panes
    }

    /// This Session cut to fit an answer of `maxBytes`, and only as far as needed: first without
    /// folders, then with short titles, then with fewer Tabs, never dropping `tabID`. Names and
    /// titles are always held to their limits.
    public func fitted(keeping tabID: UUID, maxBytes: Int = ChannelLimits.maxBytes) -> ChannelSession {
        let budget = maxBytes - ChannelLimits.envelopeBytes
        func fits(_ session: ChannelSession) -> Bool {
            guard let size = try? ChannelJSON.compactData(session).count else { return false }
            return size <= budget
        }

        var session = self
        session.name = ChannelText.clip(name, to: ChannelLimits.sessionName)
        session.project = project.map { ChannelText.clip($0, to: ChannelLimits.projectName) }
        session.editTabs { $0.title = ChannelText.clip($0.title, to: ChannelLimits.tabTitle) }
        if session != self { session.trimmed = true }
        if fits(session) { return session }

        session.trimmed = true
        session.editTabs { $0.workingDirectory = nil }
        if fits(session) { return session }

        session.editTabs { $0.title = ChannelText.clip($0.title, to: ChannelLimits.shortTabTitle) }
        if fits(session) { return session }

        let droppable = session.panes.flatMap(\.tabs).count { $0.id != tabID }
        var low = 0
        var high = droppable
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(session.keepingFirst(middle, and: tabID, of: droppable)) {
                low = middle
            } else {
                high = middle - 1
            }
        }
        return session.keepingFirst(low, and: tabID, of: droppable)
    }

    private mutating func editTabs(_ edit: (inout Tab) -> Void) {
        for pane in panes.indices {
            for tab in panes[pane].tabs.indices { edit(&panes[pane].tabs[tab]) }
        }
    }

    private func keepingFirst(_ count: Int, and tabID: UUID, of droppable: Int) -> ChannelSession {
        var session = self
        var left = count
        for pane in session.panes.indices {
            session.panes[pane].tabs = session.panes[pane].tabs.filter { tab in
                if tab.id == tabID { return true }
                left -= 1
                return left >= 0
            }
        }
        session.omittedTabs = droppable - count
        return session
    }
}
