// RemoteChannelClient.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Darwin
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteChannelClient")

/// A command that the Batty showing a remote terminal can do.
protocol ChannelCommand: ParsableCommand {
    nonisolated var wantsJSON: Bool { get }
    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON])
    /// Lines to print for `ok`; nil when this build can't read the result.
    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]?
    /// The result as `--json` prints it.
    nonisolated func channelJSON(_ result: ChannelJSON) -> ChannelJSON
    /// What the answer leaves out, one sentence each, without a final period.
    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String]
    /// What to know about any answer, a whole sentence: `note` in the JSON, otherwise on stderr.
    nonisolated var channelNote: String? { get }
    /// The exit code of an answer that is `ok`.
    nonisolated func channelExitCode(_ answer: ChannelAnswer) -> Int32
    /// What to do about a failure, a whole sentence; nil when there is nothing to add.
    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String?
    /// The user waits for it, so it succeeds or fails in about three seconds. A Batty that takes the verb
    /// must answer in less, except one that asks the user first.
    nonisolated var isBrief: Bool { get }
    /// What this server's own Belfry adds to an answer or a failure.
    nonisolated func channelRefined(_ answer: ChannelAnswer, by belfry: any BelfryLocalClient) -> ChannelAnswer
    nonisolated func channelRefined(_ failure: RemoteChannelClient.Failure, by belfry: any BelfryLocalClient) -> RemoteChannelClient.Failure
}

extension ChannelCommand {
    nonisolated func channelJSON(_ result: ChannelJSON) -> ChannelJSON { result }
    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { [] }
    nonisolated var channelNote: String? { nil }
    nonisolated func channelExitCode(_ answer: ChannelAnswer) -> Int32 { 0 }
    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { nil }
    nonisolated var isBrief: Bool { false }
    nonisolated func channelRefined(_ answer: ChannelAnswer, by belfry: any BelfryLocalClient) -> ChannelAnswer { answer }
    nonisolated func channelRefined(_ failure: RemoteChannelClient.Failure, by belfry: any BelfryLocalClient) -> RemoteChannelClient.Failure { failure }
}

/// A command whose own arguments can't be sent.
nonisolated struct ChannelCommandError: Error {
    let message: String
}

/// Says on a terminal that the command is waiting, once, if the answer takes longer than `delay`.
nonisolated struct RemoteChannelWaitNotice {
    static let delay = Duration.seconds(1)

    let isTerminal: Bool
    /// Runs the closure once after the delay. The result cancels it, and once that returns the
    /// closure isn't running and won't run.
    let after: (Duration, @escaping @Sendable () -> Void) -> () -> Void
    let write: @Sendable (String) -> Void

    static var live: RemoteChannelWaitNotice { RemoteChannelWaitNotice(
        isTerminal: isatty(STDERR_FILENO) == 1,
        after: { delay, action in
            let queue = DispatchQueue(label: "co.sstools.batty.cli.waiting")
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(Int(delay / .milliseconds(1))))
            timer.setEventHandler(handler: action)
            timer.resume()
            return { queue.sync { timer.cancel() } }
        },
        write: { fputs($0 + "\n", stderr) }) }

    static func text(for kind: ChannelVerb.Kind) -> String {
        switch kind {
        case .tell: "batty: waiting for the Batty showing this terminal…"
        case .edit, .show: "batty: waiting for the Batty showing this terminal. An older version asks the user first, for up to 100 seconds. Ctrl-C withdraws the request."
        }
    }

    func whileWaiting(for verb: ChannelVerb, saying text: String? = nil, _ work: () -> Result<ChannelAnswer, RemoteChannelClient.Failure>) -> Result<ChannelAnswer, RemoteChannelClient.Failure> {
        guard isTerminal else { return work() }
        let text = text ?? Self.text(for: verb.kind)
        let write = write
        let cancel = after(Self.delay) { write(text) }
        defer { cancel() }
        return work()
    }
}

/// Sends one verb to the Batty showing the terminal and prints its answer. It
/// never sees the command's `run()`, so no failure can reach the server's Batty.
nonisolated enum RemoteChannelClient {
    struct Failure: Error {
        var status: String
        var exitCode: Int32
        var message: String
        /// Batty's own reason, as it sent it.
        var detail: String?
        var field: String?
        var retryAfterSeconds: Int?
        var mac: String?
        var app: String?
        /// It is proven that no Batty acted on the request, or will, so the verb may go another way
        /// without being done twice.
        var allowsTerminalRoute = false
    }

    static let tellLimit = Duration.seconds(10)
    /// The most Belfry waits (`ClientKindRequests.maxWaitSeconds`). Batty itself answers `waiting`
    /// after 100 s; the rest is for a Mac that is late.
    static let askLimit = Duration.seconds(120)
    /// Beside the limit: the 10 s Belfry gives a client to receive the request, and 5 s for Belfry.
    static let receiveTime = Duration.seconds(15)

    /// For a verb that is brief: what Belfry gives Batty after it took the request, and when `batty` hangs
    /// up, which withdraws the request.
    static let brief = (limit: Duration.seconds(4), total: Duration.milliseconds(3_500))
    /// For each call to this server's own Belfry beside that.
    static let belfryLimit = Duration.milliseconds(500)

    /// `belfry`: this server's own, for the verbs that ask it. `otherRoute` runs instead of the report
    /// when the failure `allowsTerminalRoute`. It returns false when the verb has no other route.
    static func run(
        _ command: any ChannelCommand,
        without: String?,
        context: BelfryTerminalContext,
        transport: any RemoteChannelTransport,
        wait: RemoteChannelWaitNotice,
        belfry: (any BelfryLocalClient)? = nil,
        brief: (limit: Duration, total: Duration) = brief,
        callerFolder: @autoclosure () -> String? = nil,
        otherRoute: (Failure) throws -> Bool = { _ in false },
        output: (String) -> Void,
        report: (String) -> Void
    ) throws {
        let prefix = "\(AgentContextNote.remoteCommandWarningPrefix)\(context.hostLabel): "
        let verb: ChannelVerb
        let request: ChannelRequest
        let body: Data
        do {
            let args: [String: ChannelJSON]
            (verb, args) = try command.channelRequest()
            request = ChannelRequest(
                verb: verb.rawValue, args: args, cli: resolveAppVersion(), callerFolder: verb.usesCallerFolder ? callerFolder() : nil)
            body = try request.encoded()
        } catch let error as ChannelCommandError {
            report("batty: \(error.message)")
            throw ExitCode.failure
        } catch let refusal as ChannelRefusal {
            report("batty: \(refusal.field.map { "`\($0)`" } ?? "the request") can't be sent to the Batty showing this terminal")
            throw ExitCode.failure
        }

        let belfry = command.isBrief ? belfry?.within(belfryLimit) : nil
        var (limit, total) = (limit(for: verb), limit(for: verb) + receiveTime)
        var waiting: String?
        if command.isBrief {
            if let version = askingVersion(context: context, belfry: belfry) {
                report("batty: Batty \(version) on the user's Mac asks them first. \(ChannelAnswer.whereItAsks) \(ChannelAnswer.openedByHand) This waits up to 100 seconds.")
            } else {
                (limit, total) = brief
                waiting = RemoteChannelWaitNotice.text(for: .tell)
            }
        }

        let answer: ChannelAnswer
        switch wait.whileWaiting(for: verb, saying: waiting, { send(body, id: request.id, verb: verb, limit: limit, total: total, context: context, transport: transport, without: without) }) {
        case .success(let received):
            answer = belfry.map { command.channelRefined(received, by: $0) } ?? received
        case .failure(var failure):
            if let belfry { failure = command.channelRefined(failure, by: belfry) }
            if let hint = command.channelHint(failure) { failure.message += " \(hint)" }
            if failure.allowsTerminalRoute, try otherRoute(failure) { return }
            report("batty: \(failure.message)")
            if command.wantsJSON { output(jsonText(json(for: failure))) }
            throw ExitCode(failure.exitCode)
        }

        let result = answer.result ?? .object([:])
        var note = command.channelNote
        let who = "answered by Batty on \(answer.mac ?? "the Mac showing this terminal")"
        if command.wantsJSON {
            let result = command.channelJSON(result)
            let named = naming(answer, in: result)
            var printed = named ?? result
            if let text = note, case .object(var fields) = printed, fields["note"] == nil {
                fields["note"] = .string(text)
                printed = .object(fields)
                note = nil
            }
            output(jsonText(printed))
            if named == nil || answer.mac == nil { report(prefix + who) }
        } else {
            if let lines = command.channelText(answer) {
                lines.forEach(output)
            } else {
                output(jsonText(result))
            }
            report(prefix + who)
        }
        for note in command.channelNotes(answer) { report(prefix + note) }
        if let note { report(prefix + note) }
        if let ignored = answer.ignored, !ignored.isEmpty {
            let names = ignored.map { "`\($0)`" }.joined(separator: ", ")
            report("\(prefix)Batty on \(answer.mac ?? "the Mac showing this terminal") doesn't know \(names) and skipped \(ignored.count == 1 ? "it" : "them")")
        }
        let code = command.channelExitCode(answer)
        if code != 0 { throw ExitCode(code) }
    }

    /// The version of the Batty showing the terminal, when it asks the user before it shows one. Belfry
    /// knows it, so no Mac is asked.
    private static func askingVersion(context: BelfryTerminalContext, belfry: (any BelfryLocalClient)?) -> String? {
        guard case .success(let controller)? = belfry?.controller(of: context.terminalID) else { return nil }
        return ChannelAnswer.versionThatAsks(controller.app)
    }

    /// Sends one verb and returns its answer, for a command that does more than print it. The
    /// arguments are the command's own, so they fit.
    static func exchange(
        verb: ChannelVerb, args: [String: ChannelJSON], without: String?, context: BelfryTerminalContext,
        transport: any RemoteChannelTransport, wait: RemoteChannelWaitNotice, waitingText: String
    ) -> Result<ChannelAnswer, Failure> {
        let request = ChannelRequest(verb: verb.rawValue, args: args, cli: resolveAppVersion())
        guard let body = try? request.encoded() else { return .failure(unreadable(verb)) }
        return wait.whileWaiting(for: verb, saying: waitingText) {
            send(body, id: request.id, verb: verb, limit: limit(for: verb), total: limit(for: verb) + receiveTime,
                 context: context, transport: transport, without: without)
        }
    }

    /// Asks which verbs the Batty showing the terminal takes.
    static func hello(context: BelfryTerminalContext, transport: any RemoteChannelTransport, limit: Duration, total: Duration) -> Result<ChannelAnswer, Failure> {
        let request = ChannelRequest(verb: ChannelVerb.hello.rawValue, cli: resolveAppVersion())
        guard let body = try? request.encoded() else { return .failure(unreadable(.hello)) }
        return send(body, id: request.id, verb: .hello, limit: limit, total: total, context: context, transport: transport, without: nil)
    }

    /// Lists every outcome, so that a new one needs a decision here.
    private static func allowsTerminalRoute(after outcome: RemoteChannelOutcome) -> Bool {
        switch outcome {
        // For `noAnswer`, Belfry never told that Batty to proceed, and Batty acts only then.
        case .hostLacksChannel, .clientLacksChannel, .noClient, .unreachable, .unsafeSocket, .notPermitted, .refused, .noAnswer: true
        case .pending, .unknown, .answer: false
        // Nothing was done, but another route would defeat the limit or the refusal.
        case .limited, .declined: false
        }
    }

    private static func limit(for verb: ChannelVerb) -> Duration {
        verb.kind == .tell ? tellLimit : askLimit
    }

    private static func send(
        _ body: Data, id: UUID, verb: ChannelVerb, limit: Duration, total: Duration,
        context: BelfryTerminalContext, transport: any RemoteChannelTransport, without: String?
    ) -> Result<ChannelAnswer, Failure> {
        let result: Result<ChannelAnswer, Failure>
        switch transport.send(body, for: context, limit: limit, total: total) {
        case .answer(let data): result = read(data, id: id, verb: verb)
        case let outcome:
            var failure = failure(for: outcome, verb: verb, host: context.hostLabel, without: without)
            failure.allowsTerminalRoute = allowsTerminalRoute(after: outcome)
            result = .failure(failure)
        }
        switch result {
        case .success: logger.notice("send: \(verb.rawValue, privacy: .public) -> ok")
        case .failure(let failure): logger.notice("send: \(verb.rawValue, privacy: .public) -> \(failure.status, privacy: .public)")
        }
        return result
    }

    private static func read(_ data: Data, id: UUID, verb: ChannelVerb) -> Result<ChannelAnswer, Failure> {
        guard let answer = try? ChannelAnswer.decode(data), answer.id == id else { return .failure(unreadable(verb)) }
        guard let problem = answer.problem(verb: verb) else { return .success(answer) }
        return .failure(Failure(
            status: answer.status.rawValue,
            exitCode: exitCode(for: answer.status, verb: verb),
            message: problem, detail: answer.message, field: answer.field, mac: answer.mac, app: answer.app,
            allowsTerminalRoute: answer.status == .unsupported))
    }

    private static func exitCode(for status: ChannelStatus, verb: ChannelVerb) -> Int32 {
        switch status {
        case .waiting: XPCExitCode.awaitingUser
        // As when that Batty takes no requests at all: asking again can't help.
        case .unsupported where verb == .terminalShow || verb == .tabNew || verb == .sessionNew || verb == .paneSplit: ExitCode.failure.rawValue
        default: XPCExitCode.requestFailed
        }
    }

    private static func unreadable(_ verb: ChannelVerb) -> Failure {
        let status = ChannelStatus(rawValue: "unreadable")
        return Failure(
            status: status.rawValue, exitCode: XPCExitCode.requestFailed,
            message: ChannelAnswer(id: nil, status: status).problem(verb: verb) ?? status.rawValue)
    }

    static func failure(for outcome: RemoteChannelOutcome, verb: ChannelVerb, host: String, without: String?) -> Failure {
        let instead = without.map { " \($0)" } ?? ""
        let changes = verb.kind != .tell
        let maybe = verb == .projectCreate ? " \(UnansweredText.mayHaveBeenDone) \(ChannelAnswer.projectListShowsIt)"
            : verb == .notify ? " \(UnansweredText.notificationMayHaveBeenShown)"
            : changes || verb == .paneClose ? " \(UnansweredText.mayHaveBeenDone)" : ""
        switch outcome {
        case .answer:
            return unreadable(verb)
        case .noClient:
            return Failure(status: "noClient", exitCode: XPCExitCode.appUnavailable, message: "No Batty controls this terminal.")
        case .unreachable:
            return Failure(status: "unreachable", exitCode: XPCExitCode.appUnavailable, message: "Belfry on \(host) isn't answering.")
        case .unsafeSocket:
            return Failure(
                status: "unsafeSocket", exitCode: ExitCode.failure.rawValue,
                message: "Batty doesn't trust Belfry's socket on \(host), so nothing was sent: another user owns it or its folder, or can write to the folder.")
        case .noAnswer:
            return Failure(
                status: "noAnswer", exitCode: XPCExitCode.sessionTerminated,
                message: "The Batty showing this terminal didn't answer." + (changes ? " It didn't take the request in time, so nothing was done." : ""))
        case .pending:
            return Failure(
                status: "pending", exitCode: XPCExitCode.sessionTerminated,
                message: "The Batty showing this terminal got the request but didn't answer." + maybe)
        case .unknown:
            return Failure(
                status: "unknown", exitCode: XPCExitCode.sessionTerminated,
                message: "No answer came back, so it isn't known whether the Batty showing this terminal got the request." + maybe)
        case .declined:
            return Failure(status: "declined", exitCode: XPCExitCode.requestFailed, message: "Declined on the Mac showing this terminal.")
        case .refused(let reason):
            return Failure(
                status: "refused", exitCode: ExitCode.failure.rawValue,
                message: "Belfry on \(host) refused the request: \(text(for: reason)).")
        case .limited(anotherIsPending: true, let seconds):
            return Failure(
                status: "limited", exitCode: XPCExitCode.remoteLimitReached,
                message: "Another request from this terminal is waiting. Try again when it is answered.", retryAfterSeconds: seconds)
        case .limited(anotherIsPending: false, let seconds):
            return Failure(
                status: "limited", exitCode: XPCExitCode.remoteLimitReached,
                message: "Too many requests from this terminal; try again \(seconds.map { "in \($0) s" } ?? "later").", retryAfterSeconds: seconds)
        case .hostLacksChannel:
            return Failure(
                status: "hostLacksChannel", exitCode: ExitCode.failure.rawValue,
                message: "Belfry on \(host) can't pass requests to Batty (it lacks client.requests). Update it.\(instead)")
        case .clientLacksChannel(let app):
            return Failure(
                status: "clientLacksChannel", exitCode: ExitCode.failure.rawValue,
                message: clientLacksChannel(app: app) + instead)
        case .notPermitted:
            return Failure(
                status: "notPermitted", exitCode: ExitCode.failure.rawValue,
                message: "Belfry on \(host) doesn't take this command as part of this terminal, so it can't pass the request on. Run it from inside the terminal, not from a process that outlived its parent.")
        }
    }

    private static func text(for reason: RemoteChannelOutcome.RefusedReason) -> String {
        switch reason {
        case .terminalEnded: "this terminal has ended"
        case .unknownTerminal: "it doesn't know this terminal"
        case .wrongSecret: "it doesn't accept this terminal's secret"
        case .invalidRequest: "it can't read the request"
        case .tooLarge: "the request is too large"
        }
    }

    private static func clientLacksChannel(app: String?) -> String {
        let name = app.map { String(ChannelText.clean($0).unicodeScalars.prefix(ChannelLimits.clientName)) } ?? ""
        let parts = name.split(separator: "/", maxSplits: 1)
        guard name.isEmpty || parts.first == "Batty" else {
            return "\(name) is showing this terminal and can't take requests for Batty. Open the terminal in Batty."
        }
        let version = parts.count == 2 ? " \(parts[1])" : ""
        return "Batty\(version) on the Mac showing this terminal can't take requests (it lacks \(ChannelLimits.token)). Update it. If it is up to date, close this Tab there and open the terminal again."
    }

    // MARK: - JSON

    /// `result` with `answeredBy` added, or nil when it has no room for the key.
    private static func naming(_ answer: ChannelAnswer, in result: ChannelJSON) -> ChannelJSON? {
        guard case .object(var fields) = result, fields["answeredBy"] == nil,
              let by = answeredBy(mac: answer.mac, app: answer.app)
        else { return nil }
        fields["answeredBy"] = by
        return .object(fields)
    }

    static func answeredBy(mac: String?, app: String?) -> ChannelJSON? {
        var fields: [String: ChannelJSON] = [:]
        fields["mac"] = mac.map { .string($0) }
        fields["app"] = app.map { .string($0) }
        return fields.isEmpty ? nil : .object(fields)
    }

    static func json(for failure: Failure) -> ChannelJSON {
        var fields: [String: ChannelJSON] = [
            "status": .string(failure.status),
            "message": .string(failure.message),
            "exitCode": .int(Int(failure.exitCode)),
        ]
        fields["field"] = failure.field.map { .string($0) }
        fields["retryAfterSeconds"] = failure.retryAfterSeconds.map { .int($0) }
        fields["answeredBy"] = answeredBy(mac: failure.mac, app: failure.app)
        return .object(fields)
    }

    static func jsonText(_ json: ChannelJSON) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(json)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
