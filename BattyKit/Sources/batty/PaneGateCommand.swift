// PaneGateCommand.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Darwin
import Foundation

/// What `pane split` starts in a new terminal of this server: it waits until a client controls the
/// terminal, so that nothing runs or asks for a password unseen, and then becomes the command.
nonisolated struct PaneGate {
    /// So that a terminal nobody was shown doesn't stay.
    static let limitMinutes = 15
    static let limit = Duration.seconds(limitMinutes * 60)
    /// Until then the user hasn't had time to notice a wait, and Batty usually takes control.
    static let quietTime = Duration.seconds(3)
    static let quickPause = Duration.milliseconds(200)
    static let pause = Duration.milliseconds(500)
    /// How long the new controller may take to give the terminal its Pane's size.
    static let sizeTime = Duration.seconds(1)
    static let sizePause = Duration.milliseconds(20)

    struct Size: Equatable {
        var columns: Int
        var rows: Int
        /// What `BelfryCreate` asks for.
        static let created = Size(columns: 80, rows: 24)
    }

    /// False also when Belfry doesn't answer.
    var isControlled: () -> Bool
    var size: () -> Size?
    var pause: (Duration) -> Void
    var now: () -> ContinuousClock.Instant
    var write: (String) -> Void

    /// The lines that say what the terminal waits for. `pane output` leaves them out.
    static func waitingNotice(for command: String?) -> [String] {
        let start = "Waiting until you can type here. Then "
        guard let command else { return ["\(start)a shell starts."] }
        return ["\(start)this runs:", "  \(ChannelText.clean(command))"]
    }

    /// Whether the command may start.
    func open(for command: String?) -> Bool {
        let start = now()
        var isTold = false
        while !isControlled() {
            let waited = now() - start
            guard waited < Self.limit else {
                write("Not started: nobody could type here for \(Self.limitMinutes) minutes.\r\n")
                return false
            }
            if !isTold, waited >= Self.quietTime {
                isTold = true
                write(Self.waitingNotice(for: command).map { "\($0)\r\n" }.joined())
            }
            pause(waited < .seconds(10) ? Self.quickPause : Self.pause)
        }
        // A command that starts at once would otherwise lay out its output for the size of the create.
        let controlled = now()
        while size() == .created, now() - controlled < Self.sizeTime { pause(Self.sizePause) }
        if isTold { write("\u{1B}[H\u{1B}[2J\u{1B}[3J") }
        return true
    }

    static func shell(environment: [String: String]) -> String {
        if let shell = environment["SHELL"], shell.hasPrefix("/") { return shell }
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell.map({ String(cString: $0) }), shell.hasPrefix("/") { return shell }
        return "/bin/zsh"
    }

    static func terminalSize() -> Size? {
        var size = winsize()
        guard ioctl(STDIN_FILENO, TIOCGWINSZ, &size) == 0 else { return nil }
        return Size(columns: Int(size.ws_col), rows: Int(size.ws_row))
    }

    /// Returns only when the program can't be started.
    static func become(_ path: String, _ arguments: [String]) -> Int32 {
        var pointers = arguments.map { strdup($0) } + [nil]
        execv(path, &pointers)
        let error = errno
        pointers.forEach { free($0) }
        return error
    }
}

/// Not a verb for anyone but `pane split`, so neither help nor `batty capabilities` lists it.
struct PaneGateCommand: ParsableCommand {
    nonisolated static let name = "pane-gate"

    static let configuration = CommandConfiguration(
        commandName: name, abstract: "Starts a Pane's command once the user can type there. Used by `pane split` in a remote terminal.",
        shouldDisplay: false)

    @Option(name: .long)
    var command: String?

    @Flag(name: .long)
    var notify = false

    /// A `ServerRun` as JSON. `command` is then only shown.
    @Option(name: .long)
    var server: String?

    nonisolated func run() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let id = BelfryTerminalContext.detect(in: environment)?.terminalID, let client = BelfryLocalSocket.make(environment: environment) else {
            fputs("batty: `\(Self.name)` works only in a terminal that `pane split` opened\n", stderr)
            throw ExitCode.failure
        }
        let serverRun = server.flatMap(ServerRun.parse)
        guard server == nil || serverRun != nil else {
            fputs("batty: `--server` can't be read\n", stderr)
            throw ExitCode.failure
        }
        let gate = PaneGate(
            isControlled: { (try? client.controller(of: id).get().controlled) == true },
            size: PaneGate.terminalSize, pause: RemotePaneTools.pauseThread, now: { .now },
            write: { FileHandle.standardOutput.write(Data($0.utf8)) })
        guard gate.open(for: command) else { throw ExitCode.failure }
        if let serverRun { throw ExitCode(ServerRunner().run(serverRun, shell: PaneGate.shell(environment: environment))) }
        let launch = CommandShell.launch(command, shell: PaneGate.shell(environment: environment), notice: notify)
        let error = PaneGate.become(launch.path, launch.arguments)
        fputs("batty: \(launch.path) can't be started: \(String(cString: strerror(error)))\n", stderr)
        throw ExitCode(127)
    }
}
