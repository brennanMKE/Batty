// RemoteProjectEndToEndTests.swift

import BattyChannelCore
@testable import BattyKit
import Foundation
import Testing
@testable import batty

/// A command as an agent types it in a remote terminal, from its arguments through the request's
/// bytes, the question, a download and the user's Save, to what the command prints.
@MainActor
struct RemoteProjectEndToEndTests {
    typealias Row = RemoteRequestQuestion.Row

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
        try p.f.receive(sending.sent[0].body, from: p.tab, to: p.store)

        #expect(try p.question().rows == [
            Row(label: "Name", before: nil, after: "FamilyHelpDesk"), Row(label: "Color", before: nil, after: "Amber"),
            Row(label: "Symbol", before: nil, after: "envelope.fill"), Row(label: "Sharing", before: nil, after: "Shared"),
            Row(label: "Background", before: nil, after: "Orbit at Sunrise (Deep Space)"), Row(label: "Image Opacity", before: nil, after: "60%"),
        ])
        try await p.review()
        #expect(p.projects.isEmpty && p.f.answers.isEmpty)
        try #require(p.model.save() != nil)

        let saved = try #require(p.projects.first)
        #expect(p.projects.count == 1)
        #expect(saved.name == "FamilyHelpDesk" && saved.color == .amber && saved.customSymbolName == "envelope.fill" && saved.isShared)
        #expect(saved.background?.imageOpacity == 0.6 && saved.remote?.serverName == "cameron" && saved.opensOn == .remote)
        #expect(saved.background?.imagePath.map(FileManager.default.fileExists(atPath:)) == true)
        #expect(p.mine.projectID == saved.id && p.mine.title == "FamilyHelpDesk" && p.mine.sessionColor == .amber)
        #expect(p.other.projectID == nil)

        // The same command again, answered with what Batty sent.
        let answer = try #require(p.f.answers.first)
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
