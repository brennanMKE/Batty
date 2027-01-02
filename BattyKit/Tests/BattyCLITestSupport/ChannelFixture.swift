// ChannelFixture.swift

@testable import BattyChannelCore
import BattyXPCCore
import Foundation
import Testing

/// Requests and bytes shared by the channel suites.
nonisolated enum ChannelFixture {
    static let id = UUID(uuidString: "5F0C2D61-7A3B-4C55-9E0B-1B2D3C4E5F60")!
    static let session = UUID(uuidString: "A1000000-0000-4000-8000-000000000001")!
    static let tab = UUID(uuidString: "C3000000-0000-4000-8000-000000000003")!

    /// Valid arguments that name every field of the verb between them, since some fields exclude
    /// each other. Each has a value that isn't its default.
    static func argSets(_ verb: ChannelVerb) -> [[String: ChannelJSON]] {
        let full = fullArgs(verb)
        func with(_ fields: [String: ChannelJSON], without removed: String...) -> [String: ChannelJSON] {
            full.filter { !removed.contains($0.key) }.merging(fields) { $1 }
        }
        switch verb {
        case .sessionRename:
            return [full, with(["reset": .bool(true)], without: "name")]
        case .sessionSet:
            return [
                full,
                with(["reset-color": .bool(true), "symbol-name": .string("bolt"), "dark-theme": .string("Nord"), "light-theme": .string("Dracula")],
                     without: "color", "symbol", "theme"),
                with(["reset-symbol": .bool(true), "no-theme": .bool(true)], without: "symbol", "theme"),
            ]
        case .tabRename:
            return [full, with(["reset": .bool(true)], without: "title")]
        case .backgroundApply:
            return [full, ["none": .bool(true), "session": .string(session.uuidString)],
                    with(["pane": .array([.string("Cd.1")])], without: "tab")]
        case .projectCreate, .projectEdit:
            let other: [String: ChannelJSON] = [
                "color-hex": .string("#A1b2C3"), "symbol-name": .string("envelope.fill"), "theme-dark": .string("Nord"),
                "theme-light": .string("Nord Light"), "no-background": .bool(true),
            ]
            var sets = [
                full,
                full.filter { !["color", "symbol", "theme", "background-set", "background-image", "opacity", "terminal-opacity"].contains($0.key) }
                    .merging(other) { $1 },
                with(["no-theme": .bool(true)], without: "theme"),
            ]
            if verb == .projectEdit { sets.append(with(["no-shared": .bool(true)], without: "shared")) }
            return sets
        case .hello, .id, .list, .sessionInfo, .notify, .projectList, .projectOpen, .backgroundList, .reminderList, .reminderCancel, .sessionMute, .sessionUnmute, .terminalShow, .tabNew, .sessionNew, .paneClose,
             .paneFocus, .tabFocus, .sessionFocus, .paneHide, .paneShow, .bellList, .bellJump, .tabClose, .sessionClose:
            return [full]
        case .bellClear:
            return [full, ["session": .string(session.uuidString)]]
        case .paneSplit:
            return [
                full,
                with(["view": .string("process-status"), "pid": .int(4_242)], without: "path"),
                with(["view": .string("logs"), "predicate": .string("process == \"make\""), "level": .string("info")], without: "path"),
            ]
        case .sessionRemind:
            return [
                full,
                with(["text": .string("call back"), "in": .string("1h30m")], without: "note", "tomorrow", "at"),
                with(["cancel": .bool(true)], without: "note", "tomorrow", "at"),
            ]
        }
    }

    private static let fullProject = ChannelProjectFields(
        name: "FamilyHelpDesk", color: .named("teal"), symbol: .curated("server"), theme: .both("Nord"), shared: true,
        picture: .named(ChannelBackground(set: "Abstract", image: "Blue Waves")), opacity: 60, terminalOpacity: 80,
        server: "cameron", serverFolder: "~/Developer/Desk", opensOnServer: true, session: session)

    /// The first of `argSets`: as many fields of the verb as go together.
    static func fullArgs(_ verb: ChannelVerb) -> [String: ChannelJSON] {
        switch verb {
        case .hello, .id, .projectList, .bellJump:
            [:]
        case .list, .sessionInfo, .reminderList, .sessionMute, .sessionUnmute:
            ["session": .string(session.uuidString)]
        case .notify:
            [
                "title": .string("Build finished"), "body": .string("0 errors"),
                "sound": .bool(true), "tab": .string(tab.uuidString),
            ]
        case .projectCreate:
            [
                "from-session": .bool(true), "name": .string("FamilyHelpDesk"), "color": .string("teal"),
                "symbol": .string("server"), "shared": .bool(true), "background-set": .string("Abstract"),
                "background-image": .string("Blue Waves"), "opacity": .int(60), "terminal-opacity": .int(80),
                "theme": .string("Nord"), "remote": .string("cameron"), "remote-root": .string("~/Developer/Desk"),
                "opens-on": .string("remote"), "session": .string(session.uuidString),
            ]
        case .projectEdit:
            fullArgs(.projectCreate).merging(["target": .string("Help Desk")]) { $1 }
        case .projectOpen:
            ["name": .string("Help Desk")]
        case .sessionRename:
            ["name": .string("Help Desk"), "session": .string(session.uuidString)]
        case .sessionSet:
            ["color": .string("teal"), "symbol": .string("server"), "theme": .string("Nord"), "session": .string(session.uuidString)]
        case .tabRename:
            ["title": .string("deploy"), "tab": .string(tab.uuidString)]
        case .backgroundApply:
            [
                "background-set": .string("Abstract"), "background-image": .string("Blue Waves"), "opacity": .int(60),
                "terminal-opacity": .int(80), "tab": .string(tab.uuidString),
            ]
        case .backgroundList:
            ["set": .string("Abstract")]
        case .sessionRemind:
            ["note": .string("check the build"), "tomorrow": .bool(true), "at": .string("17:30"), "session": .string(session.uuidString)]
        case .reminderCancel:
            ["id": .string(tab.uuidString)]
        case .terminalShow:
            ["ids": .array([.string("Ab9._-")]), "mode": .string("observe"), "placement": .string("down"), "reason": .string("wants to edit files"),
             "pane": .array([.string("Cd.1")])]
        case .sessionNew:
            ["ids": .array([.string("Ab9._-")]), "reason": .string("wants to edit files")]
        case .tabNew:
            ["ids": .array([.string("Ab9._-")]), "background": .bool(true), "reason": .string("wants to edit files"), "pane": .array([.string("Cd.1")])]
        case .paneClose:
            ["ids": .array([.string("Ab9._-")])]
        case .paneSplit:
            ["view": .string("git-status"), "direction": .string("vertical"), "path": .string("~/Developer/Desk"), "unique": .bool(true),
             "pane": .array([.string("Cd.1")])]
        case .paneFocus, .tabFocus, .paneShow:
            ["id": .array([.string("Cd.1")])]
        case .paneHide:
            ["pane": .array([.string("Cd.1")])]
        case .sessionFocus:
            ["id": .string(session.uuidString)]
        case .bellList:
            ["session": .string(session.uuidString), "unread": .bool(true)]
        case .bellClear:
            ["tab": .string(tab.uuidString)]
        case .tabClose:
            ["tab": .array([.string("Cd.1")]), "force": .bool(true)]
        case .sessionClose:
            ["session": .string(session.uuidString), "force": .bool(true)]
        }
    }

    static func fullAction(_ verb: ChannelVerb) -> ChannelAction {
        switch verb {
        case .hello: .hello
        case .id: .id
        case .list: .list(ChannelTarget(session: session))
        case .sessionInfo: .sessionInfo(ChannelTarget(session: session))
        case .notify: .notify(ChannelNotify(title: "Build finished", body: "0 errors", sound: true, tab: tab))
        case .projectCreate:
            .projectCreate(fullProject)
        case .projectEdit:
            .projectEdit(ChannelProjectEdit(target: "Help Desk", fromSession: true, project: fullProject))
        case .projectList: .projectList
        case .projectOpen: .projectOpen(name: "Help Desk")
        case .sessionRename: .sessionRename(ChannelSessionRename(name: "Help Desk", session: session))
        case .sessionSet:
            .sessionSet(ChannelSessionSet(color: .named("teal"), symbol: .curated("server"), theme: .both("Nord"), session: session))
        case .tabRename: .tabRename(ChannelTabRename(title: "deploy", tab: tab))
        case .backgroundApply:
            .backgroundApply(ChannelBackgroundApply(
                picture: .named(ChannelBackground(set: "Abstract", image: "Blue Waves")), opacity: 60, terminalOpacity: 80,
                session: nil, tab: tab))
        case .backgroundList: .backgroundList(set: "Abstract")
        case .sessionRemind:
            .sessionRemind(ChannelSessionRemind(
                action: .tomorrow(time: SessionRemindTimeOfDay(hour: 17, minute: 30)), text: "check the build", session: session))
        case .reminderList: .reminderList(ChannelTarget(session: session))
        case .reminderCancel: .reminderCancel(id: tab)
        case .sessionMute, .sessionUnmute: .sessionMute(ChannelSessionMute(muted: verb == .sessionMute, session: session))
        case .terminalShow: .terminalShow(ChannelTerminalShow(terminalIDs: ["Ab9._-"], mode: .observe, placement: .down, reason: "wants to edit files", pane: "Cd.1"))
        case .sessionNew: .sessionNew(ChannelSessionNew(terminalID: "Ab9._-", reason: "wants to edit files"))
        case .tabNew: .tabNew(ChannelTabNew(terminalID: "Ab9._-", isBackground: true, reason: "wants to edit files", pane: "Cd.1"))
        case .paneClose: .paneClose(terminalID: "Ab9._-")
        case .paneSplit:
            .paneSplit(ChannelPaneSplit(
                view: .gitStatus, direction: .vertical, path: "~/Developer/Desk", isUnique: true, pid: nil, predicate: nil, level: nil, pane: "Cd.1"))
        case .paneFocus: .focus(.pane("Cd.1"))
        case .tabFocus: .focus(.tab("Cd.1"))
        case .sessionFocus: .focus(.session(session))
        case .bellList: .bellList(ChannelBellList(unreadOnly: true, session: session))
        case .bellClear: .bellClear(ChannelBellClear(tab: tab, session: nil))
        case .bellJump: .bellJump
        case .tabClose: .tabClose(ChannelTabClose(tab: "Cd.1", force: true))
        case .sessionClose: .sessionClose(ChannelSessionClose(session: session, force: true))
        case .paneHide, .paneShow: .paneVisibility(ChannelPaneVisibility(isHidden: verb == .paneHide, pane: "Cd.1"))
        }
    }

    /// A body with raw JSON for `args`, for input the encoder wouldn't produce.
    static func body(verb: String, args: String = "{}") -> Data {
        Data(#"{"v":1,"id":"\#(id.uuidString)","verb":"\#(verb)","args":\#(args)}"#.utf8)
    }

    /// The bytes of a request that the CLI's own checks would stop.
    static func body(_ verb: ChannelVerb, args: [String: ChannelJSON]) throws -> Data {
        let envelope: [String: ChannelJSON] = [
            "v": .int(1), "id": .string(id.uuidString), "verb": .string(verb.rawValue), "args": .object(args),
        ]
        return try ChannelJSON.compactData(ChannelJSON.object(envelope))
    }

    static func refusal(_ data: Data) -> ChannelRefusal? {
        do {
            _ = try ChannelRequest.validate(data)
            return nil
        } catch {
            return error
        }
    }

    static func invalid(_ field: String, id: UUID? = id) -> ChannelRefusal {
        ChannelRefusal(id: id, status: .invalid, field: field)
    }
}
