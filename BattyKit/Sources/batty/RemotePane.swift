// RemotePane.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Darwin
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemotePane")

/// A `pane` verb that works on terminals of the server when it runs in a remote terminal. It never
/// reaches `run()` there, so no failure can end at the server's own Batty.
protocol RemotePaneCommand: ParsableCommand {
    nonisolated func run(in remote: RemotePane) throws
}

/// What `RemotePane` needs from outside the process.
nonisolated struct RemotePaneTools {
    var client: any BelfryLocalClient
    /// This program, which the new terminal starts as its gate.
    var executable: String
    var currentDirectory: String
    /// What a Pane without a command is called.
    var shellName: String
    var makeID: () -> UUID = UUID.init
    var pause: (Duration) -> Void
    var now: () -> ContinuousClock.Instant
    var interrupts: RemotePaneInterrupts
    var servers: RemoteServerTools

    /// Nil when the environment has no way to Belfry.
    static func live(environment: [String: String]) -> RemotePaneTools? {
        guard let client = BelfryLocalSocket.make(environment: environment),
              let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { return nil }
        return RemotePaneTools(
            client: client, executable: executable, currentDirectory: FileManager.default.currentDirectoryPath,
            shellName: (PaneGate.shell(environment: environment) as NSString).lastPathComponent,
            pause: pauseThread, now: { .now }, interrupts: .live, servers: .live)
    }

    static func pauseThread(_ duration: Duration) {
        usleep(useconds_t(duration / .microseconds(1)))
    }
}

/// Ctrl-C and the like, which must not leave a terminal behind that nobody was shown.
nonisolated struct RemotePaneInterrupts {
    /// Calls the closure, on another thread, with the exit code for a signal. The result stops that.
    var watch: (@escaping @Sendable (Int32) -> Void) -> () -> Void
    var exit: @Sendable (Int32) -> Void

    static var live: RemotePaneInterrupts { RemotePaneInterrupts(
        watch: { handler in
            let queue = DispatchQueue(label: "co.sstools.batty.cli.interrupts")
            let sources = [SIGINT, SIGTERM, SIGHUP].map { number in
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
                source.setEventHandler { handler(128 + number) }
                source.resume()
                return (number, source)
            }
            return {
                for (number, source) in sources {
                    source.cancel()
                    signal(number, SIG_DFL)
                }
            }
        },
        exit: { _exit($0) }) }
}

nonisolated struct RemotePane {
    /// Belfry's name for a create in the name of the Mac that opened the calling terminal.
    static let createAsParent = "local.createAsParent"
    static let without = "Or run `belfry create --as-parent -- <command>` and ask the user to choose Window > Show Remote Terminals in Batty on their Mac."

    let context: BelfryTerminalContext
    let tools: RemotePaneTools
    let channel: any RemoteChannelTransport
    let wait: RemoteChannelWaitNotice
    let output: (String) -> Void
    let report: (String) -> Void

    var client: any BelfryLocalClient { tools.client }

    // MARK: - Failures

    func fail(_ message: String, status: String = "refused", exitCode: Int32 = ExitCode.failure.rawValue, json: Bool) -> ExitCode {
        fail(RemoteChannelClient.Failure(status: status, exitCode: exitCode, message: message), json: json)
    }

    func fail(_ failure: RemoteChannelClient.Failure, json: Bool) -> ExitCode {
        report("batty: \(failure.message)")
        if json { output(RemoteChannelClient.jsonText(RemoteChannelClient.json(for: failure))) }
        return ExitCode(failure.exitCode)
    }

    func failure(_ failure: BelfryCallFailure, opening noun: String = "Pane") -> RemoteChannelClient.Failure {
        switch failure {
        case .unreachable, .noReply:
            return RemoteChannelClient.failure(for: .unreachable, verb: .terminalShow, host: context.hostLabel, without: nil)
        case .unsafeSocket:
            return RemoteChannelClient.failure(for: .unsafeSocket, verb: .terminalShow, host: context.hostLabel, without: nil)
        case .refused(let status, let code, let limit, let seconds):
            let host = context.hostLabel
            if status == 429 {
                let message = code == "limit_reached"
                    ? "Belfry on \(host) runs as many terminals\(limit.map { " (\($0))" } ?? "") as it allows. Close some first."
                    : "Too many new terminals; try again \(seconds.map { "in \($0) s" } ?? "later")."
                return .init(status: "limited", exitCode: XPCExitCode.remoteLimitReached, message: message, retryAfterSeconds: seconds)
            }
            if code == "not_in_terminal" {
                return RemoteChannelClient.failure(for: .notPermitted, verb: .terminalShow, host: host, without: nil)
            }
            let message = status == 409
                ? "Belfry on \(host) can't open a \(noun) from this terminal, because no paired Mac opened it."
                : "Belfry on \(host) refused the request (\(status))."
            return .init(status: "refused", exitCode: ExitCode.failure.rawValue, message: message)
        }
    }

    // MARK: - Split, new Tab and new Session

    /// Where the new terminal is shown.
    enum Place: Equatable {
        case right, down
        /// The last Tab of the Pane.
        case tab(isBackground: Bool)
        case session
    }

    /// `pane split`, `tab new` or `new`: they differ only in the place.
    struct Split {
        var command: String?
        var cwd: String?
        var place: Place
        /// Nil without `--wait`.
        var waitSeconds: Double?
        var notify = false
        /// Beside this Pane, or in it, instead of this terminal's.
        var pane: String?
        var json: Bool
        /// Why the options can't be used here.
        var problem: String?
        /// Runs instead of `command`, which is then only shown.
        var server: ServerRun?
        /// Beside the Pane's own.
        var labels: [String: String] = [:]
        /// In every JSON reply about the new terminal.
        var fields: [String: ChannelJSON] = [:]

        /// What to do when Batty or Belfry can't show it.
        var without: String { server == nil ? RemotePane.without : RemoteServer.without }
        /// What opens, in texts.
        var noun: String {
            switch place {
            case .right, .down: "Pane"
            case .tab: "Tab"
            case .session: "Session"
            }
        }
        /// How `pane wait`, `pane state` name it.
        var idFlag: String { noun == "Pane" ? "--pane" : "--tab" }
        /// After a Batty that doesn't know the verb was named.
        var updateHint: String {
            switch place {
            case .right, .down: ""
            case .tab: " Update it there, or use `pane split`."
            case .session: " Update it there."
            }
        }

        /// `pane` is the id that goes out.
        func request(for id: String, pane: String?) -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
            var (verb, args) = request(for: id)
            args["pane"] = pane.map(RemoteChannelEdit.oneID)
            return (verb, args)
        }

        private func request(for id: String) -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
            let reason = ChannelJSON.string(command == nil ? "A new shell for you." : "The command starts when you can type in the \(noun).")
            let ids = ChannelJSON.array([.string(id)])
            return switch place {
            case .right: (.terminalShow, ["ids": ids, "placement": .string("right"), "reason": reason])
            case .down: (.terminalShow, ["ids": ids, "placement": .string("down"), "reason": reason])
            case .tab(let isBackground): (.tabNew, ["ids": ids, "background": .bool(isBackground), "reason": reason])
            case .session: (.sessionNew, ["ids": ids, "reason": reason])
            }
        }
    }

    static func commandProblem(_ command: String?) -> String? {
        guard let command else { return nil }
        if let refusal = LaunchCommandRule.refusal(command) { return refusal }
        if startsBelfryAttach(command) {
            return "`belfry attach` only starts a terminal on another machine, with `--new`. To show one that already runs on this server, use `\(ServiceNames.current.cliCommandName) terminal show <id> --split right`, or without `--split` for a Tab; `belfry list` has the ids."
        }
        guard command.unicodeScalars.count > ChannelPane.commandLimit else { return nil }
        return "--command can have \(ChannelPane.commandLimit) characters in a remote terminal; put it in a script file and run that"
    }

    /// Only as the command itself: in a longer line it may be meant. With `--new` it is: that starts
    /// a terminal on another machine, and without it Belfry refuses the command anyway.
    private static func startsBelfryAttach(_ command: String) -> Bool {
        let words = command.split(whereSeparator: \.isWhitespace)
        guard words.count > 1, words[1] == "attach", !words.contains("--new"), let program = words[0].split(separator: "/").last else { return false }
        return program == "belfry" || program == "belfry-beta"
    }

    func split(_ split: Split) throws {
        try open(split) { opened in
            // With `--json` the wait prints everything as one object at its end.
            if split.waitSeconds == nil || !split.json { printID(opened.id.uuidString, split: split, answer: opened.answer, shown: opened.shown, message: opened.watches) }
            if let watches = opened.watches { report("batty: \(watches)") }
            if let seconds = split.waitSeconds { try follow(split: split, id: opened.id, seconds: seconds, answer: opened.answer) }
        }
    }

    /// A terminal that the user has now.
    struct Opened {
        var id: UUID
        var answer: ChannelAnswer
        var shown: ChannelTerminalsShown.Terminal
        /// Why it doesn't start yet.
        var watches: String?
    }

    /// Makes the terminal and has it shown, or reports why not and throws. Ctrl-C ends `then` with
    /// the usual exit code, and the terminal stays.
    func open(_ split: Split, then: (Opened) throws -> Void) throws {
        if let problem = split.problem ?? Self.commandProblem(split.command) { throw fail(problem, json: split.json) }
        var folder: String?
        if let cwd = split.cwd {
            switch WorkingDirectoryArgument.resolve(cwd, currentDirectory: tools.currentDirectory) {
            case .success(let path): folder = path
            case .failure(let error): throw fail(error.message, json: split.json)
            }
        }
        let target = try place(split.pane, json: split.json)
        try checkSupport(without: split.without, json: split.json)

        let uuid = tools.makeID()
        let id = uuid.uuidString
        let withdrawal = Withdrawal(id: id, client: client, exit: tools.interrupts.exit)
        let unwatch = tools.interrupts.watch { withdrawal.interrupt($0) }
        defer { unwatch() }

        let create = BelfryCreate(
            id: id,
            arguments: [tools.executable, PaneGateCommand.name] + (split.notify ? ["--notify"] : []) + (split.command.map { ["--command=\($0)"] } ?? [])
                + (split.server.map { ["--server=\($0.json)"] } ?? []),
            environment: [:],
            workingDirectory: folder ?? sourceFolder(of: target),
            displayName: split.command ?? tools.shellName,
            labels: split.labels.merging([ChannelPane.label: (split.command == nil ? ChannelPane.Kind.shell : .command).rawValue]) { $1 })
        try withdrawal.begin()
        let created = client.create(create)
        logger.notice("split: create -> \(String(describing: created), privacy: .public)")
        if case .failure(let problem) = created {
            guard problem == .noReply else {
                try withdrawal.finish()
                var failure = failure(problem, opening: split.noun)
                failure.message += " Nothing was opened."
                throw fail(failure, json: split.json)
            }
            try withdrawal.created()
            throw try giveUp(
                .init(status: "unknown", exitCode: XPCExitCode.sessionTerminated,
                      message: "Belfry on \(context.hostLabel) didn't say whether it started the \(split.noun)'s terminal."),
                id: id, withdrawal: withdrawal, split: split)
        }
        try withdrawal.created()

        let request = split.request(for: id, pane: target)
        let answer = RemoteChannelClient.exchange(
            verb: request.verb, args: request.args,
            without: split.without, context: context, transport: channel, wait: wait,
            waitingText: "batty: waiting for the Batty showing this terminal. Ctrl-C withdraws the \(split.noun).")
        switch answer {
        case .success(let answer):
            try then(finish(answer, id: uuid, withdrawal: withdrawal, split: split))
        case .failure(let failure) where failure.status == ChannelStatus.waiting.rawValue:
            try withdrawal.finish()
            printID(id, split: split, status: failure.status)
            report("batty: The user hasn't decided yet. If they allow it in the next \(PaneGate.limitMinutes) minutes, it starts then. `\(cli) pane wait \(split.idFlag) \(id)` waits for it; `\(cli) pane close --pane \(id)` withdraws it.")
            throw ExitCode(XPCExitCode.awaitingUser)
        case .failure(let failure) where ["pending", "unknown", "unreadable"].contains(failure.status):
            try withdrawal.finish()
            throw unknownOutcome(id, split: split)
        case .failure(var failure):
            explainPane(&failure)
            if failure.status == ChannelStatus.unsupported.rawValue { failure.message += split.updateHint }
            throw try giveUp(failure, id: id, withdrawal: withdrawal, split: split)
        }
    }

    /// `--pane` as it is sent, or nil without it. A terminal that this one didn't open is refused here;
    /// Belfry doesn't know the id of a view or one from `list`, so Batty decides about those.
    private func place(_ given: String?, json: Bool) throws -> String? {
        guard let given else { return nil }
        guard let id = RemoteChannelEdit.paneID(given) else { throw fail("invalid --pane id: \(given)", json: json) }
        if id == context.terminalID { return id }
        if case .success(let terminals) = client.terminals(), let terminal = terminals.first(where: { $0.id == id }),
           terminal.parent != context.terminalID || terminal.labels[ChannelPane.label] == nil {
            throw fail(Self.notOurs, status: "notFound", exitCode: XPCExitCode.requestFailed, json: json)
        }
        return id
    }

    /// A Batty before 1.6.11 refuses the field, and a newer one an id that isn't this terminal's to use.
    private func explainPane(_ failure: inout RemoteChannelClient.Failure) {
        guard failure.status == ChannelStatus.invalid.rawValue, failure.field == "pane" else { return }
        failure.message += " Either \(Self.notOurs), or that Batty needs an update to take `--pane` from here."
    }

    // MARK: - Views

    static let withoutView = "Or ask the user to choose Pane > Open View in Batty on their Mac."

    /// `pane split --view`: a view of this server beside this terminal. No terminal is made.
    struct ViewSplit {
        var kind: PaneContentKind
        var isDown: Bool
        /// As typed; relative to the current folder here.
        var path: String?
        var isUnique: Bool
        /// Beside this Pane instead of this terminal's.
        var pane: String?
        var pid: Int32?
        var predicate: String?
        var level: LogsQueryLevel?
        var json: Bool
        /// Why the options can't be used here.
        var problem: String?

        /// `folder` is what Git Status shows.
        func arguments(folder: String?, pane: String?) -> [String: ChannelJSON] {
            var args: [String: ChannelJSON] = [
                "view": .string(kind.rawValue),
                "direction": .string((isDown ? ChannelPaneSplit.Direction.vertical : .horizontal).rawValue),
            ]
            if isUnique { args["unique"] = .bool(true) }
            args["path"] = folder.map { .string($0) }
            args["pane"] = pane.map(RemoteChannelEdit.oneID)
            args["pid"] = pid.map { .int(Int($0)) }
            args["predicate"] = predicate.map { .string($0) }
            args["level"] = level.map { .string($0.rawValue) }
            return args
        }
    }

    func openView(_ view: ViewSplit) throws {
        if let problem = view.problem { throw fail(problem, json: view.json) }
        if let predicate = view.predicate, let problem = LogsPaneOptions.ruleError(predicate: predicate, level: view.level ?? .default) {
            throw fail(problem, exitCode: ExitCode.validationFailure.rawValue, json: view.json)
        }
        let target = try place(view.pane, json: view.json)
        let folder = view.kind != .gitStatus ? nil
            : view.path.map { PathArgument.absolute($0, currentDirectory: tools.currentDirectory) } ?? sourceFolder(of: target)
        let args = view.arguments(folder: folder, pane: target)
        do {
            _ = try ChannelRequest.validate(ChannelRequest(verb: ChannelVerb.paneSplit.rawValue, args: args).encoded())
        } catch {
            throw fail("\(error.field.map { "`--\($0)`" } ?? "the request") can't be sent to the Batty showing this terminal", json: view.json)
        }
        let answer = RemoteChannelClient.exchange(
            verb: .paneSplit, args: args, without: Self.withoutView, context: context, transport: channel, wait: wait,
            waitingText: "batty: waiting for the Batty showing this terminal. Ctrl-C withdraws the request.")
        switch answer {
        case .failure(var failure):
            explainPane(&failure)
            if failure.status == ChannelStatus.unsupported.rawValue { failure.message += " Update it there." }
            throw fail(failure, json: view.json)
        case .success(let answer):
            guard let pane = answer.result(as: ChannelPaneCreated.self) else {
                throw fail("It isn't known whether the view opened.", status: "unknown", exitCode: XPCExitCode.sessionTerminated, json: view.json)
            }
            if view.json {
                var fields: [String: ChannelJSON] = ["paneID": .string(pane.paneID.uuidString), "created": .bool(pane.created)]
                fields["answeredBy"] = RemoteChannelClient.answeredBy(mac: answer.mac, app: answer.app)
                output(RemoteChannelClient.jsonText(.object(fields)))
            } else {
                output(pane.paneID.uuidString)
            }
            if !pane.created { report("batty: --unique matched an existing pane; nothing created") }
        }
    }

    private var cli: String { ServiceNames.current.cliCommandName }

    /// Before anything is created: an older Belfry would start a terminal of its own instead of the
    /// Mac's, and an older Batty would never be asked.
    private func checkSupport(without: String, json: Bool) throws {
        switch client.capabilities() {
        case .failure(let problem): throw fail(failure(problem), json: json)
        case .success(let capabilities):
            guard capabilities.contains(Self.createAsParent) else {
                throw fail("Belfry on \(context.hostLabel) can't start a terminal for the Mac that opened this one. Update it.",
                           status: "hostLacksCreateAsParent", json: json)
            }
        }
        switch client.controller(of: context.terminalID) {
        case .failure(let problem): throw fail(failure(problem), json: json)
        case .success(let controller):
            let outcome: RemoteChannelOutcome? = !controller.controlled ? .noClient
                : controller.accepts.contains(ChannelLimits.token) ? nil : .clientLacksChannel(app: controller.app)
            guard let outcome else { return }
            throw fail(RemoteChannelClient.failure(for: outcome, verb: .terminalShow, host: context.hostLabel, without: without), json: json)
        }
    }

    /// As locally: where the shell of the Pane that is split is now, not where the caller is. Without
    /// one there, as in a view, this terminal's.
    private func sourceFolder(of pane: String?) -> String {
        guard case .success(let terminals) = client.terminals(),
              let folder = [pane, context.terminalID].lazy.compactMap({ id in terminals.first { $0.id == id }?.workingDirectory }).first,
              case .success(let path) = WorkingDirectoryArgument.resolve(folder, currentDirectory: tools.currentDirectory)
        else { return tools.currentDirectory }
        return path
    }

    private func finish(_ answer: ChannelAnswer, id uuid: UUID, withdrawal: Withdrawal, split: Split) throws -> Opened {
        let id = uuid.uuidString
        guard let shown = answer.result(as: ChannelTerminalsShown.self)?.terminals.first(where: { $0.terminalID == id }) else {
            try withdrawal.finish()
            throw unknownOutcome(id, split: split)
        }
        guard shown.tabID != nil else {
            throw try giveUp(
                .init(status: shown.reason ?? "notShown", exitCode: XPCExitCode.requestFailed,
                      message: "The \(split.noun) wasn't opened: \(shown.message ?? "Batty didn't say why")", mac: answer.mac, app: answer.app),
                id: id, withdrawal: withdrawal, split: split)
        }
        try withdrawal.finish()
        let watches = shown.role == "controller" ? nil
            : "the \(split.noun) can only watch for now; \(split.command == nil ? "the shell" : "the command") starts when the user clicks Take Control there"
        return Opened(id: uuid, answer: answer, shown: shown, watches: watches)
    }

    private func printID(_ id: String, split: Split, answer: ChannelAnswer? = nil, status: String? = nil, shown: ChannelTerminalsShown.Terminal? = nil,
                         message: String? = nil) {
        guard split.json else {
            // Two lines, as locally.
            if let session = shown?.sessionID { output(session.uuidString) }
            return output(id)
        }
        var fields = createdFields(id, answer: answer).merging(split.fields) { $1 }
        if split.server != nil { fields["serverID"] = .string(id) }
        fields["role"] = shown?.role.map { .string($0) }
        fields["sessionID"] = shown?.sessionID.map { .string($0.uuidString) }
        fields["focused"] = shown?.focused.map { .bool($0) }
        // `batty mcp` gives an agent only this, not stderr.
        fields["message"] = message.map { .string($0) }
        fields["status"] = status.map { .string($0) }
        output(RemoteChannelClient.jsonText(.object(fields)))
    }

    private func createdFields(_ id: String, answer: ChannelAnswer?) -> [String: ChannelJSON] {
        var fields: [String: ChannelJSON] = [
            "paneID": .string(id), "tabID": .string(id), "terminalID": .string(id), "created": .bool(true),
        ]
        fields["answeredBy"] = RemoteChannelClient.answeredBy(mac: answer?.mac, app: answer?.app)
        return fields
    }

    private static func notStarted(in noun: String) -> String {
        "not started after \(Int(CommandWaitDefaults.startTimeoutSeconds)) seconds: the user can't type in the \(noun) yet; it starts when they click Take Control"
    }

    /// `--wait`. The user has the Pane or Tab by now, so nothing that happens here ends the command.
    private func follow(split: Split, id: UUID, seconds: Double, answer: ChannelAnswer) throws {
        var fields = createdFields(id.uuidString, answer: answer)
        var result: CommandWaitResult?
        let outcome: (status: Int32, message: String?)
        switch follow(id, seconds: seconds, startSeconds: CommandWaitDefaults.startTimeoutSeconds) {
        case .ended(.shellNotReady, _, _):
            result = .shellNotReady
            outcome = (XPCExitCode.waitIncomplete, Self.notStarted(in: split.noun))
        case .ended(let ended, let code, _):
            result = ended
            fields["exitCode"] = code.map { .int($0) }
            outcome = CommandWaitCLI.exit(for: ended, exitCode: code, timeoutSeconds: seconds)
        case .notFound, .isShell:
            result = .tabClosed
            outcome = CommandWaitCLI.exit(for: .tabClosed, exitCode: nil, timeoutSeconds: seconds)
        case .failed(let problem):
            fields["status"] = .string(failure(problem).status)
            outcome = (XPCExitCode.waitIncomplete, "Belfry on \(context.hostLabel) doesn't answer, so it isn't known whether the command has ended")
        }
        fields["waitResult"] = result.map { .string($0.rawValue) }
        if split.json { output(RemoteChannelClient.jsonText(.object(fields))) }
        if let message = outcome.message { report("batty: \(message)") }
        if outcome.status != 0 { throw ExitCode(outcome.status) }
    }

    private func unknownOutcome(_ id: String, split: Split) -> ExitCode {
        printID(id, split: split, status: "unknown")
        report("batty: It isn't known whether the \(split.noun) opened. \(split.command == nil ? "The shell" : "The command") starts only if the user can type in it. `\(cli) pane state \(split.idFlag) \(id)` says whether it did.")
        return ExitCode(XPCExitCode.sessionTerminated)
    }

    /// Nobody was shown the terminal, so it goes.
    private func giveUp(_ failure: RemoteChannelClient.Failure, id: String, withdrawal: Withdrawal, split: Split) throws -> ExitCode {
        try withdrawal.finish()
        var failure = failure
        if let last = failure.message.last, !".!?".contains(last) { failure.message += "." }
        switch client.end(id) {
        case .success:
            if split.command != nil { failure.message += " The command wasn't run." }
        case .failure:
            failure.message += " Terminal \(id) is still there; it ends by itself within \(PaneGate.limitMinutes) minutes without running \(split.command == nil ? "a shell" : "the command")."
        }
        return fail(failure, json: split.json)
    }

    /// Ends the terminal when the user or the caller interrupts the split. A signal that comes while
    /// the terminal is being made waits for Belfry's reply: ended before that, it would stay.
    private final class Withdrawal: @unchecked Sendable {
        private enum Phase { case idle, creating, created, finished }

        private let id: String
        private let client: any BelfryLocalClient
        private let exit: @Sendable (Int32) -> Void
        private let lock = NSLock()
        private var phase = Phase.idle
        private var interruption: Int32?

        init(id: String, client: any BelfryLocalClient, exit: @escaping @Sendable (Int32) -> Void) {
            (self.id, self.client, self.exit) = (id, client, exit)
        }

        func interrupt(_ code: Int32) {
            lock.withLock {
                guard interruption == nil else { return }
                interruption = code
                guard phase != .creating else { return }
                if phase == .created { _ = client.end(id) }
                exit(code)
            }
        }

        func begin() throws { try move(to: .creating) }

        func created() throws {
            try lock.withLock {
                phase = .created
                guard let interruption else { return }
                _ = client.end(id)
                exit(interruption)
                throw ExitCode(interruption)
            }
        }

        func finish() throws { try move(to: .finished) }

        private func move(to next: Phase) throws {
            try lock.withLock {
                if let interruption {
                    exit(interruption)
                    throw ExitCode(interruption)
                }
                phase = next
            }
        }
    }

    // MARK: - Wait, state, output and close

    static let notOurs = "no Pane or Tab with that id was opened from this terminal"
    /// Where Belfry has no such terminal: the id can also be of a view, which only Batty knows.
    static let noTerminal = notOurs + ". If it is a view, such as Git Status: that runs no command, so it has no state and no output."

    /// Only a Pane or Tab that this terminal opened. A program could otherwise read or end any terminal here.
    private func find(_ id: UUID, in terminals: [BelfryTerminal]) -> BelfryTerminal? {
        terminals.first { $0.id == id.uuidString && $0.parent == context.terminalID && $0.labels[ChannelPane.label] != nil }
    }

    private func isCommand(_ terminal: BelfryTerminal) -> Bool { terminal.labels[ChannelPane.label] == ChannelPane.Kind.command.rawValue }

    /// A Pane has one Tab here, with the same id. The ids of other terminals needn't be UUIDs; no
    /// Pane of this one has such an id.
    private func target(pane: String?, tab: String?, verb: String, json: Bool) throws -> UUID {
        let given = [pane, tab].compactMap { $0 }
        if given.allSatisfy(ChannelRequest.isTerminalID), given.contains(where: { UUID(uuidString: $0) == nil }) {
            throw fail(Self.notOurs, status: "notFound", exitCode: XPCExitCode.requestFailed, json: json)
        }
        switch PaneCommandTargetCLI.validate(pane: pane, tab: tab, verb: verb) {
        case .failure(let error): throw fail(error.message, json: json)
        case .success(let ids):
            guard let id = ids.paneID ?? ids.tabID, ids.tabID == nil || ids.tabID == id else {
                throw fail(Self.notOurs, status: "notFound", exitCode: XPCExitCode.requestFailed, json: json)
            }
            return id
        }
    }

    private func read(_ id: UUID, json: Bool) throws -> BelfryTerminal {
        try readIfKnown(id, json: json) ?? { throw fail(Self.noTerminal, status: "notFound", exitCode: XPCExitCode.requestFailed, json: json) }()
    }

    /// Nil when Belfry has no terminal with this id. Another's is refused.
    private func readIfKnown(_ id: UUID, json: Bool) throws -> BelfryTerminal? {
        switch client.terminals() {
        case .failure(let problem): throw fail(failure(problem), json: json)
        case .success(let terminals):
            if let terminal = find(id, in: terminals) { return terminal }
            guard terminals.contains(where: { $0.id == id.uuidString }) else { return nil }
            throw fail(Self.notOurs, status: "notFound", exitCode: XPCExitCode.requestFailed, json: json)
        }
    }

    private func fields(_ id: UUID, _ terminal: BelfryTerminal?) -> [String: ChannelJSON] {
        var fields: [String: ChannelJSON] = [
            "paneID": .string(id.uuidString), "tabID": .string(id.uuidString), "terminalID": .string(id.uuidString),
        ]
        if let terminal, isCommand(terminal) { fields["command"] = terminal.command.map { .string($0) } }
        return fields
    }

    private func commandState(of terminal: BelfryTerminal) -> (CommandRunStateName, exitCode: Int?) {
        switch terminal.state {
        case _ where !isCommand(terminal): (.none, nil)
        case .exited where !terminal.wasControlled: (.notRun, nil)
        case .exited(let code): (.exited, code)
        case .running, .unknown: (terminal.wasControlled ? .running : .pending, nil)
        }
    }

    func state(pane: String?, tab: String?, json: Bool) throws {
        let id = try target(pane: pane, tab: tab, verb: "pane state", json: json)
        let terminal = try read(id, json: json)
        let (state, exitCode) = commandState(of: terminal)
        if json {
            var fields = fields(id, terminal)
            fields["state"] = .string(state.rawValue)
            fields["exitCode"] = exitCode.map { .int($0) }
            return output(RemoteChannelClient.jsonText(.object(fields)))
        }
        output(PaneStateCLI.line(
            for: PaneStateReply(sessionID: id, paneID: id, tabID: id, state: state, exitCode: exitCode), calendar: .current, locale: .current))
    }

    func readOutput(pane: String?, tab: String?, tail: Int?, json: Bool) throws {
        let id = try target(pane: pane, tab: tab, verb: "pane output", json: json)
        if let message = PaneOutputCommand.tailError(tail) { throw fail(message, json: json) }
        // Before the output, so that what an ended command printed is all there.
        let terminal = try read(id, json: json)
        let read: BelfryOutput
        // All that Belfry gives: blank lines at the end and the gate's lines don't count for `tail`.
        switch client.output(of: id.uuidString, lines: PaneOutputLimits.maximumLines) {
        case .success(let output): read = output
        case .failure(.refused(status: 404, _, _, _)):
            throw fail(Self.noTerminal, status: "notFound", exitCode: XPCExitCode.requestFailed, json: json)
        case .failure(let problem): throw fail(failure(problem), json: json)
        }
        let tail = tail ?? PaneOutputLimits.defaultLines
        let (lines, isCut) = CommandOutputTail.lines(
            from: printed(read, in: terminal), tail: tail, maxBytes: PaneOutputLimits.maximumBytes, stripHeldFooter: false)
        guard json else {
            if !lines.isEmpty { output(lines.joined(separator: "\n")) }
            return
        }
        let (state, exitCode) = commandState(of: terminal)
        var fields = fields(id, nil)
        fields["state"] = .string(state.rawValue)
        fields["exitCode"] = exitCode.map { .int($0) }
        fields["lines"] = .array(lines.map { .string($0) })
        fields["truncated"] = .bool(isCut || read.truncated && lines.count < tail)
        output(RemoteChannelClient.jsonText(.object(fields)))
    }

    /// The text without control characters, and without what the gate said before the command started.
    private func printed(_ output: BelfryOutput, in terminal: BelfryTerminal) -> String {
        var text = String.UnicodeScalarView()
        text.append(contentsOf: output.text.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || $0.properties.generalCategory != .control })
        let lines = String(text).components(separatedBy: "\n")
        let notice = PaneGate.waitingNotice(for: isCommand(terminal) ? terminal.command ?? "" : nil)
        // The gate prints first, so with earlier output missing the same lines are the program's.
        guard !output.truncated, lines.starts(with: notice) else { return String(text) }
        return lines.dropFirst(notice.count).joined(separator: "\n")
    }

    static let waitPause = Duration.seconds(1)
    /// Many commands end soon, and `pane split --wait` starts with them.
    static let quickWaitPause = Duration.milliseconds(200)
    static let quickWaitTime = Duration.seconds(5)

    func wait(pane: String?, tab: String?, timeout: Double?, json: Bool) throws {
        let id = try target(pane: pane, tab: tab, verb: "pane wait", json: json)
        if let message = PaneWaitCommand.timeoutError(timeout) { throw fail(message, json: json) }
        let seconds = timeout ?? CommandWaitDefaults.timeoutSeconds
        switch follow(id, seconds: seconds) {
        case .failed(let problem): throw fail(failure(problem), json: json)
        case .notFound(let isListed): throw fail(isListed ? Self.notOurs : Self.noTerminal, status: "notFound", exitCode: XPCExitCode.requestFailed, json: json)
        case .isShell:
            throw fail("it runs a shell, not a command, so there is nothing to wait for", status: "noCommand",
                       exitCode: XPCExitCode.requestFailed, json: json)
        case .ended(let result, let code, let terminal):
            try end(result, code, id: id, terminal: terminal, seconds: seconds, json: json)
        }
    }

    private enum Followed {
        case ended(CommandWaitResult, exitCode: Int?, BelfryTerminal?)
        /// Belfry never said enough to know how the command is.
        case failed(BelfryCallFailure)
        /// `isListed`: Belfry has it, but this terminal didn't open it.
        case notFound(isListed: Bool)
        case isShell
    }

    /// Asks Belfry until the command ends. `seconds` count from the call, or with `startSeconds` from
    /// when somebody controls the terminal, which may take that long.
    private func follow(_ id: UUID, seconds: Double, startSeconds: Double? = nil) -> Followed {
        let called = tools.now()
        var started = startSeconds == nil ? called : nil
        var seen: BelfryTerminal?
        while true {
            var unanswered: BelfryCallFailure?
            switch client.terminals() {
            case .failure(.unsafeSocket): return .failed(.unsafeSocket)
            case .failure(let problem): unanswered = problem
            case .success(let terminals):
                guard let terminal = find(id, in: terminals) else {
                    return seen == nil ? .notFound(isListed: terminals.contains { $0.id == id.uuidString }) : .ended(.tabClosed, exitCode: nil, seen)
                }
                guard isCommand(terminal) else { return .isShell }
                seen = terminal
                if case .exited(let code) = terminal.state {
                    return terminal.wasControlled ? .ended(.exited, exitCode: code, terminal) : .ended(.notStarted, exitCode: nil, terminal)
                }
                if started == nil, terminal.wasControlled { started = tools.now() }
            }
            let now = tools.now()
            // While Belfry doesn't answer, the command may have started unseen.
            let limit = started == nil ? (startSeconds ?? 0) + (unanswered == nil ? 0 : seconds) : seconds
            let left = (started ?? called) + .seconds(limit) - now
            guard left > .zero else {
                if let unanswered, seen == nil || started == nil { return .failed(unanswered) }
                return .ended(started == nil ? .shellNotReady : .timedOut, exitCode: nil, seen)
            }
            let isQuick = startSeconds != nil && now - called < Self.quickWaitTime
            tools.pause(min(left, isQuick ? Self.quickWaitPause : Self.waitPause))
        }
    }

    private func end(_ result: CommandWaitResult, _ exitCode: Int?, id: UUID, terminal: BelfryTerminal?, seconds: Double, json: Bool) throws {
        if json {
            var fields = fields(id, terminal)
            fields["waitResult"] = .string(result.rawValue)
            fields["exitCode"] = exitCode.map { .int($0) }
            output(RemoteChannelClient.jsonText(.object(fields)))
        }
        let outcome = CommandWaitCLI.exit(for: result, exitCode: exitCode, timeoutSeconds: seconds)
        if let message = outcome.message { report("batty: \(message)") }
        if outcome.status != 0 { throw ExitCode(outcome.status) }
    }

    func closePane(_ pane: String?, isSelf: Bool, force: Bool, json: Bool) throws {
        guard !isSelf else {
            throw fail("`--self` can't be used in a remote terminal; pass the id that `pane split` or `tab new` printed", json: json)
        }
        let id = try target(pane: pane, tab: nil, verb: "pane close", json: json)
        guard let terminal = try readIfKnown(id, json: json) else { return try closeView(id, json: json) }
        try end(terminal, id: id, force: force, json: json)
    }

    /// A Tab that this terminal opened goes with its terminal. Any other on this server, also this
    /// one's own, which nil means, only disconnects.
    func closeTab(_ tab: String?, force: Bool, json: Bool) throws {
        guard let tab else { return try disconnect(nil, force: force, json: json) }
        if ChannelRequest.isTerminalID(tab), UUID(uuidString: tab) == nil { return try disconnect(tab, force: force, json: json) }
        let id = try target(pane: nil, tab: tab, verb: "tab close", json: json)
        switch client.terminals() {
        case .failure(let problem): throw fail(failure(problem), json: json)
        case .success(let terminals):
            guard let terminal = find(id, in: terminals) else { return try disconnect(id.uuidString, force: force, json: json) }
            try end(terminal, id: id, force: force, json: json)
        }
    }

    static let noSuchTab = "this terminal's Session has no Tab with that id on this server"
    static let keepsRunning = "closed, not ended: what still runs there goes on running on this server"

    private func disconnect(_ tab: String?, force: Bool, json: Bool) throws {
        var args: [String: ChannelJSON] = [:]
        if let tab { args["tab"] = .array([.string(tab)]) }
        if force { args["force"] = .bool(true) }
        switch RemoteChannelClient.exchange(
            verb: .tabClose, args: args, without: nil, context: context, transport: channel, wait: wait,
            waitingText: "batty: waiting for the Batty showing this terminal to close the Tab…") {
        case .success(let answer):
            guard let closed = answer.result(as: ChannelTabClosed.self) else {
                throw fail("It isn't known whether the Tab closed.", status: "unknown", exitCode: XPCExitCode.sessionTerminated, json: json)
            }
            guard json else { return report("batty: \(Self.keepsRunning)") }
            output(RemoteChannelClient.jsonText(.object([
                "tabID": .string(closed.tabID.uuidString), "closedTabIDs": .array([.string(closed.tabID.uuidString)]),
                "ended": .bool(false), "closed": .bool(true),
                "paneClosed": .bool(closed.paneClosed), "sessionClosed": .bool(closed.sessionClosed),
            ])))
        case .failure(var failure):
            let isUnsupported = failure.status == ChannelStatus.unsupported.rawValue
            // An older Batty closes only what this terminal opened, and there it would be found above.
            if tab != nil, isUnsupported || (failure.status == ChannelStatus.invalid.rawValue && failure.field == "tab") {
                throw fail(Self.noSuchTab, status: "notFound", exitCode: XPCExitCode.requestFailed, json: json)
            }
            if isUnsupported { failure.message += " Update it there." }
            throw fail(failure, json: json)
        }
    }

    /// Ends the terminal first, so that nothing goes on running without its Pane.
    private func end(_ terminal: BelfryTerminal, id: UUID, force: Bool, json: Bool) throws {
        let isRunning = if case .exited = terminal.state { false } else { true }
        let runsCommand = isRunning && isCommand(terminal) && terminal.wasControlled
        guard force || !runsCommand else {
            throw fail("its command is still running; use --force to end it", status: "running", exitCode: XPCExitCode.requestFailed, json: json)
        }
        if isRunning, case .failure(let problem) = client.end(id.uuidString) { throw fail(failure(problem), json: json) }

        let removal = removePane(of: id.uuidString)
        if json {
            var fields = fields(id, terminal)
            fields["ended"] = .bool(isRunning)
            fields["closed"] = removal.closed.map { .bool($0) }
            if removal.closed == true { fields["closedTabIDs"] = .array([.string(id.uuidString)]) }
            output(RemoteChannelClient.jsonText(.object(fields)))
        }
        // A shell's Pane goes with its shell, and a command that never started may have none.
        if isCommand(terminal), terminal.wasControlled, let why = removal.whyNot { report("batty: the command has ended. \(why)") }
    }

    /// Belfry has no terminal with this id, so it can only be a view. The Batty showing this terminal
    /// knows whether it opened that one for this terminal.
    private func closeView(_ id: UUID, json: Bool) throws {
        let answer = RemoteChannelClient.exchange(
            verb: .paneClose, args: ["ids": .array([.string(id.uuidString)])], without: nil, context: context, transport: channel, wait: wait,
            waitingText: "batty: waiting for the Batty showing this terminal to close the Pane…")
        switch answer {
        case .success(let answer):
            switch answer.result(as: ChannelPaneClosed.self)?.closed {
            case true?:
                guard json else { return }
                output(RemoteChannelClient.jsonText(.object(["paneID": .string(id.uuidString), "ended": .bool(false), "closed": .bool(true)])))
            case false?: throw fail(Self.notOurs, status: "notFound", exitCode: XPCExitCode.requestFailed, json: json)
            case nil:
                throw fail("It isn't known whether the Pane closed.", status: "unknown", exitCode: XPCExitCode.sessionTerminated, json: json)
            }
        // A Batty that can't close them opened none.
        case .failure(let failure) where failure.status == ChannelStatus.unsupported.rawValue:
            throw fail(Self.notOurs, status: "notFound", exitCode: XPCExitCode.requestFailed, json: json)
        case .failure(let failure): throw fail(failure, json: json)
        }
    }

    /// Asks the Batty showing this terminal to close the Tab. Whatever it says, the terminal has
    /// ended, so this never fails. `closed` is nil when nobody knows.
    func removePane(of id: String) -> (closed: Bool?, whyNot: String?) {
        let answer = RemoteChannelClient.exchange(
            verb: .paneClose, args: ["ids": .array([.string(id)])], without: nil, context: context, transport: channel, wait: wait,
            waitingText: "batty: waiting for the Batty showing this terminal to close the Pane…")
        switch answer {
        case .success(let answer):
            switch answer.result(as: ChannelPaneClosed.self)?.closed {
            case true?: return (true, nil)
            case false?:
                return (false, "Batty on \(answer.mac ?? "the Mac showing this terminal") has no Pane or Tab that this terminal opened for it. If one is still there, the user or an older Batty opened it, and the user closes it.")
            case nil: return (nil, "It isn't known whether its Pane or Tab closed.")
            }
        case .failure(let failure) where ["pending", "unknown", "unreadable"].contains(failure.status):
            return (nil, "It isn't known whether its Pane or Tab closed. \(failure.message)")
        case .failure(let failure):
            let update = failure.status == ChannelStatus.unsupported.rawValue ? " Update it there." : ""
            return (false, "Its Pane or Tab stays until the user closes it. \(failure.message)\(update)")
        }
    }
}
