// RemoteProjectEndToEndTests.swift

import BattyChannelCore
@testable import BattyCommandsTestSupport
@testable import BattyKit
import Foundation
import Testing
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
@testable import batty

/// A command as an agent types it in a remote terminal, from its arguments through the request's
/// bytes, a download and the save, to what the command prints. Nobody clicks anything.
@MainActor
struct RemoteProjectEndToEndTests {
    @Test func anAgentSavesTheSessionAsASharedProjectWithALook() async throws {
        let command = [
            "project", "create", "--from-session", "--name", "FamilyHelpDesk", "--color", "amber", "--symbol-name", "envelope.fill",
            "--background-set", "Deep Space", "--background-image", "Orbit at Sunrise", "--opacity", "60", "--shared", "--json",
        ]
        let p = try ProgramProjectFixture()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: [])
        // The picture isn't on this Mac, and Batty was relaunched since its sets were loaded.
        p.store.backgroundImages = p.world.newBackgroundImages(for: p.store)

        let sending = ScriptedChannelTransport(.noClient)
        _ = try ChannelDispatch(command, channel: sending)
        try #require(sending.sent.count == 1)
        let answer = try await p.f.answer(after: { try p.f.receive(sending.sent[0].body, from: p.tab, to: p.store) })
        #expect(p.tab.remote?.notice == nil)

        let saved = try #require(p.projects.first)
        #expect(p.projects.count == 1)
        #expect(saved.name == "FamilyHelpDesk" && saved.color == .amber && saved.customSymbolName == "envelope.fill" && saved.isShared)
        #expect(saved.background?.imageOpacity == 0.6 && saved.hosts.count == 1)
        #expect(saved.background?.imagePath.map(FileManager.default.fileExists(atPath:)) == true)
        #expect(p.mine.projectID == saved.id && p.mine.title == "FamilyHelpDesk" && p.mine.sessionColor == .amber)
        #expect(p.other.projectID == nil)

        // The same command again, answered with what Batty sent.
        let answering = ScriptedChannelTransport(
            status: answer.status, field: answer.field, result: answer.result, message: answer.message,
            ignored: answer.ignored, app: answer.app, mac: answer.mac)
        let run = try ChannelDispatch(command, channel: answering)
        #expect(run.exitCode == 0 && run.reports.isEmpty)
        #expect(answering.actions == sending.actions)
        #expect(try run.json == .object([
            "created": .bool(true), "changed": .bool(true), "storedOn": .string("this-mac"), "name": .string("FamilyHelpDesk"),
            "color": .string("amber"), "symbolName": .string("envelope.fill"), "shared": .bool(true),
            "background": .object(["set": .string("Deep Space"), "image": .string("Orbit at Sunrise"), "opacity": .int(60)]),
            "answeredBy": .object(["mac": .string("Test MacBook"), "app": .string(try #require(answer.app))]),
        ]))
    }
}
