// CommandPaneLaunchExitReportProcessTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Runs the exit-reporting line the way libghostty does on macOS, minus
/// `login`: `/bin/bash --noprofile --norc -c "exec -l <line>"`. `HOME` is a
/// fresh directory so no dotfiles load.
nonisolated struct CommandPaneLaunchExitReportProcessTests {
    private struct Run {
        let output: String
        let status: Int32
    }

    private func run(_ command: String, shell: String = "/opt/none/nu", token: UUID, printsExitLine: Bool = true) async throws -> Run {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("exit-report-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let line = CommandPaneLaunch.commandLine(for: command, shell: shell, exitReport: .init(token: token, label: CommandExitNotice.label(for: command), printsExitLine: printsExitLine))
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["--noprofile", "--norc", "-c", "exec -l \(line)"]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = ChildProcessFixture.exitEvent(of: process)
        try fixture.run(process)
        #expect(await exited())
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        return Run(output: String(decoding: data, as: UTF8.self), status: process.terminationStatus)
    }

    private func osc(_ token: UUID, _ status: Int) -> String {
        "\u{1B}]2;batty-exit-\(token.uuidString);\(status)\u{07}"
    }

    @Test func reportsANonZeroStatusInTheOSCAndTheVisibleLine() async throws {
        let token = UUID()
        let result = try await run("/bin/sh -c 'exit 3'", token: token)
        #expect(result.output.contains("sh exited 3"))
        #expect(result.output.contains(osc(token, 3)))
        #expect(result.status == 3)
    }

    /// #0710: a `-c` Tab without `--notify` still reports, with no visible line.
    @Test func reportsTheStatusWithoutAVisibleLine() async throws {
        let token = UUID()
        let result = try await run("/bin/sh -c 'exit 3'", token: token, printsExitLine: false)
        #expect(result.output.contains(osc(token, 3)))
        #expect(!result.output.contains("exited 3"))
        #expect(result.status == 3)
    }

    @Test func reportsZeroAfterTheCommandsOutput() async throws {
        let token = UUID()
        let result = try await run("echo hi", token: token)
        let hi = try #require(result.output.range(of: "hi\n"))
        let report = try #require(result.output.range(of: osc(token, 0)))
        #expect(hi.lowerBound < report.lowerBound)
        #expect(result.status == 0)
    }

    @Test func quotesAndOperatorsInTheCommandSurvive() async throws {
        let token = UUID()
        let result = try await run(#"printf '%s\n' "it's" && false"#, token: token)
        #expect(result.output.contains("it's\n"))
        #expect(result.output.contains(osc(token, 1)))
        #expect(result.status == 1)
    }

    @Test func execInsideTheCommandStillReports() async throws {
        let token = UUID()
        let result = try await run("exec /bin/sh -c 'exit 4'", token: token)
        #expect(result.output.contains(osc(token, 4)))
        #expect(result.status == 4)
    }

    @Test func aCommandKilledByInterruptReports130() async throws {
        let token = UUID()
        let result = try await run("/bin/sh -c 'kill -INT $$'", token: token)
        #expect(result.output.contains(osc(token, 130)))
        #expect(result.status == 130)
    }

    @Test func loginShellBranchReportsTheStatus() async throws {
        let token = UUID()
        let result = try await run("exit 5", shell: "/bin/sh", token: token)
        #expect(result.output.contains(osc(token, 5)))
        #expect(result.status == 5)
    }
}
