// RemoteChannelFocusTests.swift

@testable import BattyChannelCore
import BattyCLICore
@testable import BattyCommandsTestSupport
import Foundation
import Testing
@testable import batty

/// `pane focus`, `tab focus`, `session focus`, `pane hide` and `pane show` as sent from a remote terminal.
struct RemoteChannelFocusTests {
    private static let uuid = "0986BBBB-0000-4000-8000-000000000001"
    private static let prefix = "batty: remote terminal on cameron: "
    private static let answered = "\(prefix)answered by Batty on MacBook"
    private static let commands = [["pane", "focus"], ["tab", "focus"], ["session", "focus"], ["pane", "hide"], ["pane", "show", uuid]]

    private func run(_ arguments: [String], _ channel: ScriptedChannelTransport) throws -> RemotePaneFixture {
        try RemotePaneFixture(channel: channel).run(arguments)
    }

    private func edited(_ changed: Bool = true) -> ScriptedChannelTransport {
        ScriptedChannelTransport(result: .object(["changed": .bool(changed)]))
    }

    @Test func eachSendsItsVerbAndPrintsNothing() throws {
        let expected: [([String], ChannelAction)] = [
            (["pane", "focus"], .focus(.pane(nil))), (["pane", "focus", Self.uuid.lowercased()], .focus(.pane(Self.uuid))),
            (["pane", "focus", "t-1"], .focus(.pane("t-1"))),
            (["tab", "focus"], .focus(.tab(nil))), (["tab", "focus", Self.uuid], .focus(.tab(Self.uuid))),
            (["session", "focus"], .focus(.session(nil))), (["session", "focus", Self.uuid], .focus(.session(UUID(uuidString: Self.uuid)))),
            (["pane", "hide"], .paneVisibility(ChannelPaneVisibility(isHidden: true, pane: nil))),
            (["pane", "hide", "--pane", Self.uuid], .paneVisibility(ChannelPaneVisibility(isHidden: true, pane: Self.uuid))),
            (["pane", "show", Self.uuid], .paneVisibility(ChannelPaneVisibility(isHidden: false, pane: Self.uuid))),
        ]
        for (arguments, action) in expected {
            let f = try run(arguments, edited())
            #expect(f.exitCode == 0 && f.output.isEmpty && f.reports == [Self.answered], "\(arguments) \(f.reports)")
            #expect(f.channel.actions == [action], "\(arguments)")
            #expect(f.belfry.calls.isEmpty)
        }
    }

    @Test func whatWasSoAlreadyIsSaid() throws {
        for command in Self.commands {
            #expect(try run(command, edited(false)).reports == [Self.answered, "\(Self.prefix)nothing changed; it was already so"])
        }
    }

    @Test func aBadIdIsNotSent() throws {
        for arguments in [["pane", "focus", "no/id"], ["tab", "focus", "no/id"], ["session", "focus", "t-1"], ["pane", "hide", "--pane", "no/id"], ["pane", "show", "no/id"]] {
            let f = try run(arguments, edited())
            #expect(f.exitCode != 0 && f.channel.sent.isEmpty && f.reports.first?.contains("invalid") == true, "\(arguments)")
        }
    }

    /// Batty before 1.6.11 doesn't know the verbs.
    @Test func anOlderBattyIsNamed() throws {
        for command in Self.commands {
            let f = try run(command, ScriptedChannelTransport(status: .unsupported))
            #expect(f.exitCode != 0 && f.output.isEmpty)
            #expect(f.reports == ["batty: Batty on MacBook doesn't support `\(command[0]) \(command[1])` from a remote terminal. Update it there."])
        }
    }

    @Test func aRefusedFocusPointsToNotify() throws {
        let why = "the user isn't typing in a terminal on cameron in this Window, so the focus stays where it is"
        for command in Self.commands {
            let f = try run(command, ScriptedChannelTransport(status: .failed, message: why))
            #expect(f.exitCode != 0)
            #expect(f.reports.joined().contains(why))
            #expect(f.reports.joined().contains("notify --title <text>") == (command[1] == "focus"), "\(command)")
        }
    }
}
