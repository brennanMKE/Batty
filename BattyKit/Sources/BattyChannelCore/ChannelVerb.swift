// ChannelVerb.swift

import BattyXPCCore
import Foundation

/// Every verb a program in a remote terminal may ask for: the CLI verb path with dots. A
/// request for anything else is `unsupported`.
public nonisolated enum ChannelVerb: String, CaseIterable, Sendable {
    case hello
    case id
    case list
    case sessionInfo = "session.info"
    case notify
    case projectCreate = "project.create"
    case projectEdit = "project.edit"
    case projectList = "project.list"
    case projectOpen = "project.open"
    case sessionRename = "session.rename"
    case sessionSet = "session.set"
    case tabRename = "tab.rename"
    case backgroundApply = "background.apply"
    case backgroundList = "background.list"
    case sessionRemind = "session.remind"
    case reminderList = "reminder.list"
    case reminderCancel = "reminder.cancel"
    case sessionMute = "session.mute"
    case sessionUnmute = "session.unmute"
    case terminalShow = "terminal.show"
    case tabNew = "tab.new"
    case sessionNew = "session.new"
    case paneClose = "pane.close"
    case paneSplit = "pane.split"
    case paneFocus = "pane.focus"
    case tabFocus = "tab.focus"
    case sessionFocus = "session.focus"
    case paneHide = "pane.hide"
    case paneShow = "pane.show"
    case bellList = "bell.list"
    case bellClear = "bell.clear"
    case bellJump = "bell.jump"
    case tabClose = "tab.close"
    case sessionClose = "session.close"

    public enum Kind: Sendable, Equatable {
        /// Tells or notifies, or closes a Tab or view that the asking terminal opened; done without asking.
        case tell
        /// Changes the asking terminal's own Session on this Mac or its Project, or saves it as one,
        /// as a local `batty` does, or opens a view of the server or a Project of it there; done
        /// without asking.
        case edit
        /// Shows terminals of the server beside the asking one, and takes control from nobody; done
        /// without asking.
        case show
    }

    public var kind: Kind {
        switch self {
        case .hello, .id, .list, .sessionInfo, .notify, .projectList, .backgroundList, .reminderList, .paneClose, .bellList: .tell
        case .sessionRename, .sessionSet, .tabRename, .backgroundApply, .sessionRemind, .reminderCancel,
             .sessionMute, .sessionUnmute, .projectCreate, .projectEdit, .projectOpen, .paneSplit,
             .paneFocus, .tabFocus, .sessionFocus, .paneHide, .paneShow,
             .bellClear, .bellJump, .tabClose, .sessionClose: .edit
        case .terminalShow, .tabNew, .sessionNew: .show
        }
    }

    /// The verbs that need or show the asking terminal's folder.
    public var usesCallerFolder: Bool {
        switch self {
        case .list, .sessionInfo, .projectCreate, .projectEdit: true
        default: false
        }
    }

    public var savesProject: Bool { self == .projectCreate || self == .projectEdit }

    public var movesFocus: Bool {
        switch self {
        case .paneFocus, .tabFocus, .sessionFocus, .bellJump: true
        default: false
        }
    }

    /// The verb as typed after `batty`.
    public var commandPath: String {
        self == .sessionNew ? "new" : rawValue.replacingOccurrences(of: ".", with: " ")
    }

    /// The only arguments the verb takes, named as in `batty capabilities`.
    public var fields: [ChannelField] {
        switch self {
        case .hello, .id, .projectList, .bellJump:
            []
        case .list, .sessionInfo, .reminderList, .sessionMute, .sessionUnmute:
            [ChannelField("session", .id)]
        case .notify:
            [
                ChannelField("title", .text(ChannelLimits.notifyTitle), required: true),
                ChannelField("body", .text(ChannelLimits.notifyBody)),
                ChannelField("sound", .flag),
                ChannelField("tab", .id),
            ]
        case .projectCreate:
            [ChannelField("from-session", .flag, required: true)] + Self.projectFields(refusesBlank: false)
        case .projectEdit:
            [
                ChannelField("target", .text(ChannelLimits.projectName), required: true),
                ChannelField("from-session", .flag),
            ] + Self.projectFields(refusesBlank: true) + [ChannelField("no-shared", .flag)]
        case .projectOpen:
            [ChannelField("name", .text(ChannelLimits.projectName), required: true)]
        case .sessionRename:
            [
                ChannelField("name", .text(ChannelLimits.sessionName), refusesBlank: true),
                ChannelField("reset", .flag),
                ChannelField("session", .id),
            ]
        case .sessionSet:
            [
                ChannelField("color", .oneOf(ProjectVocabulary.colorNames)),
                ChannelField("reset-color", .flag),
                ChannelField("symbol", .oneOf(ProjectVocabulary.symbolNames)),
                ChannelField("symbol-name", .text(ChannelLimits.symbolName), refusesBlank: true),
                ChannelField("reset-symbol", .flag),
                ChannelField("theme", .text(ChannelLimits.themeName), refusesBlank: true),
                ChannelField("dark-theme", .text(ChannelLimits.themeName), refusesBlank: true),
                ChannelField("light-theme", .text(ChannelLimits.themeName), refusesBlank: true),
                ChannelField("no-theme", .flag),
                ChannelField("session", .id),
            ]
        case .tabRename:
            [
                ChannelField("title", .text(ChannelLimits.tabTitle), refusesBlank: true),
                ChannelField("reset", .flag),
                ChannelField("tab", .id),
            ]
        case .backgroundApply:
            [
                ChannelField("background-set", .text(ChannelLimits.backgroundName), refusesBlank: true),
                ChannelField("background-image", .text(ChannelLimits.backgroundName), refusesBlank: true),
                ChannelField("none", .flag),
                ChannelField("opacity", .integer(0...100)),
                ChannelField("terminal-opacity", .integer(0...100)),
                ChannelField("session", .id),
                Self.oneID("pane"),
                ChannelField("tab", .id),
            ]
        case .backgroundList:
            [ChannelField("set", .text(ChannelLimits.backgroundName), refusesBlank: true)]
        case .sessionRemind:
            [
                ChannelField("text", .text(ChannelLimits.reminderText), refusesBlank: true),
                ChannelField("note", .text(ChannelLimits.reminderText), refusesBlank: true),
                ChannelField("in", .text(ChannelLimits.reminderTime), refusesBlank: true),
                ChannelField("tomorrow", .flag),
                ChannelField("at", .text(ChannelLimits.reminderTime), refusesBlank: true),
                ChannelField("cancel", .flag),
                ChannelField("session", .id),
            ]
        case .reminderCancel:
            [ChannelField("id", .id, required: true)]
        case .terminalShow:
            [
                ChannelField("ids", .terminalIDs(max: ChannelLimits.shownTerminals), required: true),
                ChannelField("mode", .oneOf(ChannelTerminalShow.Mode.allCases.map(\.rawValue))),
                ChannelField("placement", .oneOf(ChannelTerminalShow.Placement.allCases.map(\.rawValue))),
                Self.oneID("pane"),
                ChannelField("reason", .text(ChannelLimits.showReason)),
            ]
        case .tabNew:
            [
                ChannelField("ids", .terminalIDs(max: 1), required: true),
                ChannelField("background", .flag),
                Self.oneID("pane"),
                ChannelField("reason", .text(ChannelLimits.showReason)),
            ]
        case .sessionNew:
            [
                ChannelField("ids", .terminalIDs(max: 1), required: true),
                ChannelField("reason", .text(ChannelLimits.showReason)),
            ]
        case .paneClose:
            [ChannelField("ids", .terminalIDs(max: 1), required: true)]
        case .paneSplit:
            [
                ChannelField("view", .oneOf(ChannelPaneSplit.views.map(\.rawValue)), required: true),
                ChannelField("direction", .oneOf(ChannelPaneSplit.Direction.allCases.map(\.rawValue))),
                ChannelField("path", .folder(ChannelLimits.serverFolder)),
                ChannelField("unique", .flag),
                ChannelField("pid", .integer(1...Int(Int32.max))),
                ChannelField("predicate", .exact(ChannelLimits.logsPredicate)),
                ChannelField("level", .oneOf(LogsQueryLevel.allCases.map(\.rawValue))),
                Self.oneID("pane"),
            ]
        case .paneFocus, .tabFocus:
            [Self.oneID("id")]
        case .sessionFocus:
            [ChannelField("id", .id)]
        case .paneHide:
            [Self.oneID("pane")]
        case .paneShow:
            [Self.oneID("id", required: true)]
        case .bellList:
            [ChannelField("session", .id), ChannelField("unread", .flag)]
        case .bellClear:
            [ChannelField("session", .id), ChannelField("tab", .id)]
        case .tabClose:
            [Self.oneID("tab"), ChannelField("force", .flag)]
        case .sessionClose:
            [ChannelField("session", .id), ChannelField("force", .flag)]
        }
    }

    /// A Pane or Tab: an id that `list` gives, or the one of the terminal it shows, which is what
    /// `pane split` and `tab new` print. An array of one, as `ids`.
    private static func oneID(_ name: String, required: Bool = false) -> ChannelField {
        ChannelField(name, .terminalIDs(max: 1), required: required)
    }

    /// Named as the options of `batty project create`. None names anything on the Mac that answers:
    /// `remote-root` is the folder, on the asking server. `remote` and `opens-on` come from an older
    /// `batty` and save nothing.
    /// `refusesBlank`: for the fields where creating takes a blank one as absent.
    private static func projectFields(refusesBlank: Bool) -> [ChannelField] {
        [
            ChannelField("name", .text(ChannelLimits.projectName), refusesBlank: refusesBlank),
            ChannelField("color", .oneOf(ProjectVocabulary.colorNames)),
            ChannelField("color-hex", .text(ChannelLimits.colorHex), refusesBlank: true),
            ChannelField("symbol", .oneOf(ProjectVocabulary.symbolNames)),
            ChannelField("symbol-name", .text(ChannelLimits.symbolName), refusesBlank: true),
            ChannelField("theme", .text(ChannelLimits.themeName), refusesBlank: true),
            ChannelField("theme-dark", .text(ChannelLimits.themeName), refusesBlank: true),
            ChannelField("theme-light", .text(ChannelLimits.themeName), refusesBlank: true),
            ChannelField("no-theme", .flag),
            ChannelField("shared", .flag),
            ChannelField("background-set", .text(ChannelLimits.backgroundName), refusesBlank: refusesBlank),
            ChannelField("background-image", .text(ChannelLimits.backgroundName), refusesBlank: refusesBlank),
            ChannelField("no-background", .flag),
            ChannelField("opacity", .integer(0...100)),
            ChannelField("terminal-opacity", .integer(0...100)),
            ChannelField("remote", .text(ChannelLimits.serverName), refusesBlank: true),
            ChannelField("remote-root", .text(ChannelLimits.serverFolder), refusesBlank: true),
            ChannelField("opens-on", .oneOf(["remote"])),
            ChannelField("session", .id),
        ]
    }

    /// Arguments that name a file, a URL, a command or a target, or say what to do when a command
    /// ends. One the verb doesn't list is
    /// refused instead of dropped, so a program never believes that it took effect.
    public static let refusedNames: Set<String> = [
        "path", "no-path", "dir", "url", "cwd", "command", "startup-command", "layout", "layout-json", "preset",
        "background-file", "background-id", "background-digest",
        "remote", "remote-root", "no-remote", "opens-on",
        "server", "predicate", "level", "pid", "target", "window", "session", "pane", "tab",
        "wait", "timeout", "notify",
    ]
}

public nonisolated struct ChannelField: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Text of at most this many Unicode scalars once cleaned.
        case text(Int)
        /// As `text`, but refused when cleaning would change it, since it would then say something else.
        case exact(Int)
        /// A folder on the server: absolute, `~` or `~/…`. Otherwise as `exact`.
        case folder(Int)
        case oneOf([String])
        case integer(ClosedRange<Int>)
        case flag
        case id
        /// Belfry's ids of 1 to `max` terminals, repeats not counted. Each is taken as sent: plain
        /// letters, digits, `.`, `_` and `-`.
        case terminalIDs(max: Int)
    }

    public let name: String
    public let kind: Kind
    public let isRequired: Bool
    /// Text with nothing left once cleaned is refused instead of taken as absent, so that a
    /// program never believes a blank name or Theme was set.
    let refusesBlank: Bool

    init(_ name: String, _ kind: Kind, required: Bool = false, refusesBlank: Bool = false) {
        self.name = name
        self.kind = kind
        self.isRequired = required
        self.refusesBlank = refusesBlank
    }
}
