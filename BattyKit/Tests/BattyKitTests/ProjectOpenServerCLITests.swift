// ProjectOpenServerCLITests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

/// `batty project open --server` (#0930).
extension ProjectRemoteCLITests {
    private func reply(server: String? = nil, created: Bool = true) -> ProjectOpenReply {
        ProjectOpenReply(status: .opened, name: "Batty", sessionID: UUID(), paneID: UUID(), created: created, server: server)
    }

    @Test func projectOpenParsesServer() throws {
        let command = try ProjectOpenCommand.parse(["Batty", "--server", "gordon"])
        #expect(command.server == "gordon")
        #expect(try ProjectOpenCommand.parse(["Batty"]).server == nil)
    }

    @Test(arguments: ["", "   "])
    func projectOpenRejectsAnEmptyServer(server: String) {
        #expect(throws: (any Error).self) { try ProjectOpenCommand.parse(["Batty", "--server", server]) }
    }

    @Test func projectOpenServerRefusedWithoutRemoteCLI() {
        #expect(ProjectOpenCommand.serverRefusal(server: "gordon", flags: Self.off) == "--server isn't available in this build")
        #expect(ProjectOpenCommand.serverRefusal(server: "gordon", flags: Self.on) == nil)
        #expect(ProjectOpenCommand.serverRefusal(server: nil, flags: Self.off) == nil)
        #expect(!ProjectOpenCommand.helpMessage().contains("--server"), "hidden where batty remote isn't listed")
    }

    @Test func projectOpenIgnoredServerByAnOlderAppIsAnError() {
        #expect(ProjectOpenCommand.ignoredServerError(server: "gordon", reply: reply())
            == "this Batty ignored --server and opened the Project on this Mac; update Batty")
        #expect(ProjectOpenCommand.ignoredServerError(server: "gordon", reply: reply(server: "gordon")) == nil)
        #expect(ProjectOpenCommand.ignoredServerError(server: nil, reply: reply()) == nil)
    }

    @Test func projectOpenSentenceNamesTheServer() {
        #expect(ProjectOpenCommand.sentence(for: reply(server: "gordon")) == "Opened Session \"Batty\" on gordon")
        #expect(ProjectOpenCommand.sentence(for: reply(server: "gordon", created: false)) == "Focused Session \"Batty\" on gordon")
        #expect(ProjectOpenCommand.sentence(for: reply()) == "Opened Session \"Batty\"")
    }

    @Test func projectOpenJSONOmitsServerWhenAbsent() throws {
        let plain = String(decoding: try JSONEncoder().encode(ProjectOpenCommand.OpenedJSON(reply())), as: UTF8.self)
        #expect(!plain.contains("server"))
        let remote = String(decoding: try JSONEncoder().encode(ProjectOpenCommand.OpenedJSON(reply(server: "gordon"))), as: UTF8.self)
        #expect(remote.contains("\"server\":\"gordon\""))
        let request = String(decoding: try JSONEncoder().encode(ProjectOpenRequest(name: "Batty")), as: UTF8.self)
        #expect(!request.contains("server"), "a plain open's request is unchanged")
    }

    @Test func projectOpenSchemaListsServerOnlyWithRemoteCLI() {
        #expect(ProjectOpenCommand.capabilitiesInputSchema(flags: Self.off).properties["server"] == nil)
        #expect(ProjectOpenCommand.capabilitiesInputSchema(flags: Self.on).properties["server"]?.names == ["--server"])
    }

    @Test func projectOpenReplyWithoutServerDecodes() throws {
        let older = Data(#"{"status":"opened","name":"A","created":true}"#.utf8)
        let decoded = try JSONDecoder().decode(ProjectOpenReply.self, from: older)
        #expect(decoded.server == nil)
        let request = try JSONDecoder().decode(ProjectOpenRequest.self, from: Data(#"{"name":"A","openNew":false}"#.utf8))
        #expect(request.server == nil)
    }
}
