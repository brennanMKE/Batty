// RemotePaneFixture.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
@testable import BattyCommandsTestSupport
import BattyServe
import Foundation
import os
import Testing
@testable import batty

/// A Belfry whose answers a test sets, and what was asked of it.
nonisolated final class FakeBelfryClient: BelfryLocalClient {
    enum Call: Equatable {
        case capabilities, controller(String), terminals, output(String, lines: Int), create(BelfryCreate), end(String), open(String, from: String)
    }

    struct State {
        var calls: [Call] = []
        var capabilities: Result<Set<String>, BelfryCallFailure> = .success([RemotePane.createAsParent])
        var controller: Result<BelfryController, BelfryCallFailure> = .success(BelfryController(controlled: true, accepts: ["batty/1"], app: "Batty/1.6.10"))
        /// One for each time it is asked; the last one stays.
        var terminals: [Result<[BelfryTerminal], BelfryCallFailure>] = [.success([BelfryTerminal(id: "t-0996abcd", workingDirectory: "/usr/share")])]
        var output: Result<BelfryOutput, BelfryCallFailure> = .success(BelfryOutput(truncated: false, text: ""))
        var create: Result<Void, BelfryCallFailure> = .success(())
        var end: Result<Void, BelfryCallFailure> = .success(())
        var open: Result<BelfryOpened, BelfryCallFailure> = .success(BelfryOpened(answer: "opened", client: nil))
        /// Runs while the create is under way.
        var onCreate: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func set(_ change: @Sendable (inout State) -> Void) { state.withLock { change(&$0) } }
    var calls: [Call] { state.withLock { $0.calls } }
    var created: BelfryCreate? { calls.lazy.compactMap { if case .create(let create) = $0 { create } else { nil } }.first }
    var ended: [String] { calls.compactMap { if case .end(let id) = $0 { id } else { nil } } }

    private func note(_ call: Call) -> State {
        state.withLock {
            $0.calls.append(call)
            return $0
        }
    }

    func capabilities() -> Result<Set<String>, BelfryCallFailure> { note(.capabilities).capabilities }
    func controller(of terminalID: String) -> Result<BelfryController, BelfryCallFailure> { note(.controller(terminalID)).controller }
    func terminals() -> Result<[BelfryTerminal], BelfryCallFailure> {
        state.withLock {
            $0.calls.append(.terminals)
            return $0.terminals.count > 1 ? $0.terminals.removeFirst() : $0.terminals[0]
        }
    }
    func output(of terminalID: String, lines: Int) -> Result<BelfryOutput, BelfryCallFailure> { note(.output(terminalID, lines: lines)).output }
    func create(_ terminal: BelfryCreate) -> Result<Void, BelfryCallFailure> {
        let now = note(.create(terminal))
        now.onCreate?()
        return now.create
    }
    func end(_ terminalID: String) -> Result<Void, BelfryCallFailure> { note(.end(terminalID)).end }
    func open(_ url: String, from terminalID: String) -> Result<BelfryOpened, BelfryCallFailure> { note(.open(url, from: terminalID)).open }
}

/// The ports and Tailscale of a server. No test runs the real `tailscale`.
final class FakeServerTools {
    nonisolated static let dnsName = "mini.tail1234.ts.net"

    /// Ports that something answers on.
    var answering: Set<UInt16> = []
    /// Nil when it isn't installed.
    var tailscale: URL? = URL(fileURLWithPath: "/fake/tailscale")
    var status = #"{"BackendState":"Running","Self":{"DNSName":"mini.tail1234.ts.net."},"CertDomains":["mini.tail1234.ts.net"]}"#
    /// One for each time it is asked; the last one stays.
    var serveStatus = ["{}"]
    private(set) var ran: [[String]] = []
    private(set) var requested: [String] = []

    /// What `tailscale serve status --json` says while a command without `--bg` shares `port`.
    nonisolated static func sharing(_ port: UInt16, host: String = "127.0.0.1") -> String {
        let mapping = TailscaleServeConfig.json(mappings: [port: "http://\(host):\(port)"], dnsName: dnsName)
        return #"{"Foreground":{"5f2c":\#(mapping)}}"#
    }

    var tools: RemoteServerTools {
        RemoteServerTools(
            isAnswering: { self.answering.contains($0) }, freePort: { 49_200 },
            tailnet: RemoteTailnet(
                locate: { self.tailscale },
                run: { _, arguments in
                    self.ran.append(arguments)
                    if arguments == TailscaleArgs.status { return TailscaleCommandResult(exitCode: 0, stdout: self.status) }
                    return TailscaleCommandResult(exitCode: 0, stdout: self.serveStatus.count > 1 ? self.serveStatus.removeFirst() : self.serveStatus[0])
                },
                requestPage: {
                    self.requested.append($0.absoluteString)
                    return true
                }))
    }
}

/// `batty <arguments>` in the remote terminal of `ChannelDispatch.belfry`, over a fake Belfry.
final class RemotePaneFixture {
    nonisolated static let id = UUID(uuidString: "0986AAAA-0000-4000-8000-000000000001")!
    nonisolated static let asking = "t-0996abcd"

    let belfry = FakeBelfryClient()
    let servers = FakeServerTools()
    /// Instead of those of `servers`.
    var serverTools: RemoteServerTools?
    var channel: ScriptedChannelTransport
    private(set) var output: [String] = []
    private(set) var reports: [String] = []
    private(set) var exitCode: Int32 = 0
    /// How long the command paused in all; the clock is moved by it.
    private(set) var paused = Duration.zero
    /// Runs at each pause, before the clock moves.
    var onPause: () -> Void = {}
    private var start = ContinuousClock.now
    let exits = OSAllocatedUnfairLock<[Int32]>(initialState: [])
    let interrupt = OSAllocatedUnfairLock<(@Sendable (Int32) -> Void)?>(initialState: nil)

    init(channel: ScriptedChannelTransport = RemotePaneFixture.shown()) { self.channel = channel }

    /// Batty's answer to a request to show the new terminal.
    nonisolated static func shown(role: String = "controller") -> ScriptedChannelTransport {
        ScriptedChannelTransport(result: .object(["changed": .bool(true), "terminals": .array([.object([
            "terminalID": .string(id.uuidString), "state": .string("opened"), "role": .string(role),
            "tabID": .string(UUID().uuidString), "paneID": .string(UUID().uuidString),
        ])])]))
    }

    /// Batty's answer to `pane close`.
    nonisolated static func closed(_ closed: Bool = true) -> ScriptedChannelTransport {
        ScriptedChannelTransport(result: .object(["closed": .bool(closed)]))
    }

    nonisolated static func notShown(_ message: String) -> ScriptedChannelTransport {
        ScriptedChannelTransport(result: .object(["changed": .bool(false), "terminals": .array([.object([
            "terminalID": .string(id.uuidString), "state": .string("notShown"), "reason": .string("changed"), "message": .string(message),
        ])])]))
    }

    nonisolated static func pane(
        _ state: BelfryTerminal.State = .running, controlled: Bool = true, kind: ChannelPane.Kind? = .command, parent: String? = asking,
        id: UUID = id
    ) -> BelfryTerminal {
        BelfryTerminal(id: id.uuidString, command: "make", labels: kind.map { [ChannelPane.label: $0.rawValue] } ?? [:], parent: parent,
                       state: state, wasControlled: controlled)
    }

    @discardableResult
    func run(_ arguments: [String]) throws -> RemotePaneFixture {
        let tools = RemotePaneTools(
            client: belfry, executable: "/opt/batty", currentDirectory: "/usr", shellName: "zsh", makeID: { Self.id },
            pause: {
                self.onPause()
                self.paused += $0
            }, now: { self.start + self.paused },
            interrupts: RemotePaneInterrupts(
                watch: { handler in
                    self.interrupt.withLock { $0 = handler }
                    return { self.interrupt.withLock { $0 = nil } }
                },
                exit: { code in self.exits.withLock { $0.append(code) } }),
            servers: serverTools ?? servers.tools)
        do {
            try BattyCLI.dispatch(
                arguments, environment: ChannelDispatch.belfry, channel: channel, terminal: ChannelDispatch.noTerminal, panes: tools,
                wait: ChannelDispatch.quiet, output: { output.append($0) }, report: { reports.append($0) },
                execute: { Issue.record("ran \(type(of: $0))") })
        } catch let code as ExitCode {
            exitCode = code.rawValue
        }
        return self
    }

    var json: ChannelJSON {
        get throws { try JSONDecoder().decode(ChannelJSON.self, from: Data(output.joined(separator: "\n").utf8)) }
    }
}
