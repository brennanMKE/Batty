// ServerCommandParsingTests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct ServerCommandParsingTests {
    @Test func restartAcceptsWaitAndTimeout() throws {
        let request = try ServerRestartCommand.parse(["--port", "8090", "--wait", "--timeout", "12"]).request()
        #expect(request.wait == true)
        #expect(request.waitTimeoutSeconds == 12)
        let defaulted = try ServerRestartCommand.parse(["--port", "8090", "--wait"]).request()
        #expect(defaulted.waitTimeoutSeconds == 60)
        let plain = try ServerRestartCommand.parse(["--port", "8090"]).request()
        #expect(plain.wait == nil)
        #expect(plain.waitTimeoutSeconds == nil)
    }

    @Test func serveAcceptsWait() throws {
        let request = try ServerServeCommand.parse(["--wait", "--timeout", "5"]).request(currentDirectory: "/tmp")
        #expect(request.wait == true)
        #expect(request.waitTimeoutSeconds == 5)
        #expect(try ServerServeCommand.parse([]).request(currentDirectory: "/tmp").wait == nil)
    }

    @Test func shareAcceptsWait() throws {
        let request = try ServerShareCommand.parse(["--port", "9000", "--wait"]).request()
        #expect(request.wait == true)
        #expect(request.waitTimeoutSeconds == 60)
        #expect(try ServerShareCommand.parse(["--port", "9000"]).request().wait == nil)
    }

    @Test func timeoutWithoutWaitIsRejected() {
        #expect(throws: (any Error).self) { try ServerRestartCommand.parse(["--port", "8090", "--timeout", "5"]) }
        #expect(throws: (any Error).self) { try ServerServeCommand.parse(["--timeout", "5"]) }
        #expect(throws: (any Error).self) { try ServerShareCommand.parse(["--port", "9000", "--timeout", "5"]) }
        #expect(throws: (any Error).self) { try ServerRestartCommand.parse(["--port", "8090", "--wait", "--timeout", "86401"]) }
    }

    @Test func serverWaitNeedsExactlyOneTarget() {
        #expect(throws: (any Error).self) { try ServerWaitCommand.parse([]) }
        #expect(throws: (any Error).self) { try ServerWaitCommand.parse(["--port", "8090", "--name", "api"]) }
        #expect(throws: (any Error).self) { try ServerWaitCommand.parse([UUID().uuidString, "--port", "8090"]) }
        #expect(throws: (any Error).self) { try ServerWaitCommand.parse(["not-a-uuid"]) }
        #expect(throws: (any Error).self) { try ServerWaitCommand.parse(["--name", "api", "--timeout", "0"]) }
    }

    @Test func serverWaitParsesNamePortAndID() throws {
        let byName = try ServerWaitCommand.parse(["--name", "api", "--timeout", "30"]).request()
        #expect(byName == ServerWaitRequest(name: "api", waitTimeoutSeconds: 30))
        #expect(try ServerWaitCommand.parse(["--port", "8090"]).request() == ServerWaitRequest(port: 8090, waitTimeoutSeconds: 60))
        let id = UUID()
        #expect(try ServerWaitCommand.parse([id.uuidString]).request().serverID == id)
    }

    @Test func listFiltersByNameExactly() {
        let item = { (name: String) in ServerListItem(serverID: UUID(), name: name, port: 1, kind: .terminal, state: .listening, url: "u") }
        let reply = ServerListReply(servers: [item("api"), item("api2"), item("Api"), item("api")])
        #expect(ServerListCommand.filtered(reply, name: "api").servers.map(\.name) == ["api", "api"])
        #expect(ServerListCommand.filtered(reply, name: nil) == reply)
        #expect(ServerListCommand.filtered(reply, name: "web").servers.isEmpty)
    }

    @Test func listAcceptsSelfAndSession() throws {
        let id = UUID().uuidString
        #expect(try ServerListCommand.parse(["--self"]).`self`)
        #expect(try ServerListCommand.parse(["--session", id]).session == id)
        let plain = try ServerListCommand.parse([])
        #expect(plain.session == nil && !plain.`self`)
    }

    @Test func listRefusesSelfWithSession() {
        #expect(throws: (any Error).self) { try ServerListCommand.parse(["--self", "--session", UUID().uuidString]) }
    }

    @Test func listFiltersBySessionID() {
        let a = UUID(), b = UUID()
        let item = { (name: String, session: UUID?) in ServerListItem(serverID: UUID(), name: name, port: 1, kind: .terminal, state: .listening, url: "u", sessionID: session) }
        let reply = ServerListReply(servers: [item("api", a), item("web", b), item("api", b)])
        #expect(ServerListCommand.filtered(reply, name: nil, sessionID: b).servers.map(\.name) == ["web", "api"])
        #expect(ServerListCommand.filtered(reply, name: nil, sessionID: nil) == reply)
        let both = ServerListCommand.filtered(reply, name: "api", sessionID: b).servers
        #expect(both.count == 1 && both[0].sessionID == b)
    }

    @Test func waitNoMatchMessageNamesTheServersListAndTarget() {
        #expect(ServerWaitCommand.noMatchMessage(id: nil, port: 8799, name: nil, timeout: 20) == "no server in Batty's Servers list matched port 8799 after 20 seconds; batty server share adds a server Batty didn't start")
        #expect(ServerWaitCommand.noMatchMessage(id: nil, port: nil, name: "api", timeout: 5) == "no server in Batty's Servers list matched name \"api\" after 5 seconds")
        let id = UUID().uuidString
        #expect(ServerWaitCommand.noMatchMessage(id: id, port: nil, name: nil, timeout: 60) == "no server in Batty's Servers list matched id \(id) after 60 seconds")
    }

    @Test(arguments: [
        (ServerWaitResult.listening as ServerWaitResult?, nil as Int?, Int32(0)),
        (.exited, 2, XPCExitCode.commandFailed),
        (.exited, 0, XPCExitCode.waitIncomplete),
        (.exited, nil, XPCExitCode.waitIncomplete),
        (.stopped, nil, XPCExitCode.waitIncomplete),
        (.timedOut, nil, XPCExitCode.waitIncomplete),
        (nil, nil, XPCExitCode.requestFailed),
    ])
    func waitExitStatusMapping(_ result: ServerWaitResult?, _ exitCode: Int?, _ status: Int32) {
        #expect(ServerWaitCLI.exit(for: result, exitCode: exitCode, timeout: 30, waited: true).status == status)
    }

    private func timedOut(_ facts: ServerPortFacts) -> String? {
        let ending = ServerWaitCLI.exit(for: .timedOut, exitCode: nil, timeout: 15, waited: true, facts: facts)
        #expect(ending.status == XPCExitCode.waitIncomplete)
        return ending.message
    }

    @Test func theTimeoutMessageNamesTheOtherPort() {
        #expect(timedOut(ServerPortFacts(port: 5173, otherPorts: [5174])) == "still starting after 15 seconds; nothing of this server listens on port 5173, but its command listens on 5174; stop it and start it with --port 5174")
    }

    @Test func theTimeoutMessageSaysTheCommandWasNotTyped() {
        #expect(timedOut(ServerPortFacts(port: 5173, isCommandPending: true)) == "still starting after 15 seconds; its terminal's shell isn't ready, so the command hasn't been typed")
    }

    @Test func theTimeoutMessageNamesThePortsHolder() {
        #expect(timedOut(ServerPortFacts(port: 5173, holder: ServerPortHolder(pid: 7, name: "node"))) == "still starting after 15 seconds; port 5173 is held by node (pid 7), which isn't this server")
    }

    @Test func aListenerFromElsewhereIsNoted() {
        #expect(ServerPortFacts(port: 80, pid: 9, state: .listening, source: .other).notes == ["port 80 is held by pid 9, which this server's terminal didn't start (as with Docker)"])
        #expect(ServerPortFacts(port: 80, pid: 9, state: .listening, source: .unknown).notes == ["port 80 is held by pid 9; Batty can't tell whether this server started it"])
        #expect(ServerPortFacts(port: 80, pid: 9, state: .listening, source: .terminal).notes.isEmpty)
        #expect(ServerPortFacts(port: 80, state: .stopped, holder: ServerPortHolder(pid: 9, name: "node")).notes == ["port 80 is still in use by node (pid 9)"])
    }

    @Test func waitMessagesNameTheOutcome() {
        #expect(ServerWaitCLI.exit(for: .exited, exitCode: 1, timeout: 30, waited: true).message == "server exited 1 before listening")
        #expect(ServerWaitCLI.exit(for: .timedOut, exitCode: nil, timeout: 30, waited: true).message == "still starting after 30 seconds; the server keeps running")
        #expect(ServerWaitCLI.exit(for: nil, exitCode: nil, timeout: 30, waited: false) == (0, nil))
    }

    @Test func startWaitResultFallsBackToListeningForAnOlderApp() {
        let exited = ServerReply(serverID: UUID(), url: "u", state: .crashed, exitCode: 2, created: true, waitResult: .exited)
        #expect(ServerWaitCLI.startWaitResult(exited) == .exited)
        let listening = ServerReply(serverID: UUID(), url: "u", state: .listening, created: true)
        #expect(ServerWaitCLI.startWaitResult(listening) == .listening)
        #expect(ServerWaitCLI.exit(for: ServerWaitCLI.startWaitResult(listening), exitCode: nil, timeout: 30, waited: true).status == 0)
        let starting = ServerReply(serverID: UUID(), url: "u", state: .starting, created: true)
        #expect(ServerWaitCLI.startWaitResult(starting) == nil)
        #expect(ServerWaitCLI.exit(for: ServerWaitCLI.startWaitResult(starting), exitCode: nil, timeout: 30, waited: true).status == XPCExitCode.requestFailed)
    }

    @Test func startUsesTheSharedWaitHelp() {
        let help = ServerStartCommand.helpMessage()
        #expect(help.contains("exits 0, 9 or 10"))
        let discussion = ServerStartCommand.configuration.discussion
        #expect(discussion.contains(ServerWaitCLI.discussion))
        #expect(!discussion.contains("(exit 4)"))
    }

    @Test func startRequiresPortAndCommand() {
        #expect(throws: (any Error).self) { try ServerStartCommand.parse(["--", "go", "run", "."]) }
        #expect(throws: (any Error).self) { try ServerStartCommand.parse(["--port", "8083"]) }
        #expect(throws: Never.self) { try ServerStartCommand.parse(["--port", "8083", "--", "go", "run", "."]) }
    }

    @Test func serveDirDefaultsToTheCurrentDirectory() throws {
        let command = try ServerServeCommand.parse([])
        #expect(try command.request(currentDirectory: "/tmp/site").root == "/tmp/site")
    }

    @Test func serveDirIsMadeAbsolute() throws {
        #expect(try ServerServeCommand.parse(["../web"]).request(currentDirectory: "/tmp/site").root == "/tmp/web")
        #expect(try ServerServeCommand.parse(["/abs/dir"]).request(currentDirectory: "/tmp").root == "/abs/dir")
    }

    @Test func servePortOutOfRangeIsRejected() {
        #expect(throws: (any Error).self) { try ServerServeCommand.parse(["--port", "0"]) }
        #expect(throws: (any Error).self) { try ServerServeCommand.parse(["--port", "65536"]) }
        #expect(throws: Never.self) { try ServerServeCommand.parse(["--port", "8000"]) }
    }

    @Test func serveAcceptsOpenAndNoInject() throws {
        let request = try ServerServeCommand.parse(["site", "--open", "--no-inject", "--split", "down"]).request(currentDirectory: "/tmp")
        #expect(request.open == true)
        #expect(request.inject == false)
        #expect(request.split == .down)
        let plain = try ServerServeCommand.parse([]).request(currentDirectory: "/tmp")
        #expect(plain.open == nil)
        #expect(plain.inject == nil)
    }

    @Test func serveAcceptsEngineBuiltinAndPhoton() throws {
        #expect(try ServerServeCommand.parse(["--engine", "builtin"]).request(currentDirectory: "/tmp").engine == .builtin)
        #expect(try ServerServeCommand.parse(["--engine", "photon"]).request(currentDirectory: "/tmp").engine == .photon)
        #expect(try ServerServeCommand.parse([]).request(currentDirectory: "/tmp").engine == nil)
    }

    @Test func serveRejectsUnknownEngine() {
        #expect(throws: (any Error).self) { try ServerServeCommand.parse(["--engine", "nginx"]) }
    }

    @Test func serveSendsTheCallersPATHAsSearchPath() throws {
        let request = try ServerServeCommand.parse([]).request(currentDirectory: "/tmp", environment: ["PATH": "/a/bin:/b/bin"])
        #expect(request.searchPath == "/a/bin:/b/bin")
        #expect(try ServerServeCommand.parse([]).request(currentDirectory: "/tmp", environment: [:]).searchPath == nil)
    }

    @Test func serverPreviewIsAnUnknownSubcommand() {
        #expect(throws: (any Error).self) { try ServerNounCommand.parseAsRoot(["preview", "--port", "8083"]) }
        #expect(!ServerNounCommand.configuration.subcommands.contains { $0.configuration.commandName == "preview" })
    }

    @Test func startRejectsPortOutOfRange() {
        #expect(throws: (any Error).self) { try ServerStartCommand.parse(["--port", "0", "--", "x"]) }
        #expect(throws: (any Error).self) { try ServerStartCommand.parse(["--port", "65536", "--", "x"]) }
    }

    @Test func waitTimeoutOutOfRangeIsRejected() {
        for value in ["inf", "nan", "0", "-1", "86401", "1e300"] {
            #expect(throws: (any Error).self, "start \(value)") { try ServerStartCommand.parse(["--port", "8083", "--wait", "--timeout", value, "--", "x"]) }
        }
        #expect(throws: Never.self) { try ServerStartCommand.parse(["--port", "8083", "--wait", "--timeout", "86400", "--", "x"]) }
    }

    @Test func singleTrailingArgumentIsUsedVerbatim() throws {
        let command = try ServerStartCommand.parse(["--port", "8083", "--", "go run . | tee log"])
        #expect(try command.request(currentDirectory: "/tmp").command == "go run . | tee log")
    }

    @Test func multipleTrailingArgumentsAreQuotedAndJoined() throws {
        let command = try ServerStartCommand.parse(["--port", "8083", "--", "python3", "-m", "http.server", "--directory", "my site"])
        #expect(try command.request(currentDirectory: "/tmp").command == "python3 -m http.server --directory 'my site'")
    }

    @Test func workingDirectoryIsTheAbsoluteCurrentDirectory() throws {
        let command = try ServerStartCommand.parse(["--port", "8083", "--", "x"])
        #expect(try command.request(currentDirectory: "/tmp/site/../web").workingDirectory == "/tmp/web")
    }

    private nonisolated func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ServerCommandParsingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    @Test func cwdResolvesRelativeToTheCurrentDirectory() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("web"), withIntermediateDirectories: true)
        let command = try ServerStartCommand.parse(["--port", "8083", "--cwd", "web", "--", "x"])
        #expect(try command.request(currentDirectory: root.path).workingDirectory == root.appendingPathComponent("web").path)
    }

    @Test func absoluteCwdOverridesTheCurrentDirectory() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let command = try ServerStartCommand.parse(["--port", "8083", "--cwd", root.path, "--", "x"])
        #expect(try command.request(currentDirectory: "/").workingDirectory == root.path)
    }

    @Test func missingCwdIsRefusedBeforeTheRequest() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let command = try ServerStartCommand.parse(["--port", "8083", "--cwd", root.appendingPathComponent("missing").path, "--", "x"])
        #expect(throws: ExitCode.failure) { try command.request(currentDirectory: "/") }
    }

    @Test func startJSONHelpNamesTerminalTabID() {
        let help = ServerStartCommand.helpMessage()
        #expect(help.contains("terminalTabID"))
        #expect(!help.contains(", tabID"))
    }

    @Test func splitAcceptsRightAndDownOnly() throws {
        #expect(try ServerStartCommand.parse(["--port", "1", "--split", "right", "--", "x"]).split == .right)
        #expect(try ServerStartCommand.parse(["--port", "1", "--split", "down", "--", "x"]).split == .down)
        #expect(throws: (any Error).self) { try ServerStartCommand.parse(["--port", "1", "--split", "left", "--", "x"]) }
    }

    @Test func shareRequiresPort() {
        #expect(throws: (any Error).self) { try ServerShareCommand.parse([]) }
        #expect(throws: (any Error).self) { try ServerShareCommand.parse(["--port", "0"]) }
        #expect(throws: Never.self) { try ServerShareCommand.parse(["--port", "9000"]) }
    }

    @Test func shareAcceptsNameSplitAndNoProcessView() throws {
        let request = try ServerShareCommand.parse(["--port", "9000", "--name", "web", "--split", "down", "--no-process-view", "--url", "http://localhost:9000/"]).request()
        #expect(request.port == 9000)
        #expect(request.name == "web")
        #expect(request.split == .down)
        #expect(request.processView == false)
        #expect(request.url == "http://localhost:9000/")
        let plain = try ServerShareCommand.parse(["--port", "9000"]).request()
        #expect(plain.processView == nil)
        #expect(plain.name == nil)
    }

    @Test func attachIsAnUnknownSubcommand() {
        #expect(throws: (any Error).self) { try ServerNounCommand.parseAsRoot(["attach", "--port", "8083"]) }
        #expect(!ServerNounCommand.configuration.subcommands.contains { $0.configuration.commandName == "attach" })
    }

    @Test func startAcceptsNameAndNoProcessView() throws {
        let request = try ServerStartCommand.parse(["--port", "8083", "--name", "api", "--no-process-view", "--", "x"]).request(currentDirectory: "/tmp")
        #expect(request.name == "api")
        #expect(request.processView == false)
        #expect(try ServerStartCommand.parse(["--port", "8083", "--", "x"]).request(currentDirectory: "/tmp").processView == nil)
    }

    @Test func startRejectsStatsUrl() {
        #expect(throws: (any Error).self) { try ServerStartCommand.parse(["--port", "8083", "--stats-url", "http://x/", "--", "x"]) }
    }

    @Test func listAcceptsJson() throws {
        #expect(try ServerListCommand.parse(["--json"]).json)
        #expect(try !ServerListCommand.parse([]).json)
        #expect(throws: (any Error).self) { try ServerListCommand.parse(["--port", "1"]) }
    }

    @Test func listLinesAreTabSeparatedWithTailnetOnlyWhenSet() {
        let a = UUID(), b = UUID(), c = UUID()
        let reply = ServerListReply(servers: [
            ServerListItem(serverID: a, name: "go", port: 8083, kind: .terminal, state: .listening, url: "http://127.0.0.1:8083/"),
            ServerListItem(serverID: b, name: "web", port: 9000, kind: .external, state: .starting, url: "http://127.0.0.1:9000/", tailnetURL: "https://h.ts.net/"),
            ServerListItem(serverID: c, name: "site", port: 52200, kind: .photon, state: .listening, url: "http://127.0.0.1:52200/", engine: .photon),
        ])
        #expect(ServerListCommand.lines(reply) == [
            "\(a.uuidString)\tgo\t8083\tterminal\tlistening\thttp://127.0.0.1:8083/",
            "\(b.uuidString)\tweb\t9000\texternal\tstarting\thttp://127.0.0.1:9000/\thttps://h.ts.net/",
            "\(c.uuidString)\tsite\t52200\tphoton\tlistening\thttp://127.0.0.1:52200/",
        ])
        #expect(ServerListCommand.lines(ServerListReply(servers: [])).isEmpty)
    }

    @Test func unshareAcceptsPortOrID() {
        #expect(throws: Never.self) { try ServerUnshareCommand.parse(["--port", "8083"]) }
        #expect(throws: Never.self) { try ServerUnshareCommand.parse([UUID().uuidString]) }
    }

    @Test func unshareRequiresPortOrID() {
        #expect(throws: (any Error).self) { try ServerUnshareCommand.parse([]) }
        #expect(throws: (any Error).self) { try ServerUnshareCommand.parse(["not-a-uuid"]) }
        #expect(throws: (any Error).self) { try ServerUnshareCommand.parse(["--port", "0"]) }
    }

    @Test func stopAcceptsPortOrPaneID() throws {
        #expect(throws: Never.self) { try ServerStopCommand.parse(["--port", "8083"]) }
        #expect(throws: Never.self) { try ServerStopCommand.parse([UUID().uuidString]) }
        #expect(throws: (any Error).self) { try ServerStopCommand.parse([]) }
        #expect(throws: (any Error).self) { try ServerRestartCommand.parse(["not-a-uuid"]) }
    }

    @Test func stopAcceptsCloseTerminal() throws {
        #expect(try ServerStopCommand.parse(["--port", "8083", "--close-terminal"]).request().closeTerminal == true)
        #expect(try ServerStopCommand.parse(["--port", "8083"]).request().closeTerminal == nil)
    }

    @Test func serveAcceptsNoProcessView() throws {
        #expect(try ServerServeCommand.parse(["--no-process-view"]).request(currentDirectory: "/tmp").processView == false)
        #expect(try ServerServeCommand.parse([]).request(currentDirectory: "/tmp").processView == nil)
    }

    @Test func tailnetAcceptsPortOrID() throws {
        let byPort = try ServerTailnetCommand.parse(["--port", "3000"])
        #expect(try byPort.request().port == 3000)
        #expect(try byPort.request().off == nil)
        let id = UUID()
        #expect(try ServerTailnetCommand.parse([id.uuidString]).request().serverID == id)
    }

    @Test func tailnetAcceptsOff() throws {
        #expect(try ServerTailnetCommand.parse(["--port", "3000", "--off"]).request().off == true)
    }

    @Test func tailnetRequiresPortOrID() {
        #expect(throws: (any Error).self) { try ServerTailnetCommand.parse([]) }
        #expect(throws: (any Error).self) { try ServerTailnetCommand.parse(["--port", "0"]) }
    }

    @Test func shareAcceptsTailnet() throws {
        #expect(try ServerShareCommand.parse(["--port", "3000", "--tailnet"]).request().tailnet == true)
        #expect(try ServerShareCommand.parse(["--port", "3000"]).request().tailnet == nil)
    }

    @Test func aBareTildeToServeIsTheHomeFolder() throws {
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        #expect(try ServerServeCommand.parse(["~"]).request(currentDirectory: "/work", environment: [:]).root == home)
        #expect(try ServerServeCommand.parse(["~/x"]).request(currentDirectory: "/work", environment: [:]).root == home + "/x")
    }
}
