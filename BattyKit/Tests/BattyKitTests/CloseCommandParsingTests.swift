// CloseCommandParsingTests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct CloseCommandParsingTests {
    private let id = UUID().uuidString

    private func expectUsageError<C: ParsableCommand>(_ type: C.Type, _ arguments: [String], mentions: [String]) {
        do {
            _ = try type.parse(arguments)
            Issue.record("parse \(arguments) must fail")
        } catch {
            #expect(type.exitCode(for: error) == ExitCode.validationFailure)
            let message = type.message(for: error)
            for word in mentions { #expect(message.contains(word), "\(message) should mention \(word)") }
        }
    }

    @Test func paneCloseWithNoArgumentsFailsValidation() {
        expectUsageError(PaneCloseCommand.self, [], mentions: ["--pane", "--self"])
    }

    @Test func paneCloseWithPaneAndSelfFailsValidation() {
        expectUsageError(PaneCloseCommand.self, ["--pane", id, "--self"], mentions: ["--pane", "--self"])
    }

    @Test func paneCloseAcceptsSelf() throws {
        let command = try PaneCloseCommand.parse(["--self"])
        #expect(command.`self`)
        #expect(command.pane == nil)
    }

    @Test func paneCloseAcceptsExplicitPane() throws {
        let command = try PaneCloseCommand.parse(["--pane", id])
        #expect(command.pane == id)
        #expect(!command.`self`)
    }

    @Test func sessionCloseWithNoArgumentsFailsValidation() {
        expectUsageError(SessionCloseCommand.self, [], mentions: ["--session", "--self"])
    }

    @Test func sessionCloseWithSessionAndSelfFailsValidation() {
        expectUsageError(SessionCloseCommand.self, ["--session", id, "--self"], mentions: ["--session", "--self"])
    }

    @Test func sessionCloseAcceptsSelf() throws {
        let command = try SessionCloseCommand.parse(["--self"])
        #expect(command.`self`)
        #expect(command.session == nil)
    }

    @Test func sessionCloseAcceptsExplicitSession() throws {
        let command = try SessionCloseCommand.parse(["--session", id])
        #expect(command.session == id)
    }

    @Test func tabCloseWithNoArgumentsFailsValidation() {
        expectUsageError(TabCloseCommand.self, [], mentions: ["--tab", "--self"])
    }

    @Test func tabCloseWithTabAndSelfFailsValidation() {
        expectUsageError(TabCloseCommand.self, ["--tab", id, "--self"], mentions: ["--tab", "--self"])
    }

    @Test func tabCloseAcceptsSelf() throws {
        #expect(try TabCloseCommand.parse(["--self", "--json"]).`self`)
    }

    @Test func tabCloseAcceptsExplicitTab() throws {
        #expect(try TabCloseCommand.parse(["--tab", id]).tab == id)
    }

    @Test func paneFocusHideAndSessionInfoStillParseWithNoTarget() throws {
        _ = try PaneHideCommand.parse([])
        _ = try SessionInfoCommand.parse([])
    }

    @Test(arguments: ["pane", "session", "tab"])
    func closeVerbsDeclareExactlyOneOfIdAndSelf(noun: String) {
        let schema: CapabilitiesInputSchemaPayload = switch noun {
        case "pane": PaneCloseCommand.capabilitiesInputSchema
        case "session": SessionCloseCommand.capabilitiesInputSchema
        default: TabCloseCommand.capabilitiesInputSchema
        }
        let exactlyOne = schema.conflicts.filter { $0.kind == .exactlyOne }
        #expect(exactlyOne.map(\.parameters) == [[noun, "self"]])
        #expect(schema.properties["self"]?.type == "boolean")
        #expect(schema.properties["self"]?.cliKind == .flag)
        #expect(schema.required.isEmpty)
    }

    @Test func closeVerbHelpNoLongerMentionsFallback() {
        let texts = [
            PaneCloseCommand.capabilitiesInputSchema.properties["pane"]?.description ?? "",
            SessionCloseCommand.capabilitiesInputSchema.properties["session"]?.description ?? "",
            TabCloseCommand.capabilitiesInputSchema.properties["tab"]?.description ?? "",
            PaneCloseCommand.helpMessage(), SessionCloseCommand.helpMessage(), TabCloseCommand.helpMessage(),
        ]
        for text in texts { #expect(!text.contains("Falls back"), "\(text)") }
    }

    @Test func paneCloseAcceptsJSON() throws {
        let command = try PaneCloseCommand.parse(["--pane", id, "--json"])
        #expect(command.json)
        #expect(try !PaneCloseCommand.parse(["--pane", id]).json)
    }

    @Test func sessionCloseAcceptsJSON() throws {
        let command = try SessionCloseCommand.parse(["--session", id, "--json"])
        #expect(command.json)
        #expect(try !SessionCloseCommand.parse(["--session", id]).json)
    }

    @Test func notifyAcceptsJSON() throws {
        let command = try NotifyCommand.parse(["--title", "t", "--json"])
        #expect(command.json)
        #expect(try !NotifyCommand.parse(["--title", "t"]).json)
    }

    @Test func aMalformedIDEndsTheCommandWithExitOne() {
        #expect(throws: ExitCode.failure) { try resolveTargetPaneID(flag: "not-a-uuid") }
        #expect(throws: ExitCode.failure) { try resolveTargetSessionID(flag: "not-a-uuid") }
        #expect(throws: ExitCode.failure) { try resolveCloseTarget(flag: "not-a-uuid", isSelf: false, flagName: "pane", environmentKey: .paneID) }
    }
}
