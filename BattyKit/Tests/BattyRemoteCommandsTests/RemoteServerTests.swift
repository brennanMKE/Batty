// RemoteServerTests.swift

import BattyChannelCore
import BattyCLICore
@testable import BattyCommandsTestSupport
@testable import BattyServe
import BattyXPCCore
import Foundation
import Testing
@testable import batty

/// `batty server …` in a remote terminal, over a fake Belfry, fake ports and a fake Tailscale.
nonisolated enum RemoteServerFixture {
    static let id = RemotePaneFixture.id.uuidString
    static let page = "https://mini.tail1234.ts.net:3000/"

    static func terminal(
        _ state: BelfryTerminal.State = .running, port: UInt16 = 3000, kind: ServerKind = .terminal, dnsName: String? = nil, name: String = "npm",
        controlled: Bool = true, parent: String? = RemotePaneFixture.asking, id: UUID = RemotePaneFixture.id, folder: String = "/usr"
    ) -> BelfryTerminal {
        BelfryTerminal(
            id: id.uuidString, command: "npm run dev", workingDirectory: folder,
            labels: [ChannelPane.label: "command", RemoteServerLabel.key: RemoteServerLabel(kind: kind, port: port, dnsName: dnsName, name: name).text],
            parent: parent, state: state, wasControlled: controlled)
    }
}

nonisolated private extension ChannelJSON {
    subscript(key: String) -> ChannelJSON? {
        if case .object(let fields) = self { fields[key] } else { nil }
    }

    var string: String? {
        if case .string(let text) = self { text } else { nil }
    }
}

struct RemoteServerStartTests {
    private static let start = ["--port", "3000", "--", "npm", "run", "dev"]

    private func run(_ arguments: [String], channel: ScriptedChannelTransport = RemotePaneFixture.shown(),
                     _ change: (RemotePaneFixture) -> Void = { _ in }) throws -> RemotePaneFixture {
        let fixture = RemotePaneFixture(channel: channel)
        change(fixture)
        return try fixture.run(["server"] + arguments)
    }

    private func sent(_ fixture: RemotePaneFixture) throws -> ServerRun {
        let arguments = try #require(fixture.belfry.created).arguments
        let json = try #require(arguments.first { $0.hasPrefix("--server=") })
        return try #require(ServerRun.parse(String(json.dropFirst("--server=".count))))
    }

    @Test func startsBesideTheTerminalWithoutBattyHere() throws {
        let f = try run(["start", "--split", "down"] + Self.start)
        #expect(f.exitCode == 0 && f.output == [RemoteServerFixture.id])
        let create = try #require(f.belfry.created)
        #expect(create.arguments.prefix(3) == ["/opt/batty", "pane-gate", "--command=npm run dev"])
        #expect(create.workingDirectory == "/usr" && create.displayName == "npm run dev" && create.asParent)
        #expect(try sent(f) == ServerRun(kind: .terminal, port: 3000, command: "npm run dev"))
        guard case .terminalShow(let show)? = f.channel.actions.first else { throw CancellationError() }
        #expect(show.placement == .down && show.mode == .control)
    }

    @Test func plainStartSharesNothing() throws {
        let f = try run(["start", "--json"] + Self.start)
        #expect(try sent(f).share == nil)
        #expect(f.servers.ran.isEmpty && f.servers.requested.isEmpty)
        #expect(!f.belfry.calls.contains { if case .open = $0 { true } else { false } })
        #expect(f.belfry.created?.labels[RemoteServerLabel.key] == "kind=terminal;port=3000;name=npm")
    }

    @Test func theReplyDoesntOfferLocalhostToTheUser() throws {
        let reply = try run(["start", "--json"] + Self.start).json
        #expect(reply["serverID"] == .string(RemoteServerFixture.id) && reply["terminalPaneID"] == .string(RemoteServerFixture.id))
        #expect(reply["serverURL"] == .string("http://127.0.0.1:3000/"))
        #expect(reply["pageURL"] == .null && reply["opened"] == .bool(false) && reply["url"] == nil)
        #expect(reply["state"] == .string("starting"))
        #expect(reply["message"]?.string?.contains("--open") == true)
    }

    @Test func aPortInUseIsRefusedBeforeAnythingIsMade() throws {
        let f = try run(["start"] + Self.start) { $0.servers.answering = [3000] }
        #expect(f.exitCode == XPCExitCode.requestFailed && f.belfry.created == nil)
        #expect(f.reports == ["batty: port 3000 is in use on cameron"])
        // Also one of ours that doesn't answer yet.
        let ours = try run(["start"] + Self.start) { $0.belfry.set { $0.terminals = [.success([RemoteServerFixture.terminal()])] } }
        #expect(ours.belfry.created == nil && ours.reports.first?.contains("by server \(RemoteServerFixture.id) (npm)") == true)
        let ended = try run(["start"] + Self.start) { $0.belfry.set { $0.terminals = [.success([RemoteServerFixture.terminal(.exited(0))])] } }
        #expect(ended.belfry.created != nil)
    }

    @Test func aRefusedPaneEndsTheTerminal() throws {
        let f = try run(["start"] + Self.start, channel: RemotePaneFixture.notShown("no room"))
        #expect(f.exitCode == XPCExitCode.requestFailed && f.output.isEmpty)
        #expect(f.belfry.ended == [RemoteServerFixture.id])
    }

    @Test func serveServesTheRealFolder() throws {
        let folder = TestTemporaryDirectory.directory("serve")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = try #require(StaticFilePathResolver.realPath(folder.path))
        let f = try run(["serve", folder.path])
        #expect(try sent(f) == ServerRun(kind: .static, port: 49_200, root: root))
        #expect(f.belfry.created?.workingDirectory.flatMap(StaticFilePathResolver.realPath) == root)
        #expect(try !sent(run(["serve", folder.path, "--no-inject", "--port", "4000"])).reloads)

        #expect(try sent(run(["serve", folder.path, "--engine", "builtin"])).kind == .static)
        let photon = try run(["serve", folder.path, "--engine", "photon"])
        #expect(photon.belfry.created == nil && photon.reports.first?.contains("`--engine photon` can't be used") == true)
        #expect(try run(["serve", "/nonexistent"]).belfry.created == nil)
    }

    @Test func theSameFolderReusesItsServer() throws {
        func serve(_ arguments: [String], dnsName: String? = nil, state: BelfryTerminal.State = .running) throws -> RemotePaneFixture {
            try run(["serve", "/usr", "--json"] + arguments) {
                $0.servers.answering = [3000]
                $0.belfry.set { $0.terminals = [.success([RemoteServerFixture.terminal(state, kind: .static, dnsName: dnsName, parent: "another")])] }
                $0.servers.serveStatus = [FakeServerTools.sharing(3000)]
            }
        }
        let again = try serve([])
        #expect(again.belfry.created == nil && again.exitCode == 0)
        #expect(try again.json["reused"] == .bool(true) && again.json["state"] == .string("listening"))
        #expect(try serve(["--open"]).belfry.created != nil, "it isn't shared")
        #expect(try serve(["--open"], dnsName: FakeServerTools.dnsName).json["opened"] == .bool(true))
        #expect(try serve(["--port", "4000"]).belfry.created != nil)
        #expect(try serve([], state: .exited(0)).belfry.created != nil)
    }

    @Test func waitGivesTheLocalExitCodes() throws {
        func wait(_ terminal: BelfryTerminal, answering: Set<UInt16> = []) throws -> RemotePaneFixture {
            let fixture = RemotePaneFixture()
            fixture.belfry.set { $0.terminals = [.success([]), .success([]), .success([terminal])] }
            fixture.onPause = { fixture.servers.answering = answering }
            return try fixture.run(["server", "start", "--wait", "--timeout", "10", "--json"] + Self.start)
        }
        let listening = try wait(RemoteServerFixture.terminal(), answering: [3000])
        #expect(try listening.exitCode == 0 && listening.json["waitResult"] == .string("listening"))
        let failed = try wait(RemoteServerFixture.terminal(.exited(2)))
        #expect(try failed.exitCode == XPCExitCode.commandFailed && failed.json["exitCode"] == .int(2) && failed.json["state"] == .string("crashed"))
        let slow = try wait(RemoteServerFixture.terminal())
        #expect(try slow.exitCode == XPCExitCode.waitIncomplete && slow.json["waitResult"] == .string("timedOut"))
        // Before the user can type there nothing runs, so whatever answers isn't this server.
        #expect(try wait(RemoteServerFixture.terminal(controlled: false), answering: [3000]).exitCode == XPCExitCode.waitIncomplete)
    }

    @Test func anInterruptedWaitLeavesTheServer() throws {
        let f = RemotePaneFixture()
        f.belfry.set { $0.terminals = [.success([]), .success([]), .success([RemoteServerFixture.terminal()])] }
        f.onPause = { [unowned f] in
            f.interrupt.withLock { $0 }?(130)
            f.servers.answering = [3000]
        }
        try f.run(["server", "start", "--wait"] + Self.start)
        #expect(f.exits.withLock { $0 } == [130] && f.belfry.ended.isEmpty)
    }

    @Test func whatMakesNoSenseThereIsRefusedByName() throws {
        for (arguments, name) in [(["start", "--url", "http://x/"] + Self.start, "--url"), (["list", "--self"], "--self"),
                                  (["list", "--session", UUID().uuidString], "--session")] {
            let f = try run(arguments)
            #expect(f.exitCode != 0 && f.belfry.calls.isEmpty && f.reports.first?.contains("`\(name)`") == true)
        }
        #expect(try run(["start", "--no-process-view"] + Self.start).exitCode == 0)
        #expect(try run(["start", "--port", "3000", "--", "a\nb"]).belfry.created == nil)
    }

    @Test func theLabelHasPortKindAndName() throws {
        let label = RemoteServerLabel(kind: .static, port: 8080, dnsName: "a.b.ts.net", name: "x;port=1;name=y")
        #expect(RemoteServerLabel(label.text) == label)
        let long = RemoteServerLabel(kind: .terminal, port: 65_535, dnsName: String(repeating: "d", count: 100), name: String(repeating: "é", count: 300)).text
        #expect(long.utf8.count <= 256 && RemoteServerLabel(long)?.port == 65_535)
        for bad in ["", "port=1;name=x", "kind=static;name=x", "kind=static;port=0;name=x", "kind=odd;port=1;name=x", "kind=static;port=99999;name=x"] {
            #expect(RemoteServerLabel(bad) == nil, "\(bad)")
        }
    }
}

struct RemoteServerOpenTests {
    private func start(_ flags: [String], _ change: (RemotePaneFixture) -> Void = { _ in }) throws -> RemotePaneFixture {
        let fixture = RemotePaneFixture()
        fixture.belfry.set { $0.terminals = [.success([]), .success([]), .success([RemoteServerFixture.terminal()])] }
        fixture.onPause = { fixture.servers.answering = [3000] }
        fixture.servers.serveStatus = ["{}", "{}", FakeServerTools.sharing(3000)]
        change(fixture)
        return try fixture.run(["server", "start"] + flags + ["--port", "3000", "--", "npm run dev"])
    }

    private func opens(_ fixture: RemotePaneFixture) -> [String] {
        fixture.belfry.calls.compactMap { if case .open(let url, from: RemotePaneFixture.asking) = $0 { url } else { nil } }
    }

    @Test func openSharesAndOpensThePage() throws {
        let f = try start(["--open", "--json"])
        #expect(f.exitCode == 0)
        #expect(opens(f) == ["http://127.0.0.1:3000/"])
        #expect(try f.json["opened"] == .bool(true) && f.json["pageURL"] == .string(RemoteServerFixture.page) && f.json["tailnetURL"] == .string(RemoteServerFixture.page))
        #expect(f.belfry.created?.arguments.last?.contains(#""share":{"dnsName":"mini.tail1234.ts.net","tailscale":"/fake/tailscale"}"#) == true)
        // This process never shares; it only looks.
        #expect(Set(f.servers.ran) == [TailscaleArgs.status, TailscaleArgs.serveStatus])
    }

    @Test func theCertificateIsAskedForBeforeTheLink() throws {
        let fixture = RemotePaneFixture()
        fixture.belfry.set { $0.terminals = [.success([]), .success([RemoteServerFixture.terminal()])] }
        fixture.onPause = { fixture.servers.answering = [3000] }
        fixture.servers.serveStatus = ["{}", FakeServerTools.sharing(3000)]
        var tools = fixture.servers.tools
        var opensThen: [Int] = []
        tools.tailnet.requestPage = { url in
            #expect(url.absoluteString == RemoteServerFixture.page)
            opensThen.append(self.opens(fixture).count)
            return true
        }
        fixture.serverTools = tools
        try fixture.run(["server", "start", "--open", "--port", "3000", "--", "npm run dev"])
        #expect(opensThen == [0] && opens(fixture).count == 1)
    }

    @Test func openIsSentOnlyWhenAsked() throws {
        #expect(try opens(start([])).isEmpty)
        #expect(try opens(start(["--wait"])).isEmpty)
        let shared = try start(["--tailnet"])
        #expect(opens(shared).isEmpty && shared.output == [RemoteServerFixture.id, RemoteServerFixture.page])
    }

    @Test(arguments: [("declined", "declined it"), ("noClient", "no Batty controls"), ("unsupported", "Batty/1.6.4 can't open links"),
                      ("noAnswer", "didn't say"), ("somethingNew", "declined it")])
    func eachAnswerIsSaidAndTheServerRuns(answer: String, text: String) throws {
        let f = try start(["--open", "--json"]) { $0.belfry.set { $0.open = .success(BelfryOpened(answer: answer, client: "Batty/1.6.4")) } }
        #expect(try f.exitCode == 0 && f.json["opened"] == .bool(false))
        #expect(try f.json["message"]?.string?.contains(text) == true)
        #expect(try f.json["pageURL"] == .string(RemoteServerFixture.page))
    }

    @Test func aLimitIsSaid() throws {
        let f = try start(["--open"]) { $0.belfry.set { $0.open = .failure(.refused(status: 429, code: nil, limit: nil, retryAfterSeconds: 20)) } }
        #expect(f.exitCode == 0 && f.reports.last?.contains("try again in 20 s") == true)
    }

    @Test func noTailscaleStillServes() throws {
        for (change, text) in [
            ({ $0.servers.tailscale = nil }, "isn't installed"),
            ({ $0.servers.status = #"{"BackendState":"Stopped"}"# }, "isn't running"),
            ({ $0.servers.status = #"{"BackendState":"Running","Self":{"DNSName":"mini.tail1234.ts.net."}}"# }, "HTTPS certificates"),
        ] as [((RemotePaneFixture) -> Void, String)] {
            let f = try start(["--open", "--json"], change)
            #expect(f.exitCode == 0 && f.belfry.created != nil && opens(f).isEmpty)
            #expect(f.belfry.created?.arguments.last?.contains("share") == false)
            #expect(try f.json["opened"] == .bool(false) && f.json["pageURL"] == .null && f.json["state"] == .string("listening"))
            #expect(try f.json["message"]?.string?.contains(text) == true)
        }
    }

    @Test(arguments: [
        TailscaleServeConfig.json(mappings: [3000: "http://127.0.0.1:9999"], dnsName: FakeServerTools.dnsName),
        TailscaleServeConfig.json(mappings: [3000: "http://127.0.0.1:3000"], dnsName: FakeServerTools.dnsName),
        FakeServerTools.sharing(3000),
        // No mapping, but the next one on this port would be on the internet.
        #"{"AllowFunnel":{"mini.tail1234.ts.net:3000":true}}"#,
    ])
    func aForeignMappingIsLeftAlone(mapping: String) throws {
        let f = try start(["--open", "--json"]) { $0.servers.serveStatus = [mapping] }
        #expect(f.belfry.created?.arguments.last?.contains("share") == false && opens(f).isEmpty)
        #expect(try f.json["message"]?.string?.contains("already served by a mapping") == true)
    }

    @Test func aServeThatIsOffReportsTheLink() throws {
        let f = try start(["--open", "--json"]) {
            $0.servers.serveStatus = ["{}"]
            $0.belfry.set { $0.output = .success(BelfryOutput(truncated: false, text: "Serve is not enabled on your tailnet.\nTo enable, visit:\n\n   https://login.tailscale.com/f/serve?node=abc123\n")) }
        }
        #expect(f.exitCode == 0 && opens(f).isEmpty)
        #expect(try f.json["message"]?.string?.hasSuffix("https://login.tailscale.com/f/serve?node=abc123") == true)
        let silent = try start(["--open", "--json"]) { $0.servers.serveStatus = ["{}"] }
        #expect(silent.paused < .seconds(20))
        #expect(try silent.json["message"]?.string?.contains("didn't share port 3000") == true)
    }

    @Test func aServerThatEndsFirstIsAFailure() throws {
        let f = try start(["--open"]) { $0.belfry.set { $0.terminals = [.success([]), .success([RemoteServerFixture.terminal(.exited(1))])] } }
        #expect(f.exitCode == XPCExitCode.commandFailed && opens(f).isEmpty)
    }
}

struct RemoteServerListTests {
    private static let other = UUID(uuidString: "0992AAAA-0000-4000-8000-000000000002")!

    private func run(_ arguments: [String], channel: ScriptedChannelTransport = RemotePaneFixture.closed(), answering: Set<UInt16> = [3000],
                     _ terminals: [[BelfryTerminal]]) throws -> RemotePaneFixture {
        let fixture = RemotePaneFixture(channel: channel)
        fixture.belfry.set { $0.terminals = terminals.map { .success($0) } }
        fixture.servers.answering = answering
        return try fixture.run(["server"] + arguments)
    }

    @Test func listsThoseOfOtherTerminalsHere() throws {
        let f = try run(["list"], [[RemoteServerFixture.terminal(), RemoteServerFixture.terminal(port: 4000, name: "api", parent: "gone", id: Self.other)]])
        #expect(f.output == [
            "\(RemoteServerFixture.id)\tnpm\t3000\tterminal\tlistening\thttp://127.0.0.1:3000/",
            "\(Self.other.uuidString)\tapi\t4000\tterminal\tstarting\thttp://127.0.0.1:4000/",
        ])
        let json = try run(["list", "--name", "api", "--json"], [[RemoteServerFixture.terminal(), RemoteServerFixture.terminal(port: 4000, name: "api", parent: "gone", id: Self.other)]]).json
        guard case .array(let servers)? = json["servers"] else { throw CancellationError() }
        #expect(servers.count == 1 && servers[0]["startedHere"] == .bool(false) && servers[0]["name"] == .string("api"))
    }

    @Test func aTerminalWithoutTheLabelIsntListed() throws {
        let odd = BelfryTerminal(id: Self.other.uuidString, labels: [RemoteServerLabel.key: "nonsense"], wasControlled: true)
        let f = try run(["list"], [[RemotePaneFixture.pane(), odd]])
        #expect(f.output.isEmpty && f.exitCode == 0)
        #expect(f.reports == ["batty: \(RemoteServer.others)"])
    }

    @Test func stateFollowsThePortAndTheTerminal() throws {
        func state(_ terminal: BelfryTerminal, answering: Set<UInt16> = [3000]) throws -> String {
            String(try #require(run(["list"], answering: answering, [[terminal]]).output.first).split(separator: "\t")[4])
        }
        #expect(try state(RemoteServerFixture.terminal()) == "listening")
        #expect(try state(RemoteServerFixture.terminal(), answering: []) == "starting")
        #expect(try state(RemoteServerFixture.terminal(controlled: false)) == "starting")
        #expect(try state(RemoteServerFixture.terminal(.exited(0))) == "stopped")
        #expect(try state(RemoteServerFixture.terminal(.exited(129))) == "stopped")
        #expect(try state(RemoteServerFixture.terminal(.exited(1))) == "crashed")
    }

    @Test func thePageIsListedOnlyWhileItIsShared() throws {
        for (status, isShared) in [(FakeServerTools.sharing(3000, host: "localhost"), true), ("{}", false)] {
            let fixture = RemotePaneFixture()
            fixture.belfry.set { $0.terminals = [.success([RemoteServerFixture.terminal(dnsName: FakeServerTools.dnsName)])] }
            fixture.servers.answering = [3000]
            fixture.servers.serveStatus = [status]
            try fixture.run(["server", "list"])
            #expect(fixture.output.first?.hasSuffix(RemoteServerFixture.page) == isShared)
        }
    }

    @Test func waitTakesAServerThatComesLater() throws {
        let f = try run(["wait", "--name", "npm"], [[], [], [RemoteServerFixture.terminal()]])
        #expect(f.exitCode == 0 && f.output == ["\(RemoteServerFixture.id)\tlistening\thttp://127.0.0.1:3000/"])
        let none = try run(["wait", "--port", "3000", "--timeout", "3"], [[]])
        #expect(none.exitCode == XPCExitCode.waitIncomplete && none.reports.first?.contains("no server matched") == true)
        #expect(try run(["wait", Self.other.uuidString], [[]]).paused == .zero)
    }

    @Test func waitEndsWhenTheTerminalDoes() throws {
        let f = try run(["wait", RemoteServerFixture.id, "--json"], answering: [], [[RemoteServerFixture.terminal()], [RemoteServerFixture.terminal()], [RemoteServerFixture.terminal(.exited(3))]])
        #expect(try f.exitCode == XPCExitCode.commandFailed && f.json["exitCode"] == .int(3) && f.json["waitResult"] == .string("exited"))
        #expect(f.paused < .seconds(5))
        let gone = try run(["wait", "--port", "3000"], answering: [], [[RemoteServerFixture.terminal()], []])
        #expect(gone.exitCode == XPCExitCode.waitIncomplete && gone.reports == ["batty: server stopped before listening"])
    }

    @Test func stopEndsItAndClosesItsPane() throws {
        let f = try run(["stop", "--port", "3000", "--json"], [[RemoteServerFixture.terminal()], [RemoteServerFixture.terminal()], [RemoteServerFixture.terminal(.exited(129))]])
        #expect(f.exitCode == 0 && f.belfry.ended == [RemoteServerFixture.id])
        #expect(f.channel.actions.count == 1 && f.paused > .zero)
        #expect(try f.json["state"] == .string("stopped") && f.json["closedPaneIDs"] == .array([.string(RemoteServerFixture.id)]))
    }

    @Test func stopFromAnotherTerminalEndsIt() throws {
        let f = try run(["stop", RemoteServerFixture.id], [[RemoteServerFixture.terminal(parent: "another")], []])
        #expect(f.exitCode == 0 && f.belfry.ended == [RemoteServerFixture.id] && f.channel.actions.isEmpty)
        #expect(f.output == [RemoteServerFixture.id] && f.reports.first?.contains("Another terminal opened its Pane") == true)
    }

    @Test func anOlderBattyOnTheUsersMacNamesTheOtherWay() throws {
        let fixture = RemotePaneFixture()
        fixture.belfry.set { $0.controller = .success(BelfryController(controlled: true, accepts: [], app: "Batty/1.6.4")) }
        try fixture.run(["server", "start", "--port", "3000", "--", "true"])
        #expect(fixture.belfry.created == nil && fixture.reports.first?.contains("`--on host`") == true)
    }

    @Test func stopTouchesOnlyServers() throws {
        let f = try run(["stop", RemoteServerFixture.id], [[RemotePaneFixture.pane()]])
        #expect(f.exitCode == XPCExitCode.requestFailed && f.belfry.ended.isEmpty)
        let stuck = try run(["stop", "--port", "3000"], [[RemoteServerFixture.terminal()]])
        #expect(stuck.exitCode == XPCExitCode.waitIncomplete && stuck.channel.actions.isEmpty)
    }
}
