// RemoteChannelReminderTests.swift

@testable import BattyChannelCore
import BattyCLICore
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
@testable import batty

/// Reminders from the command line to the channel. A scripted transport stands in for Belfry, and
/// no command's `run()` is ever called.
struct RemoteChannelReminderTests {
    private nonisolated static let session = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private nonisolated static let id = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
    private static let prefix = "batty: remote terminal on cameron: "
    private static let answered = "\(prefix)answered by Batty on MacBook"

    private func answer(_ edit: (inout ChannelReminderEdit) -> Void) throws -> ChannelJSON {
        var result = ChannelReminderEdit(sessionID: Self.session, changed: true)
        edit(&result)
        return try ChannelJSON(encoding: result)
    }

    private func setAnswer(dueAt: String?, changed: Bool = true) throws -> ChannelJSON {
        var result = ChannelReminderEdit(sessionID: Self.session, changed: changed)
        result.reminder = ChannelReminder(id: Self.id)
        result.reminder?.dueAt = dueAt
        result.reminder?.note = "check the build"
        return try ChannelJSON(encoding: result)
    }

    @Test func eachOptionIsSent() throws {
        func remind(_ action: SessionRemindAction, _ text: String? = nil, session: UUID? = nil) -> ChannelAction {
            .sessionRemind(ChannelSessionRemind(action: action, text: text, session: session))
        }
        let time = SessionRemindTimeOfDay(hour: 17, minute: 30)
        let cases: [([String], ChannelAction)] = [
            (["session", "remind", "check the build", "--in", "1h30m", "--session", Self.session.uuidString.lowercased()],
             remind(.after(minutes: 90), "check the build", session: Self.session)),
            (["session", "remind", "--note", "check the build", "--at", "17:30"], remind(.today(time: time), "check the build")),
            (["session", "remind", "--tomorrow", "--at", "17:30", "--json"], remind(.tomorrow(time: time))),
            (["session", "remind", "--tomorrow"], remind(.tomorrow(time: nil))),
            (["session", "remind", "--cancel"], remind(.cancel)),
            (["reminder", "list"], .reminderList(ChannelTarget(session: nil))),
            (["reminder", "list", "--self"], .reminderList(ChannelTarget(session: nil))),
            (["reminder", "list", "--session", Self.session.uuidString], .reminderList(ChannelTarget(session: Self.session))),
            (["reminder", "cancel", Self.id.uuidString.lowercased()], .reminderCancel(id: Self.id)),
        ]
        for (arguments, action) in cases {
            let transport = ScriptedChannelTransport(result: .object([:]))
            _ = try ChannelDispatch(arguments, channel: transport)
            #expect(transport.actions == [action], "\(arguments)")
            #expect(transport.sent.first?.limit == (action.verb == .reminderList ? RemoteChannelClient.tellLimit : RemoteChannelClient.askLimit))
        }
    }

    @Test func aMalformedSessionIDIsNotSent() throws {
        for arguments in [["session", "remind", "--in", "5m"], ["reminder", "list"]] {
            let transport = ScriptedChannelTransport(result: .object([:]))
            let run = try ChannelDispatch(arguments + ["--session", "garbage"], channel: transport)
            #expect(run.exitCode == 1 && run.reports == ["batty: invalid --session id: garbage"])
            #expect(transport.sent.isEmpty)
        }
    }

    @Test func aLongTextIsCutAndSaid() throws {
        let transport = ScriptedChannelTransport(result: try setAnswer(dueAt: nil))
        let run = try ChannelDispatch(["session", "remind", String(repeating: "é", count: 600), "--in", "5m"], channel: transport)
        guard case .sessionRemind(let sent)? = transport.actions.first else {
            Issue.record("nothing was sent")
            return
        }
        #expect(sent.text == String(repeating: "é", count: 499) + "…")
        #expect(run.reports == [Self.answered, "\(Self.prefix)the text was cut: a Reminder can have 500 characters"])
        let whole = try ChannelDispatch(["session", "remind", String(repeating: "é", count: 500), "--in", "5m"], channel: transport)
        #expect(whole.reports == [Self.answered])
    }

    /// The time is the other Mac's, so the line says in which zone it is printed.
    @Test func theConfirmationNamesTheTimeZone() throws {
        let answer = ChannelAnswer(id: nil, status: .ok, result: try setAnswer(dueAt: "2026-10-15T16:00:00Z"))
        let text = try #require(RemoteChannelReminder.confirmation(
            answer, isTomorrow: true, calendar: ReminderFixture.calendar(), locale: Locale(identifier: "en_US")))
        #expect(text.replacingOccurrences(of: "\u{202F}", with: " ") == "Reminder set for Thu, Oct 15 at 9:00 AM PDT — check the build")
    }

    @Test func aTimeThatIsNotToldIsSaidAsTomorrow() throws {
        let transport = ScriptedChannelTransport(result: try setAnswer(dueAt: nil))
        #expect(try ChannelDispatch(["session", "remind", "check the build", "--tomorrow"], channel: transport).output
            == ["Reminder set for tomorrow — check the build"])
    }

    @Test func aCancelSaysWhetherOneWasPending() throws {
        for (cancelled, text) in [(true, "Reminder cancelled"), (false, "No Reminder was pending")] {
            let transport = ScriptedChannelTransport(result: try answer { $0 = ChannelReminderEdit(sessionID: Self.session, changed: cancelled); $0.cancelled = cancelled })
            let run = try ChannelDispatch(["session", "remind", "--cancel"], channel: transport)
            #expect(run.output == [text] && run.reports == [Self.answered])
        }
    }

    @Test func unchangedIsSaid() throws {
        let transport = ScriptedChannelTransport(result: try setAnswer(dueAt: nil, changed: false))
        #expect(try ChannelDispatch(["session", "remind", "check the build", "--at", "17:30"], channel: transport).reports
            == [Self.answered, "\(Self.prefix)nothing changed; it was already so"])
    }

    @Test func aWithheldTextIsSaid() throws {
        var due = ChannelReminder(id: Self.id)
        due.state = "due"
        due.dueAt = "2026-10-15T16:00:00Z"
        due.noteWithheld = true
        var pending = ChannelReminder(id: Self.session)
        pending.state = "pending"
        pending.dueAt = "2026-10-16T16:00:00Z"
        pending.note = "check the build"
        let transport = ScriptedChannelTransport(result: try ChannelJSON(encoding: ChannelReminderList(reminders: [due, pending])))
        #expect(try ChannelDispatch(["reminder", "list"], channel: transport).output == [
            "STATE    ID                                    DUE                   NOTE",
            "due      \(Self.id)  2026-10-15T16:00:00Z  (set by the user)",
            "pending  \(Self.session)  2026-10-16T16:00:00Z  check the build",
        ])
        let none = ScriptedChannelTransport(result: try ChannelJSON(encoding: ChannelReminderList(reminders: [])))
        #expect(try ChannelDispatch(["reminder", "list"], channel: none).output == ["No Reminders."])
    }

    @Test func cancelByIDPrintsNothing() throws {
        let transport = ScriptedChannelTransport(result: try answer { $0.id = Self.id; $0.result = "removed" })
        let run = try ChannelDispatch(["reminder", "cancel", Self.id.uuidString], channel: transport)
        #expect(run.output.isEmpty && run.reports == [Self.answered] && run.exitCode == 0)
    }

    @Test func mutePrintsNothingAndSaysWhenNothingChanged() throws {
        for (verb, action) in [("mute", ChannelSessionMute(muted: true, session: nil)), ("unmute", ChannelSessionMute(muted: false, session: nil))] {
            for changed in [true, false] {
                let transport = ScriptedChannelTransport(result: try ChannelJSON(encoding: ChannelMuteEdit(
                    sessionID: Self.session, muted: action.muted, changed: changed)))
                let run = try ChannelDispatch(["session", verb], channel: transport)
                #expect(transport.actions == [.sessionMute(action)])
                #expect(run.output.isEmpty && run.exitCode == 0)
                #expect(run.reports == [Self.answered] + (changed ? [] : ["\(Self.prefix)nothing changed; it was already so"]))
                #expect(try ChannelDispatch(["session", verb, "--json"], channel: transport).reports.isEmpty)
            }
            let transport = ScriptedChannelTransport(result: .object([:]))
            _ = try ChannelDispatch(["session", verb, "--session", Self.session.uuidString], channel: transport)
            #expect(transport.actions == [.sessionMute(ChannelSessionMute(muted: action.muted, session: Self.session))])
        }
    }

    @Test func jsonIsTheRawResult() throws {
        let result: [String: ChannelJSON] = ["sessionID": .string("x"), "changed": .bool(false), "later": .int(3)]
        for arguments in [["session", "remind", "--in", "5m"], ["reminder", "list"], ["reminder", "cancel", Self.id.uuidString]] {
            let run = try ChannelDispatch(arguments + ["--json"], channel: ScriptedChannelTransport(result: .object(result)))
            let by = ChannelJSON.object(["mac": .string("MacBook"), "app": .string("Batty/1.7.0")])
            #expect(try run.json == .object(result.merging(["answeredBy": by]) { $1 }))
            #expect(run.reports.isEmpty)
            // Without --json, a result this build can't read is printed as it is.
            if arguments != ["reminder", "cancel", Self.id.uuidString] {
                #expect(try ChannelDispatch(arguments, channel: ScriptedChannelTransport(result: .object(result))).json == .object(result))
            }
        }
    }

    @Test func aRefusedTimeSaysWhy() throws {
        let run = try ChannelDispatch(["session", "remind", "--at", "0:00"],
                                      channel: ScriptedChannelTransport(status: .failed, message: "that time has already passed"))
        #expect(run.exitCode == XPCExitCode.requestFailed && run.output.isEmpty)
        #expect(run.reports.count == 1 && run.reports[0].contains("that time has already passed"))
    }
}
