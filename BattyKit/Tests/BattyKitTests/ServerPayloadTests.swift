// ServerPayloadTests.swift

import BattyXPCCore
import Foundation
import Testing

private nonisolated func roundTripOffActor<T: Codable & Sendable>(_ value: T) throws -> T {
    try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(value))
}

struct ServerPayloadTests {
    @Test func requestsRoundTripOffTheMainActor() throws {
        let start = ServerStartRequest(paneID: UUID(), port: 8083, command: "go run .", workingDirectory: "/tmp/site", url: "http://localhost:8083/app", name: "site", split: .down, processView: false, wait: true, waitTimeoutSeconds: 30)
        #expect(try roundTripOffActor(start) == start)
        let share = ServerShareRequest(paneID: UUID(), port: 9000, url: "http://localhost:9000/", name: "web", split: .right, processView: false)
        #expect(try roundTripOffActor(share) == share)
        let control = ServerControlRequest(paneID: UUID(), port: 8083)
        #expect(try roundTripOffActor(control) == control)
        let reply = ServerReply(serverID: UUID(), terminalPaneID: UUID(), terminalTabID: UUID(), url: "http://localhost:8083/", pid: 42, state: .listening, exitCode: nil, created: true, name: "go", kind: .terminal, processPaneID: UUID())
        #expect(try roundTripOffActor(reply) == reply)
    }

    @Test func serverReplyEncodesTerminalTabIDNotTabID() throws {
        let tab = UUID()
        let reply = ServerReply(serverID: UUID(), terminalPaneID: UUID(), terminalTabID: tab, url: "u", state: .listening, created: true)
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any])
        #expect(object["terminalTabID"] as? String == tab.uuidString)
        #expect(object["tabID"] == nil)
    }

    @Test func theNewKeysAreAbsentWhenUnset() throws {
        let reply = ServerReply(serverID: UUID(), url: "u", state: .listening, created: true)
        let item = ServerListItem(serverID: UUID(), name: "go", port: 1, kind: .terminal, state: .starting, url: "u")
        for data in [try JSONEncoder().encode(reply), try JSONEncoder().encode(item)] {
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(object.keys.filter { ["listenerSource", "portHolder", "otherPorts", "commandPending"].contains($0) }.isEmpty)
        }
    }

    @Test func aReplyWithoutTheNewKeysDecodes() throws {
        let old = #"{"serverID":"00000000-0000-0000-0000-000000000001","url":"u","state":"listening","created":true}"#
        let reply = try JSONDecoder().decode(ServerReply.self, from: Data(old.utf8))
        #expect(reply.listenerSource == nil && reply.portHolder == nil && reply.otherPorts == nil && reply.commandPending == nil)
    }

    @Test func theNewKeysRoundTrip() throws {
        var reply = ServerReply(serverID: UUID(), url: "u", state: .listening, created: true)
        reply.listenerSource = .other
        reply.portHolder = ServerPortHolder(pid: 4121, name: "node")
        reply.otherPorts = [5174]
        reply.commandPending = true
        #expect(try roundTripOffActor(reply) == reply)
    }

    @Test func listReplyRoundTrips() throws {
        let reply = ServerListReply(servers: [
            ServerListItem(serverID: UUID(), name: "go", port: 8083, kind: .terminal, state: .listening, url: "http://127.0.0.1:8083/", pid: 42, terminalPaneID: UUID(), terminalTabID: UUID(), processPaneID: UUID()),
            ServerListItem(serverID: UUID(), name: "Port 9000", port: 9000, kind: .external, state: .starting, url: "http://127.0.0.1:9000/", tailnetURL: "https://host.tailnet.ts.net:9000/"),
            ServerListItem(serverID: UUID(), name: "site", port: 8000, kind: .static, state: .listening, url: "http://127.0.0.1:8000/"),
        ])
        #expect(try roundTripOffActor(reply) == reply)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any]
        let kinds = (object?["servers"] as? [[String: Any]])?.compactMap { $0["kind"] as? String }
        #expect(kinds == ["terminal", "external", "static"])
        let first = (object?["servers"] as? [[String: Any]])?.first
        #expect(first?["terminalTabID"] as? String == reply.servers[0].terminalTabID?.uuidString)
    }

    @Test func replyWithoutNewFieldsDecodes() throws {
        let reply = try JSONDecoder().decode(ServerReply.self, from: Data(#"{"serverID":"6F9619FF-8B86-D011-B42D-00C04FC964FF","url":"u","state":"listening","created":true,"terminalPaneID":"6F9619FF-8B86-D011-B42D-00C04FC964FF"}"#.utf8))
        #expect(reply.name == nil)
        #expect(reply.kind == nil)
        #expect(reply.processPaneID == nil)
        #expect(reply.tailnetURL == nil)
        #expect(reply.tailnetError == nil)
        #expect(reply.port == nil)
        #expect(reply.command == nil)
        #expect(reply.cwd == nil)
        #expect(reply.signal == nil)
    }

    @Test func serverReplyEncodesPortCommandCwdAndSignalWhenSet() throws {
        let reply = ServerReply(serverID: UUID(), url: "u", state: .stopped, exitCode: 130, created: false, port: 8090, command: "go run .", cwd: "/tmp", signal: .sigint)
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any])
        #expect(object["port"] as? Int == 8090)
        #expect(object["command"] as? String == "go run .")
        #expect(object["cwd"] as? String == "/tmp")
        #expect(object["signal"] as? String == "SIGINT")
        #expect(try roundTripOffActor(reply) == reply)
    }

    @Test func serverReplyOmitsNewFieldsWhenNil() throws {
        let reply = ServerReply(serverID: UUID(), url: "u", state: .listening, created: true)
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any])
        for key in ["port", "command", "cwd", "signal"] { #expect(object[key] == nil) }
    }

    @Test func serverStopSignalMapsSignalNumbers() {
        #expect(ServerStopSignal(signalNumber: SIGINT) == .sigint)
        #expect(ServerStopSignal(signalNumber: SIGTERM) == .sigterm)
        #expect(ServerStopSignal(signalNumber: SIGKILL) == .sigkill)
        #expect(ServerStopSignal(signalNumber: SIGHUP) == nil)
    }

    @Test func tailnetRequestRoundTrips() throws {
        let request = ServerTailnetRequest(paneID: UUID(), serverID: UUID(), port: 3000, off: true)
        #expect(try roundTripOffActor(request) == request)
        let share = ServerShareRequest(port: 3000, tailnet: true)
        #expect(try roundTripOffActor(share) == share)
        let reply = ServerReply(serverID: UUID(), url: "http://127.0.0.1:3000/", state: .listening, created: false, tailnetURL: "https://h.t.ts.net:3000/", tailnetError: "e")
        #expect(try roundTripOffActor(reply) == reply)
    }

    @Test func serveRequestRoundTrips() throws {
        let serve = ServerServeRequest(paneID: UUID(), root: "/tmp/site", port: 8000, open: true, inject: false, split: .down)
        #expect(try roundTripOffActor(serve) == serve)
        let reply = ServerReply(serverID: UUID(), url: "http://127.0.0.1:8000/", state: .listening, created: true, root: "/tmp/site")
        #expect(try roundTripOffActor(reply) == reply)
    }

    @Test func replyWithoutRootDecodes() throws {
        let reply = try JSONDecoder().decode(ServerReply.self, from: Data(#"{"serverID":"6F9619FF-8B86-D011-B42D-00C04FC964FF","url":"u","state":"listening","created":false}"#.utf8))
        #expect(reply.root == nil)
        let serve = try JSONDecoder().decode(ServerServeRequest.self, from: Data(#"{"root":"/x"}"#.utf8))
        #expect(serve.port == nil)
        #expect(serve.inject == nil)
        #expect(serve.engine == nil)
        #expect(serve.searchPath == nil)
    }

    @Test func serveEngineAndSearchPathRoundTrip() throws {
        let serve = ServerServeRequest(root: "/tmp/site", engine: .photon, searchPath: "/usr/bin:/bin")
        #expect(try roundTripOffActor(serve) == serve)
        let reply = ServerReply(serverID: UUID(), url: "http://127.0.0.1:8000/", state: .listening, created: true, kind: .photon, engine: .photon)
        #expect(try roundTripOffActor(reply) == reply)
        let item = ServerListItem(serverID: UUID(), name: "site", port: 8000, kind: .photon, state: .listening, url: "u", engine: .builtin)
        #expect(try roundTripOffActor(item) == item)
        #expect(String(decoding: try JSONEncoder().encode(ServerKind.photon), as: UTF8.self) == #""photon""#)
    }

    @Test func replyEncodesServerIDNotPaneID() throws {
        let reply = ServerReply(serverID: UUID(), url: "http://127.0.0.1:8000/", state: .listening, created: true)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any]
        #expect(object?["serverID"] as? String == reply.serverID.uuidString)
        #expect(object?["paneID"] == nil)
    }

    @Test func controlRequestRoundTripsServerID() throws {
        let control = ServerControlRequest(serverID: UUID())
        #expect(try roundTripOffActor(control) == control)
    }

    @Test func controlRequestRoundTripsCloseTerminal() throws {
        let control = ServerControlRequest(port: 8083, closeTerminal: true)
        #expect(try roundTripOffActor(control).closeTerminal == true)
    }

    @Test func serveRequestRoundTripsProcessView() throws {
        let serve = ServerServeRequest(root: "/tmp/site", processView: false)
        #expect(try roundTripOffActor(serve).processView == false)
    }

    @Test func replyRoundTripsClosedIDsAndPending() throws {
        let reply = ServerReply(serverID: UUID(), url: "http://127.0.0.1:1/", state: .stopped, created: false, processPanePending: true, closedPaneIDs: [UUID(), UUID()], closedTabIDs: [UUID()])
        #expect(try roundTripOffActor(reply) == reply)
    }

    @Test func absentOptionalKeysDecodeAsNil() throws {
        let start = try JSONDecoder().decode(ServerStartRequest.self, from: Data(#"{"port":1,"command":"x","workingDirectory":"/"}"#.utf8))
        #expect(start.paneID == nil)
        #expect(start.split == nil)
        #expect(start.wait == nil)
        #expect(start.name == nil)
        #expect(start.processView == nil)
        let share = try JSONDecoder().decode(ServerShareRequest.self, from: Data(#"{"port":1}"#.utf8))
        #expect(share.paneID == nil)
        #expect(share.name == nil)
        #expect(share.processView == nil)
        let control = try JSONDecoder().decode(ServerControlRequest.self, from: Data(#"{"port":1}"#.utf8))
        #expect(control.closeTerminal == nil)
        let serve = try JSONDecoder().decode(ServerServeRequest.self, from: Data(#"{"root":"/"}"#.utf8))
        #expect(serve.processView == nil)
        let reply = try JSONDecoder().decode(ServerReply.self, from: Data(#"{"serverID":"\#(UUID().uuidString)","url":"u","state":"stopped","created":false}"#.utf8))
        #expect(reply.processPanePending == nil)
        #expect(reply.closedPaneIDs == nil)
        #expect(reply.closedTabIDs == nil)
        #expect(reply.waitResult == nil)
        #expect(share.wait == nil)
        #expect(share.waitTimeoutSeconds == nil)
        #expect(control.wait == nil)
        #expect(serve.wait == nil)
        let item = try JSONDecoder().decode(ServerListItem.self, from: Data(#"{"serverID":"\#(UUID().uuidString)","name":"go","port":1,"kind":"terminal","state":"starting","url":"u"}"#.utf8))
        #expect(item.sessionID == nil)
        #expect(item.command == nil)
        #expect(item.cwd == nil)
        #expect(item.root == nil)
        #expect(item.startedAt == nil)
        let state = try JSONDecoder().decode(PaneStateReply.self, from: Data(#"{"sessionID":"\#(UUID().uuidString)","paneID":"\#(UUID().uuidString)","tabID":"\#(UUID().uuidString)","state":"none"}"#.utf8))
        #expect(state.server == nil)
    }

    @Test func waitRequestFieldsRoundTrip() throws {
        let share = ServerShareRequest(port: 9000, wait: true, waitTimeoutSeconds: 12)
        #expect(try roundTripOffActor(share) == share)
        let serve = ServerServeRequest(root: "/tmp/site", wait: true, waitTimeoutSeconds: 5)
        #expect(try roundTripOffActor(serve) == serve)
        let control = ServerControlRequest(port: 8083, wait: true, waitTimeoutSeconds: 7)
        #expect(try roundTripOffActor(control) == control)
    }

    @Test(arguments: ServerWaitResult.allCases)
    func replyRoundTripsWaitResult(_ result: ServerWaitResult) throws {
        let reply = ServerReply(serverID: UUID(), url: "u", state: .starting, created: false, waitResult: result)
        #expect(try roundTripOffActor(reply).waitResult == result)
    }

    @Test func listItemRoundTripsNewFields() throws {
        let item = ServerListItem(serverID: UUID(), name: "api", port: 8090, kind: .terminal, state: .listening, url: "u", sessionID: UUID(), command: "go run .", cwd: "/tmp/project", root: "/tmp/site", startedAt: "2027-01-15T08:00:00Z")
        #expect(try roundTripOffActor(item) == item)
    }

    @Test func serverWaitRequestAndReplyRoundTrip() throws {
        let request = ServerWaitRequest(paneID: UUID(), serverID: UUID(), port: 8090, name: "api", waitTimeoutSeconds: 30)
        #expect(try roundTripOffActor(request) == request)
        let item = ServerListItem(serverID: UUID(), name: "api", port: 8090, kind: .terminal, state: .crashed, url: "u")
        let reply = ServerWaitReply(waitResult: .exited, server: item, exitCode: 2)
        #expect(try roundTripOffActor(reply) == reply)
        let empty = ServerWaitReply(waitResult: .timedOut)
        #expect(try roundTripOffActor(empty) == empty)
    }

    @Test func paneStateReplyRoundTripsServer() throws {
        let item = ServerListItem(serverID: UUID(), name: "api", port: 8090, kind: .terminal, state: .listening, url: "u", pid: 42)
        let reply = PaneStateReply(sessionID: UUID(), paneID: UUID(), tabID: UUID(), state: .none, server: item)
        #expect(try roundTripOffActor(reply) == reply)
    }

    @Test func serverReplyRoundTripsRemovedBellCounts() throws {
        let reply = ServerReply(serverID: UUID(), url: "u", state: .stopped, created: false, closedTabIDs: [UUID()], removedBellCount: 2, removedUnreadBellCount: 1)
        #expect(try roundTripOffActor(reply) == reply)
        let raw = try #require(JSONSerialization.jsonObject(with: try JSONEncoder().encode(ServerReply(serverID: UUID(), url: "u", state: .stopped, created: false))) as? [String: Any])
        #expect(raw["removedBellCount"] == nil)
    }
}
