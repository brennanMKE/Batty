// RemoteServer.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
import BattyServe
import BattyXPCCore
import Foundation

/// What `RemoteServer` needs besides `RemotePaneTools`.
nonisolated struct RemoteServerTools {
    /// Whether something listens on this port of this server.
    var isAnswering: (UInt16) -> Bool
    var freePort: () -> UInt16?
    var tailnet: RemoteTailnet

    static var live: RemoteServerTools {
        RemoteServerTools(
            isAnswering: { LoopbackListener.isAnswering(on: $0) }, freePort: { LoopbackPortPicker.pick() },
            tailnet: .live)
    }
}

/// What Belfry keeps about a server's terminal, so that any terminal here finds it.
nonisolated struct RemoteServerLabel: Equatable {
    static let key = "batty.server"
    /// Belfry's limit for a label.
    static let maxBytes = 256

    var kind: ServerKind
    var port: UInt16
    /// The name of this server on the tailnet, where the port is shared as long as it runs.
    var dnsName: String?
    var name: String

    /// The name is last, because it can hold anything, and is cut to fit.
    var text: String {
        let start = "kind=\(kind.rawValue);port=\(port);" + (dnsName.map { "tailnet=\($0);" } ?? "") + "name="
        return start + TerminalNotification.cut(ChannelText.clean(name), toBytes: max(0, Self.maxBytes - start.utf8.count))
    }

    init(kind: ServerKind, port: UInt16, dnsName: String? = nil, name: String) {
        (self.kind, self.port, self.dnsName, self.name) = (kind, port, dnsName, name)
    }

    init?(_ text: String) {
        guard let end = text.range(of: ";name=") else { return nil }
        var values: [String: String] = [:]
        for part in text[..<end.lowerBound].split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return nil }
            values[pair[0]] = pair[1]
        }
        guard let kind = values["kind"].flatMap(ServerKind.init(rawValue:)), let port = values["port"].flatMap(UInt16.init), port > 0 else { return nil }
        self.init(kind: kind, port: port, dnsName: values["tailnet"], name: ChannelText.clean(String(text[end.upperBound...])))
    }
}

/// The `server` verbs in a remote terminal, without a Batty on the server. A server is a terminal
/// of this server that `pane split` could have opened, with a label.
nonisolated struct RemoteServer {
    let remote: RemotePane

    private var tools: RemoteServerTools { remote.tools.servers }
    private var client: any BelfryLocalClient { remote.client }
    private var host: String { remote.context.hostLabel }
    private var cli: String { ServiceNames.current.cliCommandName }

    static let without = "Or, with Batty running on this server, add `--on host` to use that one."
    static let shareProblem = "can't be shown to the user"
    /// How long `--open` and `--tailnet` wait for the server without `--wait`.
    static let answerSeconds = 30.0
    static let shareTime = Duration.seconds(15)
    static let stopTime = Duration.seconds(12)
    static let sharePause = Duration.milliseconds(500)

    struct Server {
        var id: UUID
        var label: RemoteServerLabel
        var terminal: BelfryTerminal

        var hasEnded: Bool { if case .exited = terminal.state { true } else { false } }
        var url: String { "http://127.0.0.1:\(label.port)/" }
    }

    // MARK: - Start and serve

    enum Program {
        case command(String)
        case folder(String, reloads: Bool, engine: ServeEngine?)
    }

    struct Start {
        var program: Program
        var port: Int?
        var name: String?
        var isDown = false
        var pane: String?
        var cwd: String?
        var opens = false
        var shares = false
        /// Nil without `--wait`.
        var waitSeconds: Double?
        var json: Bool
        /// Why the options can't be used here.
        var problem: String?
    }

    func start(_ start: Start) throws {
        if let problem = start.problem { throw remote.fail(problem, json: start.json) }
        var run: ServerRun
        let shown: String
        let name: String
        var cwd = start.cwd ?? remote.tools.currentDirectory
        switch start.program {
        case .command(let command):
            run = ServerRun(kind: .terminal, port: 0, command: command)
            (shown, name) = (command, start.name ?? CommandShell.label(for: command))
        case .folder(let folder, let reloads, let engine):
            guard let root = StaticFilePathResolver.realPath(folder), Self.isDirectory(root) else {
                throw remote.fail(StaticServerError.notADirectory(folder).message, json: start.json)
            }
            // Only Batty's own server is known to keep links out of the folder and hidden files to itself.
            guard engine != .photon else {
                throw remote.fail("\(Self.unavailable("--engine photon")); Batty's built-in server serves the folder", json: start.json)
            }
            if let running = try reusable(root: root, start: start) { return try reply(running, reused: true, start: start) }
            run = ServerRun(kind: .static, port: 0, root: root, reloads: reloads)
            (shown, name, cwd) = ("Serve \(ChannelText.clean(root))", start.name ?? (root as NSString).lastPathComponent, root)
        }
        run.port = try port(for: start)
        run.title = start.name.map(ChannelText.clean)

        var unshared: String?
        if start.opens || start.shares {
            switch tools.tailnet.prepare(port: run.port) {
            case .success(let share): run.share = share
            case .failure(let error): unshared = error.message
            }
        }

        let label = RemoteServerLabel(kind: run.kind, port: run.port, dnsName: run.share?.dnsName, name: name)
        let split = RemotePane.Split(
            command: shown, cwd: cwd, place: start.isDown ? .down : .right, pane: start.pane, json: start.json,
            problem: start.problem, server: run, labels: [RemoteServerLabel.key: label.text],
            fields: ["port": .int(Int(run.port)), "name": .string(label.name), "kind": .string(run.kind.rawValue)])
        try remote.open(split) { opened in
            // A call that is cut off has the id by then.
            if !start.json { remote.output(opened.id.uuidString) }
            let server = Server(id: opened.id, label: label, terminal: BelfryTerminal(
                id: opened.id.uuidString, command: shown, workingDirectory: cwd, parent: remote.context.terminalID))
            try reply(server, reused: false, start: start, opened: opened, unshared: unshared)
        }
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// The server that already serves this folder. One that isn't shared is no use to `--open`.
    private func reusable(root: String, start: Start) throws -> Server? {
        guard case .success(let servers) = servers() else { return nil }
        return servers.first { server in
            server.label.kind == .static && !server.hasEnded
                && server.terminal.workingDirectory.flatMap(StaticFilePathResolver.realPath) == root
                && (start.port == nil || start.port == Int(server.label.port))
                && (start.name == nil || start.name.map(ChannelText.clean) == server.label.name)
                && (server.label.dnsName != nil || !(start.opens || start.shares))
                && tools.isAnswering(server.label.port)
        }
    }

    private func port(for start: Start) throws -> UInt16 {
        guard let given = start.port else {
            guard let port = tools.freePort() else { throw remote.fail("no free port on \(host)", json: start.json) }
            return port
        }
        guard let port = UInt16(exactly: given) else { throw remote.fail("invalid port \(given)", json: start.json) }
        let holder = (try? servers().get())?.first { $0.label.port == port && !$0.hasEnded }
        guard holder != nil || tools.isAnswering(port) else { return port }
        let ours = holder.map { " by server \($0.id.uuidString) (\($0.label.name)). `\(cli) server stop --port \(port)` ends it" } ?? ""
        throw remote.fail("port \(port) is in use on \(host)\(ours)", status: "portInUse", exitCode: XPCExitCode.requestFailed, json: start.json)
    }

    /// Everything that comes after the terminal is there. The server runs whatever becomes of the
    /// page, so only `--wait` and a server that ended make it fail.
    private func reply(_ server: Server, reused: Bool, start: Start, opened: RemotePane.Opened? = nil, unshared: String? = nil) throws {
        var fields = fields(of: server)
        fields["reused"] = .bool(reused)
        fields["pageURL"] = .null
        fields["opened"] = .bool(false)
        if let opened { fields["answeredBy"] = RemoteChannelClient.answeredBy(mac: opened.answer.mac, app: opened.answer.app) }
        if reused, !start.json { remote.output(server.id.uuidString) }

        let wantsPage = start.opens || start.shares
        var notes = [opened?.watches].compactMap { $0 }
        var state = ServerState.starting
        var failure: (status: Int32, message: String?) = (0, nil)
        if start.waitSeconds != nil || wantsPage {
            let seconds = start.waitSeconds ?? Self.answerSeconds
            let ended = follow(seconds: seconds) { $0.id == server.id }
            state = self.state(of: ended)
            if start.waitSeconds != nil { fields["waitResult"] = .string(ended.result.rawValue) }
            fields["exitCode"] = ended.exitCode.map { .int($0) }
            if start.waitSeconds != nil || ended.result != .listening && ended.result != .timedOut {
                failure = ServerWaitCLI.exit(for: ended.result, exitCode: ended.exitCode, timeout: seconds, waited: true)
            }
        } else if reused {
            state = .listening
        }
        fields["state"] = .string(state.rawValue)

        if let unshared {
            notes.append("The page \(Self.shareProblem): \(unshared).")
        } else if !wantsPage {
            notes.append("\(server.url) is only for requests from \(host). To show the page to the user, start it with --open, which shares the port on their tailnet while it runs.")
        } else if let dnsName = server.label.dnsName {
            let page = TailnetURL.make(dnsName: dnsName, port: server.label.port)
            switch state {
            case .listening:
                if let problem = waitUntilShared(server, dnsName: dnsName) {
                    notes.append("The page \(Self.shareProblem): \(problem)")
                } else {
                    fields["pageURL"] = .string(page.absoluteString)
                    fields["tailnetURL"] = .string(page.absoluteString)
                    if !start.json { remote.output(page.absoluteString) }
                    if start.opens {
                        // Else the user's Mac could give up while the certificate is made.
                        _ = tools.tailnet.requestPage(page)
                        let problem = open(server)
                        fields["opened"] = .bool(problem == nil)
                        if let problem { notes.append("\(problem) The page is at \(page.absoluteString), or `belfry open \(server.url)` tries again.") }
                    }
                }
            case .starting:
                notes.append("The page isn't open: nothing answers on port \(server.label.port) yet. It will be at \(page.absoluteString); then `belfry open \(server.url)` opens it.")
            case .stopping, .stopped, .crashed: break
            }
        }
        if let message = failure.message { notes.append(message) }
        if !notes.isEmpty { fields["message"] = .string(notes.joined(separator: " ")) }
        if start.json { remote.output(RemoteChannelClient.jsonText(.object(fields))) }
        notes.forEach { remote.report("batty: \($0)") }
        if failure.status != 0 { throw ExitCode(failure.status) }
    }

    /// Nil once Tailscale serves the port, else why it doesn't.
    private func waitUntilShared(_ server: Server, dnsName: String) -> String? {
        let start = remote.tools.now()
        while true {
            if tools.tailnet.isShared(port: server.label.port, dnsName: dnsName) == true { return nil }
            if case .success(let output) = client.output(of: server.id.uuidString, lines: 100), let link = RemoteTailnet.enableLink(in: output.text) {
                return "Tailscale needs the user's permission first. Ask them to open \(link)"
            }
            guard remote.tools.now() - start < Self.shareTime else {
                return "`tailscale serve` didn't share port \(server.label.port); `\(cli) pane output --pane \(server.id.uuidString)` may say why."
            }
            remote.tools.pause(Self.sharePause)
        }
    }

    /// Nil when the page opened, else why not.
    private func open(_ server: Server) -> String? {
        switch client.open(server.url, from: remote.context.terminalID) {
        case .success(let answer):
            switch answer.answer {
            case "opened": nil
            case "noClient": "The page isn't open: no Batty controls this terminal."
            case "unsupported": "The page isn't open: \(answer.client.map(ChannelText.clean) ?? "the app showing this terminal") can't open links."
            case "noAnswer": "The Batty showing this terminal didn't say whether the page opened."
            default: "The page isn't open: the user's Batty declined it, or can't reach it on the tailnet."
            }
        case .failure(let problem): "The page isn't open. \(remote.failure(problem).message)"
        }
    }

    // MARK: - List, wait and stop

    private func servers() -> Result<[Server], BelfryCallFailure> {
        client.terminals().map { terminals in
            terminals.compactMap { terminal in
                guard let id = UUID(uuidString: terminal.id), let label = terminal.labels[RemoteServerLabel.key].flatMap(RemoteServerLabel.init) else { return nil }
                return Server(id: id, label: label, terminal: terminal)
            }
        }
    }

    private func fields(of server: Server) -> [String: ChannelJSON] {
        let id = ChannelJSON.string(server.id.uuidString)
        var fields: [String: ChannelJSON] = [
            "serverID": id, "terminalID": id, "terminalPaneID": id, "terminalTabID": id,
            "port": .int(Int(server.label.port)), "name": .string(server.label.name), "kind": .string(server.label.kind.rawValue),
            "serverURL": .string(server.url), "startedHere": .bool(server.terminal.parent == remote.context.terminalID),
        ]
        let folder = server.terminal.workingDirectory.map { ChannelJSON.string($0) }
        if server.label.kind == .terminal {
            fields["command"] = server.terminal.command.map { .string($0) }
            fields["cwd"] = folder
        } else {
            fields["root"] = folder
        }
        return fields
    }

    private func state(of server: Server) -> ServerState {
        switch server.terminal.state {
        case .exited(let code):
            // 129, 130 and 143: somebody ended it.
            return !server.terminal.wasControlled || [0, 128 + SIGHUP, 128 + SIGINT, 128 + SIGTERM].contains(Int32(code)) ? .stopped : .crashed
        case .running, .unknown:
            // Until then the port, if it answers, is another program's.
            return server.terminal.wasControlled && tools.isAnswering(server.label.port) ? .listening : .starting
        }
    }

    static let others = "Only servers that `batty server start` or `serve` started in a remote terminal are listed; others that run here can't be seen this way. `--on host` uses Batty on this server instead, if it runs there."

    func list(name: String?, problem: String?, json: Bool) throws {
        if let problem { throw remote.fail(problem, json: json) }
        switch servers() {
        case .failure(let problem): throw remote.fail(remote.failure(problem), json: json)
        case .success(let all):
            let rows = all.filter { name == nil || $0.label.name == name }.map { server in
                let state = state(of: server)
                let isShared = state == .listening && server.label.dnsName.map { tools.tailnet.isShared(port: server.label.port, dnsName: $0) == true } == true
                let page = isShared ? server.label.dnsName.map { TailnetURL.make(dnsName: $0, port: server.label.port).absoluteString } : nil
                return (server, state, page)
            }
            if json {
                let items = rows.map { server, state, page in
                    ChannelJSON.object(fields(of: server).merging([
                        "state": .string(state.rawValue), "pageURL": page.map { .string($0) } ?? .null,
                    ]) { $1 })
                }
                return remote.output(RemoteChannelClient.jsonText(.object(["servers": .array(items), "message": .string(Self.others)])))
            }
            for (server, state, page) in rows {
                let columns = [server.id.uuidString, server.label.name, String(server.label.port), server.label.kind.rawValue, state.rawValue, server.url]
                remote.output((columns + [page].compactMap { $0 }).joined(separator: "\t"))
            }
            remote.report("batty: \(Self.others)")
        }
    }

    private struct Followed {
        var result: ServerWaitResult
        var exitCode: Int?
        /// As it was last seen.
        var server: Server?
    }

    private func state(of followed: Followed) -> ServerState {
        switch followed.result {
        case .listening: .listening
        case .timedOut: .starting
        case .exited: (followed.exitCode ?? 0) == 0 ? .stopped : .crashed
        case .stopped: .stopped
        }
    }

    /// Asks Belfry and the port until the first server that matches listens or has ended. One that
    /// still runs is preferred.
    private func follow(seconds: Double, _ matches: (Server) -> Bool) -> Followed {
        let start = remote.tools.now()
        var seen: Server?
        while true {
            if case .success(let servers) = servers() {
                let found = servers.filter(matches)
                if let server = found.first(where: { !$0.hasEnded }) ?? found.last {
                    seen = server
                    switch (state(of: server), server.terminal.state) {
                    case (.listening, _): return Followed(result: .listening, server: server)
                    case (_, .exited(let code)) where server.terminal.wasControlled: return Followed(result: .exited, exitCode: code, server: server)
                    case (_, .exited): return Followed(result: .stopped, server: server)
                    default: break
                    }
                } else if seen != nil {
                    return Followed(result: .stopped, server: seen)
                }
            }
            let waited = remote.tools.now() - start
            let left = .seconds(seconds) - waited
            guard left > .zero else { return Followed(result: .timedOut, server: seen) }
            remote.tools.pause(min(left, waited < RemotePane.quickWaitTime ? RemotePane.quickWaitPause : RemotePane.waitPause))
        }
    }

    func wait(id: UUID?, port: Int?, name: String?, seconds: Double, json: Bool) throws {
        if let id { _ = try find(id: id, port: nil, json: json) }
        let ended = follow(seconds: seconds) { server in
            if let id { return server.id == id }
            return port.map { $0 == Int(server.label.port) } ?? (server.label.name == name)
        }
        if json {
            var reply: [String: ChannelJSON] = ["waitResult": .string(ended.result.rawValue)]
            reply["exitCode"] = ended.exitCode.map { .int($0) }
            reply["server"] = ended.server.map { .object(fields(of: $0).merging(["state": .string(state(of: ended).rawValue)]) { $1 }) }
            remote.output(RemoteChannelClient.jsonText(.object(reply)))
        } else if let server = ended.server {
            remote.output([server.id.uuidString, state(of: ended).rawValue, server.url].joined(separator: "\t"))
        }
        let (status, message) = ServerWaitCLI.exit(for: ended.result, exitCode: ended.exitCode, timeout: seconds, waited: true)
        if let message {
            remote.report("batty: \(ended.server == nil ? "no server matched after \(Int(seconds)) seconds. \(Self.others)" : message)")
        }
        if status != 0 { throw ExitCode(status) }
    }

    /// By port, one that still runs.
    private func find(id: UUID?, port: Int?, json: Bool) throws -> Server {
        switch servers() {
        case .failure(let problem): throw remote.fail(remote.failure(problem), json: json)
        case .success(let servers):
            let found = id.map { id in servers.first { $0.id == id } } ?? servers.first { Int($0.label.port) == port && !$0.hasEnded }
            guard let found else {
                throw remote.fail("no such server on \(host). \(Self.others)", status: "notFound", exitCode: XPCExitCode.requestFailed, json: json)
            }
            return found
        }
    }

    func stop(id: UUID?, port: Int?, json: Bool) throws {
        let server = try find(id: id, port: port, json: json)
        if !server.hasEnded {
            if case .failure(let problem) = client.end(server.id.uuidString) { throw remote.fail(remote.failure(problem), json: json) }
        }
        let last = server.hasEnded ? server : waitForEnd(of: server)
        guard last?.hasEnded != false else {
            throw remote.fail("server \(server.id.uuidString) was told to end but still runs", status: "stopping", exitCode: XPCExitCode.waitIncomplete, json: json)
        }

        let isOurs = server.terminal.parent == remote.context.terminalID
        let removal = isOurs ? remote.removePane(of: server.id.uuidString) : (closed: false, whyNot: "Another terminal opened its Pane, which stays until it is closed there.")
        if json {
            var fields = fields(of: server)
            fields["state"] = .string(ServerState.stopped.rawValue)
            if case .exited(let code)? = last?.terminal.state { fields["exitCode"] = .int(code) }
            let closed = removal.closed == true ? [ChannelJSON.string(server.id.uuidString)] : []
            fields["closedPaneIDs"] = .array(closed)
            fields["closedTabIDs"] = .array(closed)
            fields["message"] = removal.whyNot.map { .string($0) }
            remote.output(RemoteChannelClient.jsonText(.object(fields)))
        } else {
            remote.output(server.id.uuidString)
        }
        if let why = removal.whyNot { remote.report("batty: the server has ended. \(why)") }
    }

    /// So that its port is free when the command returns. Nil when Belfry has already forgotten it.
    private func waitForEnd(of server: Server) -> Server? {
        let start = remote.tools.now()
        var last: Server? = server
        while true {
            if case .success(let servers) = servers() {
                last = servers.first { $0.id == server.id }
                if last?.hasEnded != false { return last }
            }
            guard remote.tools.now() - start < Self.stopTime else { return last }
            remote.tools.pause(RemotePane.quickWaitPause)
        }
    }
}
