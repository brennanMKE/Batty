// ChannelAnswerTests.swift

@testable import BattyChannelCore
@testable import BattyCLITestSupport
import BattyXPCCore
import Foundation
import Testing

nonisolated struct ChannelAnswerTests {
    private static let hello = ChannelHello(handled: [.hello, .id, .list, .sessionInfo, .notify, .projectCreate])
    private static let identity = ChannelIdentity(sessionID: UUID(), paneID: UUID(), tabID: UUID(), server: "cameron")
    private static let session = ChannelSession(
        id: UUID(), name: "Help Desk", color: "teal", symbol: "server", project: "FamilyHelpDesk",
        panes: [.init(
            id: UUID(), kind: PaneContentKind.terminal.rawValue, isHidden: true,
            tabs: [.init(id: UUID(), title: "claude", workingDirectory: "/srv/a", isActive: true)], otherTabs: 2
        )]
    )
    private static let notify = NotifyReply(
        result: .dropped, bellID: UUID(), dropReason: .muted, sessionID: UUID(), paneID: UUID(), tabID: UUID()
    )
    private static var project: ChannelProject {
        var project = ChannelProject(created: true, changed: true)
        project.name = "FamilyHelpDesk"
        project.color = "teal"
        project.symbol = "server"
        project.shared = true
        project.background = .init(set: "Abstract", image: "Blue Waves", opacity: 60)
        project.colorHex = "#123456"
        project.symbolName = "envelope.fill"
        project.themeDark = "Nord"
        project.themeLight = "Nord Light"
        project.terminalOpacity = 80
        project.remote = "cameron"
        project.remoteRoot = "~/Developer/Desk"
        project.opensOn = "remote"
        project.warnings = ["no picture"]
        return project
    }

    private static var sessionEdit: ChannelSessionEdit {
        var edit = ChannelSessionEdit(sessionID: ChannelFixture.session, changed: true)
        edit.name = "Help Desk"
        edit.title = "Help Desk"
        edit.color = "teal"
        edit.symbol = "server"
        edit.symbolName = "server.rack"
        edit.themeDark = "Nord"
        edit.themeLight = "Nord Light"
        return edit
    }

    private static var reminder: ChannelReminder {
        var reminder = ChannelReminder(id: ChannelFixture.id)
        reminder.sessionID = ChannelFixture.session
        reminder.state = "due"
        reminder.kind = "tomorrow"
        reminder.dueAt = "2026-10-15T16:00:00Z"
        reminder.note = "check the build"
        reminder.noteWithheld = true
        reminder.read = true
        return reminder
    }

    private static var reminderEdit: ChannelReminderEdit {
        var edit = ChannelReminderEdit(sessionID: ChannelFixture.session, changed: true)
        edit.reminder = reminder
        edit.cancelled = true
        edit.id = ChannelFixture.tab
        edit.result = "removed"
        return edit
    }

    private static var backgroundEdit: ChannelBackgroundEdit {
        var edit = ChannelBackgroundEdit(level: "tab", id: ChannelFixture.tab, changed: true, followsNextLevel: true)
        edit.set = "Abstract"
        edit.image = "Blue Waves"
        edit.imageOpacityPercent = 60
        edit.terminalOpacityPercent = 80
        return edit
    }

    private func roundTrip<Value: Codable & Equatable>(_ value: Value) throws -> Bool {
        let answer = ChannelAnswer(
            id: ChannelFixture.id, status: .ok, result: try ChannelJSON(encoding: value), message: "Done.",
            ignored: ["urgency"], app: "Batty/1.7.0", mac: "MacBook"
        )
        let decoded = try ChannelAnswer.decode(try answer.encoded())
        return decoded == answer && decoded.result(as: Value.self) == value
    }

    @Test(arguments: ChannelVerb.allCases)
    func everyVerbsResultRoundTrips(_ verb: ChannelVerb) throws {
        switch verb {
        case .hello: #expect(try roundTrip(Self.hello))
        case .id: #expect(try roundTrip(Self.identity))
        case .list, .sessionInfo: #expect(try roundTrip(Self.session))
        case .notify: #expect(try roundTrip(Self.notify))
        case .projectCreate, .projectEdit:
            #expect(try roundTrip(Self.project))
            #expect(try roundTrip(ChannelProject(created: false, changed: false)))
        case .projectList:
            #expect(try roundTrip(ChannelProjectList(projects: [.init(
                id: ChannelFixture.id, name: "Site", folder: "~/Developer/site", color: "violet", symbol: "hammer", panes: 2, isOpen: true, opens: false)], server: "cameron", omitted: 3)))
        case .projectOpen: #expect(try roundTrip(ChannelProjectOpened(id: ChannelFixture.id, name: "Site", created: true, focused: false)))
        case .sessionRename, .sessionSet: #expect(try roundTrip(Self.sessionEdit))
        case .backgroundApply:
            #expect(try roundTrip(Self.backgroundEdit))
            #expect(try roundTrip(ChannelBackgroundEdit(level: "pane", id: ChannelFixture.tab, changed: false, followsNextLevel: true)))
        case .backgroundList:
            #expect(try roundTrip(ChannelBackgroundList(images: [.init(set: "Abstract", title: "Blue Waves", description: "Dark, calm")], omitted: 2, note: "data")))
            #expect(try roundTrip(ChannelBackgroundList(images: [], note: ChannelBackgroundList.notLoadedNote)))
        case .tabRename: #expect(try roundTrip(ChannelTabEdit(tabID: ChannelFixture.tab, changed: true, title: "deploy")))
        case .sessionRemind, .reminderCancel: #expect(try roundTrip(Self.reminderEdit))
        case .reminderList: #expect(try roundTrip(ChannelReminderList(reminders: [Self.reminder])))
        case .sessionMute, .sessionUnmute:
            #expect(try roundTrip(ChannelMuteEdit(sessionID: ChannelFixture.session, muted: true, changed: true)))
        case .paneClose: #expect(try roundTrip(ChannelPaneClosed(closed: true)))
        case .paneFocus, .tabFocus, .sessionFocus, .paneHide, .paneShow:
            #expect(try roundTrip(ChannelPaneEdit(sessionID: ChannelFixture.session, paneID: ChannelFixture.id, tabID: ChannelFixture.tab, changed: true)))
        case .tabClose: #expect(try roundTrip(ChannelTabClosed(tabID: ChannelFixture.tab, paneClosed: true, sessionClosed: false)))
        case .sessionClose:
            #expect(try roundTrip(ChannelSessionClosed(sessionID: ChannelFixture.session, closedPaneIDs: [ChannelFixture.id], closedTabIDs: [ChannelFixture.tab])))
        case .bellList:
            #expect(try roundTrip(ChannelBellFeed(
                entries: [.init(id: ChannelFixture.id, time: "2026-12-28T10:00:00Z", firstTime: "2026-12-28T09:00:00Z", paneID: ChannelFixture.session,
                                tabID: ChannelFixture.tab, path: "Desk / 1 / zsh", title: "Done", body: "0 errors", textWithheld: nil, source: "osc",
                                repeatCount: 2, seen: true)],
                sessionID: ChannelFixture.session, unreadOnly: true, others: 3)))
        case .bellClear: #expect(try roundTrip(ChannelBellsCleared(marked: 2, sessionID: ChannelFixture.session, tabID: ChannelFixture.tab)))
        case .bellJump:
            #expect(try roundTrip(ChannelBellJump(jumped: true, id: ChannelFixture.id, sessionID: ChannelFixture.session, paneID: ChannelFixture.id, tabID: ChannelFixture.tab)))
            #expect(try roundTrip(ChannelBellJump(jumped: false)))
        case .paneSplit: #expect(try roundTrip(ChannelPaneCreated(paneID: ChannelFixture.tab, created: true)))
        case .terminalShow, .tabNew, .sessionNew:
            #expect(try roundTrip(ChannelTerminalsShown(terminals: [
                .init(terminalID: "t1", tabID: ChannelFixture.tab, paneID: ChannelFixture.session, role: "observer", isNew: true),
                .init(terminalID: "t2", notShown: .ended, message: "that terminal has ended"),
            ])))
        }
    }

    @Test func theLongestShowAnswerFits() throws {
        let ids = (0..<ChannelLimits.shownTerminals).map { "\($0)" + String(repeating: "x", count: ChannelLimits.terminalID - 1) }
        for terminals in [
            ids.map { ChannelTerminalsShown.Terminal(terminalID: $0, tabID: ChannelFixture.tab, paneID: ChannelFixture.session, role: "controller", isNew: true) },
            ids.map { .init(terminalID: $0, notShown: .unknownKind, message: String(repeating: "x", count: 200)) },
        ] {
            let answer = ChannelAnswer(id: ChannelFixture.id, status: .ok, result: try ChannelJSON(encoding: ChannelTerminalsShown(terminals: terminals)),
                                       app: "Batty Beta/1.6.10", mac: String(repeating: "m", count: 253))
            #expect(try ChannelAnswer.decode(answer.encoded()).result(as: ChannelTerminalsShown.self)?.terminals == terminals)
        }
    }

    @Test func helloSaysThatNoVerbAsks() {
        #expect(ChannelHello(handled: [.id, .terminalShow]).verbs
            == [.init(verb: "id", asks: false), .init(verb: "terminal.show", asks: false)])
    }

    @Test(arguments: ChannelStatus.known)
    func everyStatusRoundTrips(_ status: ChannelStatus) throws {
        let answer = ChannelAnswer(id: nil, status: status, field: "title", message: "Because.")
        #expect(try ChannelAnswer.decode(try answer.encoded()) == answer)
    }

    @Test func aDeclinedAnswerHasNoResult() throws {
        let data = try ChannelAnswer(id: ChannelFixture.id, status: .declined).encoded()
        #expect(String(decoding: data, as: UTF8.self)
            == #"{"id":"\#(ChannelFixture.id.uuidString)","status":"declined","v":1}"#)
        #expect(try ChannelAnswer.decode(data).result == nil)
    }

    @Test func anUnknownStatusDecodesAndIsAProblem() throws {
        let answer = try ChannelAnswer.decode(Data(#"{"status":"postponed","until":5}"#.utf8))
        #expect(answer.status.rawValue == "postponed")
        #expect(answer.problem(verb: .notify)
            == "Batty on the Mac showing this terminal gave an answer this `batty` doesn't know.")
    }

    @Test func aStatusThatIsMissingOrDisguisedIsUnreadable() {
        for text in ["{}", #"{"status":1}"#, #"{"status":""}"#, #"{"status":"ok\u200b"}"#, #"{"status":" ok"}"#, "[]"] {
            #expect(throws: ChannelAnswer.Failure.unreadable, "\(text)") { try ChannelAnswer.decode(Data(text.utf8)) }
        }
    }

    @Test func fieldsOfAnotherTypeAreNil() throws {
        let text = #"{"status":"ok","id":7,"field":[],"message":1,"ignored":"x","app":{},"mac":null,"result":null}"#
        #expect(try ChannelAnswer.decode(Data(text.utf8)) == ChannelAnswer(id: nil, status: .ok))
    }

    @Test func unknownResultKeysSurviveInTheRawResult() throws {
        let text = #"{"status":"ok","result":{"verbs":[{"verb":"id","asks":false,"since":"1.8"}],"more":[1,2.5,null]}}"#
        let answer = try ChannelAnswer.decode(Data(text.utf8))
        #expect(answer.result(as: ChannelHello.self) == ChannelHello(handled: [.id]))
        #expect(answer.result == .object([
            "verbs": .array([.object(["verb": .string("id"), "asks": .bool(false), "since": .string("1.8")])]),
            "more": .array([.int(1), .double(2.5), .null]),
        ]))
    }

    @Test func anUnreadableResultIsNilNotAnError() throws {
        let answer = try ChannelAnswer.decode(Data(#"{"status":"ok","result":{"result":"queued"}}"#.utf8))
        #expect(answer.result(as: NotifyReply.self) == nil)
        #expect(answer.result == .object(["result": .string("queued")]))
        #expect(answer.problem(verb: .notify) == nil)
    }

    @Test func answerStringsAreCleanedOnDecode() throws {
        let hostile = "a\u{1B}[2J\u{202E}b"
        let answer = ChannelAnswer(
            id: nil, status: .failed, field: hostile,
            result: .object([hostile: .array([.string(hostile), .object(["k": .string(hostile)])])]),
            message: hostile, ignored: [hostile], app: hostile, mac: hostile
        )
        let clean = "a[2Jb"
        #expect(try ChannelAnswer.decode(try answer.encoded()) == ChannelAnswer(
            id: nil, status: .failed, field: clean,
            result: .object([clean: .array([.string(clean), .object(["k": .string(clean)])])]),
            message: clean, ignored: [clean], app: clean, mac: clean
        ))
    }

    @Test func anAnswerThatIsTooBigOrTooDeepIsRefused() throws {
        let small = Data(#"{"status":"ok"}"#.utf8)
        let atLimit = small + Data(repeating: UInt8(ascii: " "), count: ChannelLimits.maxBytes - small.count)
        #expect(try ChannelAnswer.decode(atLimit).status == .ok)
        #expect(throws: ChannelAnswer.Failure.tooBig) { try ChannelAnswer.decode(atLimit + [UInt8(ascii: " ")]) }

        func nested(_ levels: Int) -> Data {
            let value = String(repeating: "[", count: levels - 1) + String(repeating: "]", count: levels - 1)
            return Data(#"{"status":"ok","result":\#(value)}"#.utf8)
        }
        #expect(try ChannelAnswer.decode(nested(ChannelLimits.maxAnswerDepth)).status == .ok)
        #expect(throws: ChannelAnswer.Failure.unreadable) {
            try ChannelAnswer.decode(nested(ChannelLimits.maxAnswerDepth + 1))
        }
    }

    @Test func encodingOverTheLimitThrows() {
        let answer = ChannelAnswer(
            id: nil, status: .ok, message: String(repeating: "x", count: ChannelLimits.maxBytes)
        )
        #expect(throws: ChannelAnswer.Failure.tooBig) { try answer.encoded() }
    }

    // MARK: - Text for people

    private func problem(
        _ status: ChannelStatus, field: String? = nil, message: String? = nil, mac: String? = "MacBook", verb: ChannelVerb = .terminalShow, app: String? = nil
    ) -> String? {
        ChannelAnswer(id: nil, status: status, field: field, message: message, app: app, mac: mac).problem(verb: verb)
    }

    private let question = "The question is in the speech bubble on this terminal's Tab in Batty on the user's Mac, or Control-click that Tab > Review Request…."
    private let byHand = "Or they choose Window > Show Remote Terminals there and open the terminal themselves."

    /// Only a Batty before 1.6.11 has a question behind it.
    @Test func aBattyThatAsksSaysWhereTheQuestionIs() {
        let busy = "Batty on MacBook is still busy with other requests from this terminal. This one wasn't done."
        for app in ["Batty/1.6.10", "Batty/1.6", "Batty/1.5.12"] {
            #expect(problem(.busy, app: app) == "\(busy) \(question) \(byHand)")
            #expect(problem(.waiting, verb: .sessionRename, app: app) == "Batty on MacBook hasn't done it yet. It may be waiting for the user. \(question)")
        }
        for app in ["Batty/1.6.11", "Batty/1.7.0", "Batty/2.0", "Other/1.0.0", "Batty", nil] { #expect(problem(.busy, app: app) == busy) }
    }

    @Test func problemTextForEachStatus() {
        #expect(problem(.ok) == nil)
        #expect(problem(.declined) == "Declined in Batty on the Mac showing this terminal.")
        #expect(problem(.off)
            == "Requests from programs is set to Never for this server, in Settings > Remote Terminals of Batty on the Mac showing this terminal.")
        #expect(problem(.waiting) == "Waiting for the user in Batty on MacBook. It isn't done yet. \(question) \(byHand)")
        #expect(problem(.waiting, mac: nil)
            == "Waiting for the user in Batty on the Mac showing this terminal. It isn't done yet. \(question) \(byHand)")
        #expect(problem(.waiting, verb: .sessionRename) == "Batty on MacBook hasn't done it yet. It may be waiting for the user.")
        #expect(problem(.busy)
            == "Batty on MacBook is still busy with other requests from this terminal. This one wasn't done.")
        #expect(problem(.unsupported)
            == "Batty on MacBook doesn't support `terminal show` from a remote terminal.")
        #expect(problem(.failed) == "Batty on MacBook couldn't do it.")
        #expect(problem(.failed, message: "The disk is full.") == "Batty on MacBook couldn't do it: The disk is full.")
        #expect(problem(ChannelStatus(rawValue: "later"))
            == "Batty on MacBook gave an answer this `batty` doesn't know.")
    }

    @Test func offUsesItsOwnTextAndNotTheMessage() {
        #expect(problem(.off, message: "The setting is Never.") == ChannelAnswer.offProblem)
    }

    @Test func invalidTextNamesTheField() {
        #expect(problem(.invalid, field: "startup-command") == "Batty on MacBook refused `startup-command`.")
        #expect(problem(.invalid) == "Batty on MacBook refused the request.")
    }

    // MARK: - Worked examples

    @Test func theWorkedExamplesDecode() throws {
        let id = ChannelFixture.id.uuidString
        let pane = "B2000000-0000-4000-8000-000000000002"
        let bell = "D4000000-0000-4000-8000-000000000004"
        let session = ChannelFixture.session.uuidString
        let tab = ChannelFixture.tab.uuidString

        let requests: [(String, ChannelAction)] = [
            (#"{"v":1,"id":"\#(id)","verb":"hello","cli":"1.7.0"}"#, .hello),
            (#"{"v":1,"id":"\#(id)","verb":"list","cli":"1.7.0"}"#, .list(ChannelTarget(session: nil))),
            (
                #"{"v":1,"id":"\#(id)","verb":"notify","args":{"title":"Build finished","body":"0 errors, 2 warnings","sound":true},"cli":"1.7.0"}"#,
                .notify(ChannelNotify(title: "Build finished", body: "0 errors, 2 warnings", sound: true, tab: nil))
            ),
            (
                #"{"v":1,"id":"\#(id)","verb":"project.create","args":{"from-session":true,"name":"FamilyHelpDesk","color":"teal","symbol":"server","shared":true,"background-set":"Abstract","background-image":"Blue Waves","opacity":60},"cli":"1.7.0"}"#,
                .projectCreate(ChannelProjectFields(
                    name: "FamilyHelpDesk", color: .named("teal"), symbol: .curated("server"), shared: true,
                    picture: .named(ChannelBackground(set: "Abstract", image: "Blue Waves")), opacity: 60))
            ),
        ]
        for (text, action) in requests {
            let validated = try ChannelRequest.validate(Data(text.utf8))
            #expect(validated.action == action)
            #expect(validated.cli == "1.7.0")
        }

        func answer(_ rest: String) throws -> ChannelAnswer {
            let text = #"{"v":1,"id":"\#(id)","app":"Batty/1.7.0","mac":"MacBook",\#(rest)}"#
            let answer = try ChannelAnswer.decode(Data(text.utf8))
            #expect(answer.id == ChannelFixture.id)
            #expect(answer.app == "Batty/1.7.0")
            #expect(answer.mac == "MacBook")
            return answer
        }

        let hello = try answer(#""status":"ok","result":{"verbs":[{"verb":"hello","asks":false},{"verb":"id","asks":false},{"verb":"list","asks":false},{"verb":"session.info","asks":false},{"verb":"notify","asks":false},{"verb":"project.create","asks":false}]}"#)
        #expect(hello.result(as: ChannelHello.self) == Self.hello)

        let list = try answer(#""status":"ok","result":{"id":"\#(session)","name":"Help Desk","color":"teal","symbol":"server","project":"FamilyHelpDesk","panes":[{"id":"\#(pane)","kind":"terminal","isHidden":false,"otherTabs":2,"tabs":[{"id":"\#(tab)","title":"claude - fix the login form","isActive":true,"workingDirectory":"/Users/brennan/Developer/FamilyHelpDesk"}]}]}"#)
        let shown = try #require(list.result(as: ChannelSession.self))
        #expect(shown.name == "Help Desk")
        #expect(shown.panes.first?.otherTabs == 2)
        #expect(shown.panes.first?.tabs.first?.workingDirectory == "/Users/brennan/Developer/FamilyHelpDesk")

        let notify = try answer(#""status":"ok","result":{"result":"recorded","bellID":"\#(bell)","sessionID":"\#(session)","paneID":"\#(pane)","tabID":"\#(tab)"}"#)
        #expect(notify.result(as: NotifyReply.self)?.result == .recorded)
        #expect(notify.result(as: NotifyReply.self)?.tabID == ChannelFixture.tab)

        let project = try answer(#""status":"ok","message":"Saved as Project FamilyHelpDesk.","result":{"name":"FamilyHelpDesk","created":true,"changed":true,"color":"teal","symbol":"server","shared":true,"storedOn":"this-mac","background":{"set":"Abstract","image":"Blue Waves","opacity":60}}"#)
        #expect(project.message == "Saved as Project FamilyHelpDesk.")
        #expect(project.result(as: ChannelProject.self)?.background
            == ChannelProject.Background(set: "Abstract", image: "Blue Waves", opacity: 60))

        let declined = try answer(#""status":"declined","message":"Declined in Batty.""#)
        #expect(declined.status == .declined)
        #expect(declined.result == nil)
    }
}
