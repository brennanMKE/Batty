// PaneGateTests.swift

@testable import BattyHostTestSupport
import ArgumentParser
import BattyCLICore
import Foundation
import Testing
@testable import BattyKitTestSupport
@testable import batty

struct PaneGateTests {
    private final class Clock {
        var elapsed = Duration.zero
        var written = ""
        var asked = 0
    }

    private let start = ContinuousClock.now

    private func gate(_ clock: Clock, controlledAfter: Duration?, size: PaneGate.Size? = .init(columns: 100, rows: 30)) -> PaneGate {
        PaneGate(
            isControlled: {
                clock.asked += 1
                return controlledAfter.map { clock.elapsed >= $0 } ?? false
            },
            size: { size }, pause: { clock.elapsed += $0 }, now: { start + clock.elapsed }, write: { clock.written += $0 })
    }

    @Test func itStartsOnlyOnceControlled() {
        let clock = Clock()
        #expect(gate(clock, controlledAfter: .seconds(1)).open(for: "make"))
        #expect(clock.elapsed == .seconds(1))
        #expect(clock.written == "")
        let ready = Clock()
        #expect(gate(ready, controlledAfter: .zero).open(for: "make"))
        #expect(ready.elapsed == .zero && ready.asked == 1)
    }

    @Test func aLongWaitIsExplainedAndClearedAway() {
        let clock = Clock()
        #expect(gate(clock, controlledAfter: .seconds(60)).open(for: "make\u{1B}]0;x\u{07} all"))
        #expect(clock.written.hasPrefix("Waiting until you can type here. Then this runs:\r\n  make"))
        #expect(!clock.written.dropLast(11).contains("\u{1B}"))
        #expect(clock.written.hasSuffix("\u{1B}[H\u{1B}[2J\u{1B}[3J"))
    }

    @Test func itGivesUpWithoutStarting() {
        let clock = Clock()
        #expect(!gate(clock, controlledAfter: nil).open(for: "make"))
        #expect(clock.elapsed >= .seconds(900) && clock.elapsed < .seconds(901))
    }

    /// The command would else format its first lines for the size of the create.
    @Test func itWaitsAMomentForThePanesSize() {
        let clock = Clock()
        #expect(gate(clock, controlledAfter: .zero, size: .created).open(for: "make"))
        #expect(clock.elapsed == PaneGate.sizeTime)
        let unknown = Clock()
        #expect(gate(unknown, controlledAfter: .zero, size: nil).open(for: "make"))
        #expect(unknown.elapsed == .zero)
    }

    @Test(arguments: ["echo 'a  b' \"$HOME\" `x` \\", "-l", "--help", "=", "a # b"])
    func theCommandIsOneArgument(command: String) throws {
        let gate = try #require(try BattyCLI.parseAsRoot(["pane-gate", "--command=\(command)"]) as? PaneGateCommand)
        #expect(gate.command == command)
        #expect(HelpRouting.route(["pane-gate", "--command=\(command)"]) == .passThrough)
        let launch = CommandShell.launch(gate.command, shell: "/bin/zsh")
        #expect(launch.path == "/bin/zsh")
        #expect(launch.arguments == ["/bin/zsh", "-l", "-i", "-c", command])
    }

    @Test func anUnknownShellRunsThroughBash() {
        let launch = CommandShell.launch("x", shell: "/bin/tcsh")
        #expect(launch.path == "/bin/bash")
        #expect(launch.arguments == ["/bin/bash", "--noprofile", "--norc", "-c", "x"])
    }

    @Test func withoutACommandItIsALoginShell() {
        let launch = CommandShell.launch(nil, shell: "/opt/fish")
        #expect(launch.path == "/opt/fish" && launch.arguments == ["-fish"])
        #expect(PaneGate.shell(environment: ["SHELL": "/bin/x"]) == "/bin/x")
        #expect(PaneGate.shell(environment: ["SHELL": "x"]).hasPrefix("/"))
    }

    private nonisolated struct Run {
        var output: String
        var status: Int32
    }

    /// Runs what the gate becomes for `command`, with the script in place of a login shell's files.
    private nonisolated func become(_ command: String, shell: String = "/opt/none/nu") async throws -> Run {
        let launch = CommandShell.launch(command, shell: shell, notice: true)
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch.path)
        process.arguments = Array(launch.arguments.dropFirst())
        process.environment = ["HOME": "/var/empty", "PATH": "/usr/bin:/bin"]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = ChildProcessFixture.exitEvent(of: process)
        try fixture.run(process)
        #expect(await exited())
        return Run(output: String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), status: process.terminationStatus)
    }

    @Test nonisolated func aNoticeRunsThroughTheReportingShell() async throws {
        let command = #"printf '%s' "it's $0"; exit 3"#
        let launch = CommandShell.launch(command, shell: "/bin/zsh", notice: true)
        #expect(launch.path == "/bin/sh")
        #expect(launch.arguments.prefix(2) == ["/bin/sh", "-c"] && launch.arguments[3] == "printf")
        #expect(launch.arguments.suffix(5) == ["/bin/zsh", "-l", "-i", "-c", command])
        for shell in ["/opt/none/nu", "/bin/sh"] {
            let run = try await become(command, shell: shell)
            #expect(run.status == 3)
            #expect(run.output.hasPrefix("it's "), "\(run.output)")
            #expect(run.output.hasSuffix("\r\nprintf exited 3\r\n\u{1B}]777;notify;printf exited 3;\u{07}"), "\(run.output)")
        }
        #expect(try await become("kill -INT $$").status == 130)
    }

    @Test(arguments: [
        ("a;b\u{1B}]0;x\u{07} all", "a,b]0,x"), ("\u{07} x", "command"), ("%s%d", "%s%d"), ("$(id)", "$(id)"),
        (String(repeating: "a", count: 80), String(repeating: "a", count: 49) + "…"),
    ])
    nonisolated func aLabelCannotAddToTheSequence(command: String, label: String) async throws {
        #expect(CommandShell.launch(command, shell: "/bin/zsh", notice: true).arguments[3] == label)
        let run = try await become(command)
        let title = "\(label) exited \(run.status)"
        #expect(run.output.hasSuffix("\r\n\(title)\r\n\u{1B}]777;notify;\(title);\u{07}"), "\(run.output)")
        #expect("\(label) exited 255".utf8.count <= TerminalNotification.titleByteLimit)
    }

    @Test func withoutNotifyNothingIsAdded() throws {
        let gate = try #require(try BattyCLI.parseAsRoot(["pane-gate", "--command=make"]) as? PaneGateCommand)
        #expect(!gate.notify)
        #expect(CommandShell.launch("make", shell: "/bin/zsh").arguments == ["/bin/zsh", "-l", "-i", "-c", "make"])
        #expect(CommandShell.launch(nil, shell: "/bin/zsh", notice: true).arguments == ["-zsh"])
    }

    @Test func itIsNoVerbForAnyone() {
        #expect(!CapabilitiesCommand.verbs().contains { $0.name.contains("gate") })
        #expect(RemoteTerminalRouter.verbPath(of: PaneGateCommand.self) == nil)
        #expect(!BattyCLI.helpMessage().contains("pane-gate"))
    }
}
