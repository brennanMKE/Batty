// ChannelDispatch.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
@testable import BattyCLITestSupport
import Foundation
import os
import Testing
@testable import batty

/// Records what was sent and returns one outcome.
nonisolated final class ScriptedChannelTransport: RemoteChannelTransport {
    struct Sent: Equatable {
        let body: Data
        let context: BelfryTerminalContext
        let limit: Duration
        let total: Duration
    }

    private let requests = OSAllocatedUnfairLock<[Sent]>(initialState: [])
    private let respond: @Sendable (Data) -> RemoteChannelOutcome

    init(_ respond: @escaping @Sendable (Data) -> RemoteChannelOutcome) { self.respond = respond }

    convenience init(_ outcome: RemoteChannelOutcome) { self.init { _ in outcome } }

    /// Batty's answer to whatever request arrives, with that request's id.
    convenience init(
        status: ChannelStatus = .ok, field: String? = nil, result: ChannelJSON? = nil, message: String? = nil,
        ignored: [String]? = nil, app: String? = "Batty/1.7.0", mac: String? = "MacBook"
    ) {
        self.init { body in
            guard let request = try? ChannelRequest.validate(body),
                  let data = try? ChannelAnswer(
                      id: request.id, status: status, field: field, result: result, message: message,
                      ignored: ignored, app: app, mac: mac).encoded()
            else { return .unreachable }
            return .answer(data)
        }
    }

    var sent: [Sent] { requests.withLock { $0 } }

    var actions: [ChannelAction] { sent.compactMap { try? ChannelRequest.validate($0.body).action } }

    func send(_ body: Data, for context: BelfryTerminalContext, limit: Duration, total: Duration) -> RemoteChannelOutcome {
        requests.withLock { $0.append(Sent(body: body, context: context, limit: limit, total: total)) }
        return respond(body)
    }
}

/// `BattyCLI.dispatch` over a scripted channel. The verb itself must never run.
struct ChannelDispatch {
    static let belfry = AgentContextNoteFixtures.belfry
    nonisolated static var quiet: RemoteChannelWaitNotice { RemoteChannelWaitNotice(isTerminal: false, after: { _, _ in {} }, write: { _ in }) }

    /// For runs that must not use the terminal's output.
    nonisolated static func noTerminal(_ context: BelfryTerminalContext, _ environment: [String: String]) -> RemoteNotify {
        Issue.record("took the terminal route")
        return RemoteNotifyFixture().make()
    }

    var output: [String] = []
    var reports: [String] = []
    var exitCode: Int32 = 0

    init(
        _ arguments: [String], channel: (any RemoteChannelTransport)?, environment: [String: String] = belfry,
        terminal: (BelfryTerminalContext, [String: String]) -> RemoteNotify = noTerminal, wait: RemoteChannelWaitNotice = quiet,
        callerFolder: @autoclosure () -> String? = nil
    ) throws {
        var output: [String] = []
        var reports: [String] = []
        do {
            try BattyCLI.dispatch(
                arguments, environment: environment, channel: channel, terminal: terminal, callerFolder: callerFolder(), wait: wait,
                output: { output.append($0) }, report: { reports.append($0) },
                execute: { Issue.record("ran \(type(of: $0))") })
        } catch let code as ExitCode {
            exitCode = code.rawValue
        }
        self.output = output
        self.reports = reports
    }

    var json: ChannelJSON {
        get throws { try JSONDecoder().decode(ChannelJSON.self, from: Data(output.joined(separator: "\n").utf8)) }
    }
}
