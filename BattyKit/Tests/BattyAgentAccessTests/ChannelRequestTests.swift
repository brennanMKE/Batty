// ChannelRequestTests.swift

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

nonisolated struct ChannelRequestTests {
    @Test(arguments: ChannelVerb.allCases)
    func everyVerbRoundTripsThroughEncodeAndValidate(_ verb: ChannelVerb) throws {
        let args = ChannelFixture.fullArgs(verb)
        #expect(ChannelFixture.argSets(verb).reduce(into: Set<String>()) { $0.formUnion($1.keys) } == Set(verb.fields.map(\.name)))
        let request = ChannelRequest(id: ChannelFixture.id, verb: verb.rawValue, args: args, cli: "1.7.0")
        let validated = try ChannelRequest.validate(try request.encoded())
        #expect(validated == ValidatedChannelRequest(
            id: ChannelFixture.id, action: ChannelFixture.fullAction(verb), cli: "1.7.0", ignored: []
        ))
    }

    private func action(_ verb: ChannelVerb, _ args: String) -> ChannelAction? {
        (try? ChannelRequest.validate(ChannelFixture.body(verb: verb.rawValue, args: args)))?.action
    }

    private func refused(_ verb: ChannelVerb, _ args: String) -> String? {
        let refusal = ChannelFixture.refusal(ChannelFixture.body(verb: verb.rawValue, args: args))
        #expect(refusal == nil || refusal?.status == .invalid)
        return refusal?.field
    }

    /// Beside the arguments, where a Batty that doesn't know it skips it without a word.
    @Test func theCallersFolderIsNoArgument() throws {
        let sent = try ChannelRequest(verb: "session.info", callerFolder: "/srv/my app").encoded()
        guard case .object(let envelope) = try ChannelJSON.parse(sent, maxDepth: ChannelLimits.maxRequestDepth) else {
            Issue.record("no object")
            return
        }
        #expect(envelope["cwd"] == .string("/srv/my app") && envelope["args"] == nil)
        let validated = try ChannelRequest.validate(sent)
        #expect(validated.callerFolder == "/srv/my app" && validated.ignored.isEmpty)
    }

    /// Nobody typed it, so a bad one is as none and the request goes on.
    @Test(arguments: [
        ChannelJSON.string(""), .string("/"), .string("//"), .string("srv/app"), .string("../x"), .string("~me/x"), .string("/srv/a\nb"), .string("/srv/a\u{202E}b"),
        .string("/" + String(repeating: "a", count: ChannelLimits.serverFolder)), .int(1), .array([.string("/srv")]), .null,
    ])
    func aCallersFolderThatCannotBeUsedCountsAsNotSent(_ folder: ChannelJSON) throws {
        let body = try ChannelJSON.compactData(ChannelJSON.object([
            "v": .int(1), "id": .string(ChannelFixture.id.uuidString), "verb": .string("session.info"), "cwd": folder,
        ]))
        #expect(try ChannelRequest.validate(body).callerFolder == nil)
        if case .string(let path) = folder {
            #expect(try !String(decoding: ChannelRequest(verb: "session.info", callerFolder: path).encoded(), as: UTF8.self).contains("cwd"))
        }
    }

    @Test func renameTakesANameOrAReset() {
        #expect(action(.sessionRename, #"{"name":" Help\nDesk "}"#) == .sessionRename(ChannelSessionRename(name: "Help Desk", session: nil)))
        #expect(action(.sessionRename, #"{"reset":true}"#) == .sessionRename(ChannelSessionRename(name: nil, session: nil)))
        #expect(action(.tabRename, #"{"reset":true}"#) == .tabRename(ChannelTabRename(title: nil, tab: nil)))
        for (verb, name) in [(ChannelVerb.sessionRename, "name"), (.tabRename, "title")] {
            #expect(refused(verb, "{}") == name)
            #expect(refused(verb, #"{"reset":false}"#) == name)
            #expect(refused(verb, #"{"\#(name)":"a","reset":true}"#) == "reset")
            #expect(refused(verb, #"{"\#(name)":" \u200b","reset":true}"#) == name)
            #expect(refused(verb, #"{"\#(name)":"\ufffc"}"#) == name)
            #expect(refused(verb, #"{"\#(name)":"\#(String(repeating: "a", count: 121))"}"#) == name)
        }
    }

    @Test func setRefusesOptionsThatExcludeEachOther() {
        let values = [
            "color": #""teal""#, "reset-color": "true", "symbol": #""server""#, "symbol-name": #""bolt""#, "reset-symbol": "true",
            "theme": #""Nord""#, "dark-theme": #""Nord""#, "light-theme": #""Nord""#, "no-theme": "true",
        ]
        let excluding: Set<[String]> = [
            ["color", "reset-color"], ["symbol", "symbol-name"], ["symbol", "reset-symbol"], ["symbol-name", "reset-symbol"],
            ["theme", "dark-theme"], ["theme", "light-theme"], ["theme", "no-theme"], ["dark-theme", "no-theme"], ["light-theme", "no-theme"],
        ]
        let names = ChannelVerb.sessionSet.fields.map(\.name).filter { values[$0] != nil }
        #expect(names.count == values.count)
        for (index, first) in names.enumerated() {
            for second in names[(index + 1)...] {
                let field = refused(.sessionSet, #"{"\#(second)":\#(values[second]!),"\#(first)":\#(values[first]!)}"#)
                #expect(field == (excluding.contains([first, second]) ? second : nil), "\(first), \(second)")
            }
        }
    }

    @Test func setNeedsSomethingToSet() {
        #expect(refused(.sessionSet, "{}") == "color")
        #expect(refused(.sessionSet, #"{"session":"\#(ChannelFixture.session)"}"#) == "color")
        #expect(refused(.sessionSet, #"{"reset-color":false,"reset-symbol":false,"no-theme":false}"#) == "color")
        #expect(refused(.sessionSet, #"{"color":"teal","theme":""}"#) == "theme")
        #expect(refused(.sessionSet, #"{"symbol-name":" "}"#) == "symbol-name")
    }

    @Test func halfAPictureNamesTheMissingHalf() {
        #expect(refused(.backgroundApply, #"{"background-set":"a"}"#) == "background-image")
        #expect(refused(.backgroundApply, #"{"background-image":"a","opacity":5}"#) == "background-set")
        #expect(refused(.backgroundApply, #"{"background-set":"a","background-image":" "}"#) == "background-image")
    }

    @Test func applyNeedsOneThingToDoAndOneLevel() {
        #expect(refused(.backgroundApply, "{}") == "background-set")
        #expect(refused(.backgroundApply, #"{"none":false,"session":"\#(ChannelFixture.session)"}"#) == "background-set")
        #expect(refused(.backgroundApply, #"{"none":true,"background-set":"a","background-image":"b"}"#) == "none")
        #expect(refused(.backgroundApply, #"{"none":true,"opacity":5}"#) == "opacity")
        #expect(refused(.backgroundApply, #"{"none":true,"terminal-opacity":5}"#) == "terminal-opacity")
        #expect(refused(.backgroundApply, #"{"none":true,"session":"\#(ChannelFixture.session)","tab":"\#(ChannelFixture.tab)"}"#) == "tab")
        for (level, value) in [("session", #""\#(ChannelFixture.session)""#), ("tab", #""\#(ChannelFixture.tab)""#)] {
            #expect(refused(.backgroundApply, #"{"none":true,"pane":["Cd.1"],"\#(level)":\#(value)}"#) == (level == "tab" ? "tab" : "pane"))
        }
        #expect(action(.backgroundApply, #"{"none":true,"pane":["Cd.1"]}"#)
            == .backgroundApply(ChannelBackgroundApply(picture: .following, opacity: nil, terminalOpacity: nil, session: nil, pane: "Cd.1", tab: nil)))
        for pane in [#""Cd.1""#, "[]", #"["a","b"]"#, #"["no/id"]"#] {
            #expect(refused(.backgroundApply, #"{"none":true,"pane":\#(pane)}"#) == "pane")
        }
        #expect(refused(.backgroundApply, #"{"opacity":101}"#) == "opacity")
        #expect(action(.backgroundApply, #"{"none":true}"#)
            == .backgroundApply(ChannelBackgroundApply(picture: .following, opacity: nil, terminalOpacity: nil, session: nil, tab: nil)))
        #expect(action(.backgroundApply, #"{"terminal-opacity":0}"#)
            == .backgroundApply(ChannelBackgroundApply(picture: nil, opacity: nil, terminalOpacity: 0, session: nil, tab: nil)))
        #expect(refused(.backgroundList, #"{"set":""}"#) == "set")
    }

    /// Another copy and another server can't be asked for.
    @Test func projectOpenTakesOnlyAName() {
        #expect(refused(.projectOpen, "{}") == "name")
        #expect(refused(.projectOpen, #"{"name":" "}"#) == "name")
        #expect(action(.projectOpen, #"{"name":" Help\nDesk "}"#) == .projectOpen(name: "Help Desk"))
        #expect(refused(.projectOpen, #"{"name":"a","server":"x"}"#) == "server")
        #expect(action(.projectOpen, #"{"name":"a","new":true}"#) == .projectOpen(name: "a"))
        #expect(action(.projectList, "{}") == .projectList)
    }

    @Test func projectEditNeedsATargetAndSomethingToChange() {
        #expect(refused(.projectEdit, #"{"name":"a"}"#) == "target")
        #expect(refused(.projectEdit, #"{"target":" ","name":"a"}"#) == "target")
        #expect(refused(.projectEdit, #"{"target":"a"}"#) == "name")
        #expect(refused(.projectEdit, #"{"target":"a","shared":false,"from-session":false}"#) == "name")
        #expect(action(.projectEdit, #"{"target":" Help\nDesk ","from-session":true}"#)
            == .projectEdit(ChannelProjectEdit(target: "Help Desk", fromSession: true, project: ChannelProjectFields())))
        #expect(action(.projectEdit, #"{"target":"a","opacity":0}"#)
            == .projectEdit(ChannelProjectEdit(target: "a", fromSession: false, project: ChannelProjectFields(opacity: 0))))
        #expect(refused(.projectEdit, #"{"target":"a","background-set":"b"}"#) == "background-image")
        for name in ["name", "background-set", "background-image"] {
            #expect(refused(.projectEdit, #"{"target":"a","color":"teal","\#(name)":" "}"#) == name)
        }
    }

    @Test func aProjectTakesTheLocalVerbsNamesAndExclusions() throws {
        func project(_ args: String) -> ChannelProjectFields? {
            guard case .projectEdit(let edit)? = action(.projectEdit, args) else { return nil }
            return edit.project
        }
        let symbol = try #require(project(#"{"target":"a","symbol-name":" envelope.fill "}"#))
        #expect(symbol == ChannelProjectFields(symbol: .systemName("envelope.fill")))
        for hex in ["#A1b2C3", "a1B2c3"] {
            #expect(project(#"{"target":"a","color-hex":"\#(hex)"}"#) == ChannelProjectFields(color: .custom(hex)))
        }
        #expect(project(#"{"target":"a","theme-light":"Nord Light"}"#) == ChannelProjectFields(theme: .slots(dark: nil, light: "Nord Light")))
        #expect(project(#"{"target":"a","no-theme":true,"no-shared":true,"no-background":true}"#)
            == ChannelProjectFields(theme: .following, shared: false, picture: .removed))
        for (args, field) in [
            (##""color":"teal","color-hex":"#A1B2C3""##, "color-hex"), (#""symbol":"server","symbol-name":"bolt""#, "symbol-name"),
            (#""theme":"Nord","theme-dark":"Nord""#, "theme-dark"), (#""theme":"Nord","no-theme":true"#, "no-theme"),
            (#""shared":true,"no-shared":true"#, "no-shared"),
            (#""background-set":"a","background-image":"b","no-background":true"#, "no-background"),
            (#""no-background":true,"opacity":20"#, "opacity"), (#""no-background":true,"terminal-opacity":20"#, "terminal-opacity"),
            (##""color-hex":"#12345""##, "color-hex"), (#""color-hex":"12345g""#, "color-hex"), (#""color-hex":"\uFF11\uFF12\uFF13\uFF14\uFF15\uFF16""#, "color-hex"),
            (#""symbol-name":"\#(String(repeating: "x", count: ChannelLimits.symbolName + 1))""#, "symbol-name"),
            (#""symbol-name":" ""#, "symbol-name"), (#""terminal-opacity":101"#, "terminal-opacity"),
            (#""remote-root":"Developer/App""#, "remote-root"), (#""remote-root":"~other/App""#, "remote-root"),
            (#""remote-root":"/\#(String(repeating: "x", count: ChannelLimits.serverFolder))""#, "remote-root"),
            (#""opens-on":"this-mac""#, "opens-on"), (#""session":"\#(UUID().uuidString)""#, "session"),
        ] as [(String, String)] {
            #expect(refused(.projectEdit, "{\"target\":\"a\",\(args)}") == field, "\(args)")
        }
        for name in ["remote-root", "opens-on"] {
            #expect(refused(.projectCreate, #"{"from-session":true,"\#(name)":"\#(name == "opens-on" ? "remote" : "~/App")"}"#) == nil, "it needs no remote")
        }
        #expect(refused(.projectCreate, #"{"from-session":true,"opacity":20}"#) == "opacity")
        #expect(refused(.projectCreate, #"{"from-session":true,"opacity":20,"no-background":true}"#) == "opacity")
    }

    @Test func remindTakesExactlyOneTime() {
        let values = ["in": #""5m""#, "tomorrow": "true", "at": #""17:30""#, "cancel": "true"]
        let names = ["in", "tomorrow", "at", "cancel"]
        for (index, first) in names.enumerated() {
            #expect(refused(.sessionRemind, #"{"\#(first)":\#(values[first]!)}"#) == nil, "\(first)")
            for second in names[(index + 1)...] {
                let field = refused(.sessionRemind, #"{"\#(second)":\#(values[second]!),"\#(first)":\#(values[first]!)}"#)
                #expect(field == ([first, second] == ["tomorrow", "at"] ? nil : second), "\(first), \(second)")
            }
        }
        for args in ["{}", #"{"text":"a"}"#, #"{"tomorrow":false,"cancel":false}"#] { #expect(refused(.sessionRemind, args) == "in") }
    }

    private func remind(_ args: String) -> SessionRemindAction? {
        guard case .sessionRemind(let remind)? = action(.sessionRemind, args) else { return nil }
        return remind.action
    }

    @Test func atGoesWithTomorrowOrAlone() {
        let time = SessionRemindTimeOfDay(hour: 17, minute: 30)
        #expect(remind(#"{"at":"17:30"}"#) == .today(time: time))
        #expect(remind(#"{"at":"17:30","tomorrow":true}"#) == .tomorrow(time: time))
        #expect(remind(#"{"at":"17:30","tomorrow":false}"#) == .today(time: time))
        #expect(remind(#"{"tomorrow":true}"#) == .tomorrow(time: nil))
        #expect(remind(#"{"in":"1h30m"}"#) == .after(minutes: 90))
        #expect(remind(#"{"cancel":true}"#) == .cancel)
    }

    @Test func aBadDurationOrTimeIsNamed() {
        for duration in ["", "0m", "8d", "168h1m", "-5m", "5", "5M", "99999999999999999999h", String(repeating: "0", count: 40) + "5m"] {
            #expect(refused(.sessionRemind, #"{"in":"\#(duration)"}"#) == "in", "\(duration)")
        }
        #expect(refused(.sessionRemind, #"{"in":5}"#) == "in")
        for time in ["", "24:00", "9:5", "12:60", "noon"] {
            #expect(refused(.sessionRemind, #"{"at":"\#(time)"}"#) == "at", "\(time)")
            #expect(refused(.sessionRemind, #"{"tomorrow":true,"at":"\#(time)"}"#) == "at", "\(time)")
        }
    }

    @Test func textAndNoteExcludeEachOther() {
        #expect(refused(.sessionRemind, #"{"in":"5m","text":"a","note":"b"}"#) == "note")
        for name in ["text", "note"] {
            #expect(action(.sessionRemind, #"{"in":"5m","\#(name)":" call\nback "}"#)
                == .sessionRemind(ChannelSessionRemind(action: .after(minutes: 5), text: "call back", session: nil)))
            #expect(refused(.sessionRemind, #"{"in":"5m","\#(name)":"\#(String(repeating: "a", count: 501))"}"#) == name)
            #expect(refused(.sessionRemind, #"{"in":"5m","\#(name)":"\#(String(repeating: "a", count: 500))"}"#) == nil)
        }
    }

    @Test func cancelTakesNoText() {
        for name in ["text", "note"] {
            #expect(refused(.sessionRemind, #"{"cancel":true,"\#(name)":"a"}"#) == "cancel")
        }
    }

    @Test func aReminderNeedsAnIDToCancel() {
        for args in ["{}", #"{"id":null}"#, #"{"id":"7"}"#, #"{"id":7}"#] { #expect(refused(.reminderCancel, args) == "id") }
        #expect(refused(.reminderCancel, #"{"id":"\#(ChannelFixture.tab)","session":"\#(ChannelFixture.session)"}"#) == "session")
    }

    @Test func aFalseFlagIsAbsent() {
        #expect(action(.sessionSet, #"{"color":"teal","reset-color":false,"reset-symbol":false,"dark-theme":"Nord","no-theme":false}"#)
            == .sessionSet(ChannelSessionSet(color: .named("teal"), symbol: nil, theme: .slots(dark: "Nord", light: nil), session: nil)))
        #expect(action(.sessionRename, #"{"name":"a","reset":false}"#) == .sessionRename(ChannelSessionRename(name: "a", session: nil)))
        #expect(action(.sessionSet, #"{"reset-color":true,"reset-symbol":true,"no-theme":true}"#)
            == .sessionSet(ChannelSessionSet(color: .automatic, symbol: .dot, theme: .following, session: nil)))
    }

    @Test func encodesOffTheMainActor() async throws {
        let data = try await Task.detached {
            try ChannelRequest(id: ChannelFixture.id, verb: "hello").encoded()
        }.value
        #expect(try ChannelRequest.validate(data).action == .hello)
    }

    @Test func encodedRefusesWhatValidateRefuses() {
        let cases: [(ChannelRequest, ChannelRefusal)] = [
            (ChannelRequest(id: ChannelFixture.id, verb: "notify"), ChannelFixture.invalid("title")),
            (
                ChannelRequest(id: ChannelFixture.id, verb: "project.create", args: ["path": .string("/tmp")]),
                ChannelFixture.invalid("path")
            ),
            (
                ChannelRequest(id: ChannelFixture.id, verb: "window.close"),
                ChannelRefusal(id: ChannelFixture.id, status: .unsupported, field: nil)
            ),
            (
                ChannelRequest(id: ChannelFixture.id, verb: "notify", args: ["title": .double(.nan)]),
                ChannelFixture.invalid("body")
            ),
        ]
        for (request, expected) in cases {
            #expect(throws: expected) { try request.encoded() }
        }
    }

    @Test func anUnknownVerbIsUnsupportedAndKeepsTheID() {
        for verb in ["window.close", "session info", "Hello", ""] {
            #expect(ChannelFixture.refusal(ChannelFixture.body(verb: verb, args: #"{"path":"/tmp"}"#))
                == ChannelRefusal(id: ChannelFixture.id, status: .unsupported, field: nil))
        }
    }

    @Test func anUnknownEnvelopeKeyIsTolerated() throws {
        let data = Data(#"{"v":1,"id":"\#(ChannelFixture.id)","verb":"id","later":{"a":[1]},"cli":7}"#.utf8)
        let validated = try ChannelRequest.validate(data)
        #expect(validated.action == .id)
        #expect(validated.cli == nil)
    }

    @Test func theClientNameIsCleanedAndCut() throws {
        let long = "\u{1B}1.7.0" + String(repeating: "x", count: 100)
        let validated = try ChannelRequest.validate(
            try ChannelRequest(verb: "hello", cli: long).encoded()
        )
        #expect(validated.cli == "1.7.0" + String(repeating: "x", count: 27))
    }

    @Test func unknownFieldsAreDroppedAndNamedInIgnored() throws {
        var args = ChannelFixture.fullArgs(.notify)
        args["urgency"] = .string("high")
        args["badge-2"] = .int(3)
        let validated = try ChannelRequest.validate(try ChannelFixture.body(.notify, args: args))
        #expect(validated.action == ChannelFixture.fullAction(.notify))
        #expect(validated.ignored == ["badge-2", "urgency"])
    }

    @Test func ignoredNamesAreBoundedAndPlain() throws {
        var args: [String: ChannelJSON] = [
            "Upper": .int(1), "with space": .int(1), "esc\u{1B}": .int(1), "": .int(1),
            String(repeating: "a", count: 33): .int(1),
        ]
        let hostile = try ChannelRequest.validate(try ChannelFixture.body(.hello, args: args))
        #expect(hostile.ignored == [])
        for index in 0..<20 { args["x\(index)"] = .int(1) }
        let many = try ChannelRequest.validate(try ChannelFixture.body(.hello, args: args))
        #expect(many.ignored.count == ChannelLimits.maxIgnoredNames)
        #expect(many.ignored.allSatisfy { $0.hasPrefix("x") })
    }

    @Test func aNullFieldIsAbsent() throws {
        let validated = try ChannelRequest.validate(
            ChannelFixture.body(verb: "notify", args: #"{"title":"Hi","body":null,"tab":null,"path":null,"new":null}"#)
        )
        #expect(validated.action == .notify(ChannelNotify(title: "Hi", body: nil, sound: false, tab: nil)))
        #expect(validated.ignored == [])
        #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "notify", args: #"{"title":null}"#))
            == ChannelFixture.invalid("title"))
    }

    @Test func missingArgsIsEmpty() throws {
        let missing = Data(#"{"v":1,"id":"\#(ChannelFixture.id)","verb":"list"}"#.utf8)
        for data in [missing, ChannelFixture.body(verb: "list", args: "null")] {
            #expect(try ChannelRequest.validate(data).action == .list(ChannelTarget(session: nil)))
        }
    }

    // MARK: - pane.close

    @Test func paneCloseTakesOneTerminal() throws {
        #expect(ChannelVerb.paneClose.fields.map(\.name) == ["ids"])
        #expect(try ChannelRequest.validate(ChannelFixture.body(verb: "pane.close", args: #"{"ids":["a"]}"#)).action == .paneClose(terminalID: "a"))
        for args in ["{}", #"{"ids":[]}"#, #"{"ids":["a","b"]}"#, #"{"ids":"a"}"#, #"{"ids":["a b"]}"#] {
            #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "pane.close", args: args)) == ChannelFixture.invalid("ids"), "\(args)")
        }
        // It can't name a Tab, Pane or Session of this Mac.
        for name in ["pane", "tab", "session"] {
            #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "pane.close", args: #"{"ids":["a"],"\#(name)":"\#(UUID())"}"#)) == ChannelFixture.invalid(name))
        }
    }

    // MARK: - tab.new

    @Test func tabNewTakesOneTerminal() throws {
        #expect(ChannelVerb.tabNew.fields.map(\.name) == ["ids", "background", "pane", "reason"])
        #expect(try ChannelRequest.validate(ChannelFixture.body(verb: "tab.new", args: #"{"ids":["a"]}"#)).action
            == .tabNew(ChannelTabNew(terminalID: "a", isBackground: false, reason: nil)))
        for args in ["{}", #"{"ids":[]}"#, #"{"ids":["a","b"]}"#, #"{"ids":"a"}"#, #"{"ids":["a b"]}"#] {
            #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "tab.new", args: args)) == ChannelFixture.invalid("ids"), "\(args)")
        }
    }

    /// Nor anything else that names a place or a command.
    /// A Session can't be given a folder of this Mac, a place or another Session.
    @Test func sessionNewTakesOnlyATerminal() throws {
        #expect(ChannelVerb.sessionNew.fields.map(\.name) == ["ids", "reason"])
        for name in ["path", "window", "session", "pane", "command", "cwd"] {
            #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "session.new", args: #"{"ids":["a"],"\#(name)":"x"}"#)) == ChannelFixture.invalid(name))
        }
        for args in ["{}", #"{"ids":["a","b"]}"#] {
            #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "session.new", args: args)) == ChannelFixture.invalid("ids"))
        }
    }

    @Test func tabNewRefusesAPlacement() {
        for name in ["pane", "tab", "session", "command", "cwd", "server"] {
            #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "tab.new", args: #"{"ids":["a"],"\#(name)":"x"}"#)) == ChannelFixture.invalid(name))
        }
        let odd = try? ChannelRequest.validate(ChannelFixture.body(verb: "tab.new", args: #"{"ids":["a"],"placement":"right","mode":"observe"}"#))
        #expect(odd?.ignored == ["mode", "placement"])
        #expect(odd?.action == .tabNew(ChannelTabNew(terminalID: "a", isBackground: false, reason: nil)))
    }

    // MARK: - pane.split

    private func view(_ args: String) throws -> ChannelPaneSplit? {
        guard case .paneSplit(let split) = try ChannelRequest.validate(ChannelFixture.body(verb: "pane.split", args: args)).action else { return nil }
        return split
    }

    private func refusal(ofView args: String) -> ChannelRefusal? { ChannelFixture.refusal(ChannelFixture.body(verb: "pane.split", args: args)) }

    @Test func onePaneMayBeNamed() throws {
        func refusal(_ verb: String, _ args: String) -> ChannelRefusal? { ChannelFixture.refusal(ChannelFixture.body(verb: verb, args: args)) }
        let two = #"["a","b"]"#
        #expect(refusal("terminal.show", #"{"ids":["a"],"placement":"right","pane":\#(two)}"#) == ChannelFixture.invalid("pane"))
        #expect(refusal("terminal.show", #"{"ids":["a","b"],"placement":"right","pane":["c"]}"#) == ChannelFixture.invalid("pane"))
        #expect(refusal("tab.new", #"{"ids":["a"],"pane":"c"}"#) == ChannelFixture.invalid("pane"))
        #expect(refusal("pane.split", #"{"view":"logs","pane":\#(two)}"#) == ChannelFixture.invalid("pane"))
        for verb in ["pane.focus", "tab.focus", "pane.show"] { #expect(refusal(verb, #"{"id":\#(two)}"#) == ChannelFixture.invalid("id")) }
        #expect(refusal("pane.show", "{}") == ChannelFixture.invalid("id"), "as locally")
        #expect(refusal("session.focus", #"{"id":["a"]}"#) == ChannelFixture.invalid("id"))
    }

    @Test func aViewIsRequired() throws {
        #expect(ChannelVerb.paneSplit.kind == .edit)
        #expect(refusal(ofView: "{}") == ChannelFixture.invalid("view"))
        #expect(refusal(ofView: #"{"unique":true,"path":"/srv"}"#) == ChannelFixture.invalid("view"))
        #expect(try view(#"{"view":"system-metrics"}"#)
            == ChannelPaneSplit(view: .systemMetrics, direction: .horizontal, path: nil, isUnique: false, pid: nil, predicate: nil, level: nil))
    }

    @Test(arguments: ["terminal", "lm-studio-dashboard", "storage", "unavailable", "Git-Status", ""])
    func viewsThatCannotReadAServerAreInvalid(_ name: String) {
        #expect(refusal(ofView: #"{"view":"\#(name)"}"#) == ChannelFixture.invalid("view"))
    }

    @Test(arguments: ["command", "cwd", "server", "pane", "tab", "session", "window", "wait", "notify", "timeout"])
    func optionsThatRunOrWaitAreRefused(_ name: String) {
        #expect(refusal(ofView: #"{"view":"git-status","\#(name)":"x"}"#) == ChannelFixture.invalid(name))
    }

    @Test func optionsBelongToTheirView() throws {
        let owners = ["path": ("git-status", #""/srv""#), "pid": ("process-status", "7"), "predicate": ("logs", #""x""#)]
        for (name, (owner, value)) in owners {
            for kind in ChannelPaneSplit.views.map(\.rawValue) {
                let args = #"{"view":"\#(kind)","\#(name)":\#(value)}"#
                if kind == owner { #expect(try view(args) != nil) } else { #expect(refusal(ofView: args) == ChannelFixture.invalid(name), "\(args)") }
            }
        }
        #expect(try view(#"{"view":"logs","predicate":"x","level":"debug"}"#)?.level == .debug)
        #expect(refusal(ofView: #"{"view":"logs","level":"debug"}"#) == ChannelFixture.invalid("level"))
        #expect(refusal(ofView: #"{"view":"git-status","level":"debug"}"#) == ChannelFixture.invalid("level"))
        for pid in ["0", "-1", "2147483648", "1.5", #""7""#] {
            #expect(refusal(ofView: #"{"view":"process-status","pid":\#(pid)}"#) == ChannelFixture.invalid("pid"), "\(pid)")
        }
    }

    @Test(arguments: ["", ".", "src", "../x", "./x", "~me/x", "~~", "C:/x"])
    func aRelativePathIsInvalid(_ path: String) throws {
        #expect(refusal(ofView: #"{"view":"git-status","path":"\#(path)"}"#) == ChannelFixture.invalid("path"))
        for good in ["/", "~", "~/", "/srv/a b", "/srv/../x"] {
            #expect(try view(#"{"view":"git-status","path":"\#(good)"}"#)?.path == good)
        }
    }

    /// It would then be another folder. A predicate would match something else.
    @Test(arguments: ["/srv/a\\nb", "/srv/a ", " /srv", "/srv/\\u202ex", "/srv/\\u0007", "/srv/a\\tb"])
    func aPathThatCleaningWouldChangeIsInvalid(_ path: String) throws {
        #expect(refusal(ofView: #"{"view":"git-status","path":"\#(path)"}"#) == ChannelFixture.invalid("path"))
        #expect(refusal(ofView: #"{"view":"logs","predicate":"\#(path)"}"#) == ChannelFixture.invalid("predicate"))
        let longest = "/" + String(repeating: "a", count: 1_023)
        #expect(try view(#"{"view":"git-status","path":"\#(longest)"}"#)?.path == longest)
        #expect(refusal(ofView: #"{"view":"git-status","path":"\#(longest)a"}"#) == ChannelFixture.invalid("path"))
    }

    // MARK: - terminal.show

    private func show(_ args: String) throws -> ChannelTerminalShow? {
        guard case .terminalShow(let show) = try ChannelRequest.validate(ChannelFixture.body(verb: "terminal.show", args: args)).action else { return nil }
        return show
    }

    @Test func terminalShowTakesItsFields() throws {
        #expect(ChannelVerb.terminalShow.fields.map(\.name) == ["ids", "mode", "placement", "pane", "reason"])
        #expect(ChannelVerb.terminalShow.kind == .show)
        #expect(try show(#"{"ids":["Ab9._-"],"mode":"observe","placement":"right","reason":"needs you"}"#)
            == ChannelTerminalShow(terminalIDs: ["Ab9._-"], mode: .observe, placement: .right, reason: "needs you"))
        for args in [#"{"ids":["a"],"mode":"type"}"#, #"{"ids":["a"],"placement":"window"}"#, #"{"ids":["a"],"reason":3}"#] {
            #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "terminal.show", args: args))?.status == .invalid)
        }
    }

    @Test func controlAndATabAreTheDefaults() throws {
        #expect(try show(#"{"ids":["a"]}"#) == ChannelTerminalShow(terminalIDs: ["a"], mode: .control, placement: .tab, reason: nil))
        #expect(try show(#"{"ids":["a"],"reason":"  "}"#)?.reason == nil)
    }

    @Test(arguments: ["", " ", "a b", "a/b", "../a", "a:b", "a\\n", "a\\u202e", "\u{E9}", "a\\u0000", String(repeating: "a", count: 65)])
    func aTerminalIDWithOtherCharactersIsInvalid(_ id: String) {
        #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "terminal.show", args: #"{"ids":["\#(id)"]}"#)) == ChannelFixture.invalid("ids"))
    }

    @Test func theLongestTerminalIDAndNone() throws {
        let longest = String(repeating: "Z", count: 64)
        #expect(try show(#"{"ids":["\#(longest)"]}"#)?.terminalIDs == [longest])
        #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "terminal.show")) == ChannelFixture.invalid("ids"))
    }

    @Test(arguments: ["server", "session", "pane", "tab", "window", "command", "remote", "cwd"])
    func showRefusesAServerASessionAndAPane(_ name: String) {
        let body = ChannelFixture.body(verb: "terminal.show", args: #"{"ids":["a"],"\#(name)":"x"}"#)
        #expect(ChannelFixture.refusal(body) == ChannelFixture.invalid(name))
    }

    @Test func terminalShowTakesAListOfIDs() throws {
        #expect(try show(#"{"ids":["b","a","b","c","a"],"placement":"right"}"#)?.terminalIDs == ["b", "a", "c"])
    }

    @Test(arguments: [#"["a","b c"]"#, #"["a",""]"#, #"["a",3]"#, #"["a",null]"#, #"["a",["b"]]"#])
    func aListWithOneBadIDIsRefusedWhole(_ ids: String) {
        #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "terminal.show", args: #"{"ids":\#(ids)}"#)) == ChannelFixture.invalid("ids"))
    }

    @Test func anEmptyListOrTooManyIsRefused() throws {
        func ids(_ count: Int) -> String { (0..<count).map { #""t\#($0)""# }.joined(separator: ",") }
        #expect(try show(#"{"ids":[\#(ids(8))]}"#)?.terminalIDs.count == 8)
        #expect(try show(#"{"ids":[\#(ids(8)),"t0"]}"#)?.terminalIDs.count == 8)
        for args in [#"{"ids":[]}"#, #"{"ids":[\#(ids(9))]}"#, #"{"ids":"a"}"#, #"{"ids":3}"#] {
            #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "terminal.show", args: args)) == ChannelFixture.invalid("ids"), "\(args)")
        }
    }

    /// As a Beta from before the list sent it. It must not count as a request without ids.
    @Test func aSingleIDFieldIsRefused() {
        #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "terminal.show", args: #"{"id":"a"}"#)) == ChannelFixture.invalid("ids"))
    }

    @Test func downTakesOnlyOneTerminal() throws {
        #expect(try show(#"{"ids":["a","a"],"placement":"down"}"#)?.placement == .down)
        #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "terminal.show", args: #"{"ids":["a","b"],"placement":"down"}"#))
            == ChannelFixture.invalid("placement"))
    }
}
