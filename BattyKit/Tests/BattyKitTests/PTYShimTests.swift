// PTYShimTests.swift

import Darwin
import Foundation
import HostProtocol
import Testing

/// Real children on real PTYs: `nonisolated`, readiness is the master's
/// readability, and every child is reaped off the main actor.
nonisolated struct PTYShimTests {
    private func run(_ script: String, env: [String: String] = ["PATH": "/usr/bin:/bin"], cwd: String = "/", cols: UInt16 = 80, rows: UInt16 = 24) async throws -> (output: String, exitCode: Int32) {
        let spec = SpawnSpec(path: "/bin/sh", argv: ["sh", "-c", script], env: env, cwd: cwd, cols: cols, rows: rows)
        let child = try ShimPTYSpawner().spawn(spec, xpixel: 0, ypixel: 0)
        let output = await PTYMasterReader.readToEnd(fd: child.masterFD)
        // The child closed its slave, so it has exited or is about to.
        close(child.masterFD)
        var status: Int32 = 0
        let reaped = waitpid(child.pid, &status, 0)
        #expect(reaped == child.pid)
        let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return (try #require(output), code)
    }

    @Test func spawnedChildHasControllingTTY() async throws {
        let result = try await run("tty; stty size", cols: 101, rows: 33)
        #expect(result.output.contains("/dev/ttys"))
        #expect(result.output.contains("33 101"))
        #expect(result.exitCode == 0)
    }

    @Test func childIsSessionLeader() async throws {
        let result = try await run("ps -o pid=,pgid=,tpgid= -p $$")
        let fields = result.output.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        try #require(fields.count == 3)
        #expect(fields[0] == fields[1])
        #expect(fields[0] == fields[2])
    }

    @Test func aNewTerminalErasesWholeCharacters() async throws {
        let result = try await run("stty -a")
        #expect(result.output.contains(" iutf8"), "\(result.output)")
        #expect(!result.output.contains("-iutf8"))
    }

    @Test func theOtherTerminalSettingsAreTheSystemsOwn() async throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        try #require(openpty(&master, &slave, nil, nil, nil) == 0)
        defer {
            close(master)
            close(slave)
        }
        var system = termios()
        try #require(tcgetattr(slave, &system) == 0)
        system.c_iflag |= tcflag_t(IUTF8)
        try #require(tcsetattr(slave, TCSANOW, &system) == 0)

        let result = try await run("stty -g")
        let output = Pipe()
        let stty = Process()
        stty.executableURL = URL(fileURLWithPath: "/bin/stty")
        stty.arguments = ["-g"]
        stty.standardInput = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        stty.standardOutput = output
        try stty.run()
        let expected = String(decoding: try #require(try output.fileHandleForReading.readToEnd()), as: UTF8.self)
        stty.waitUntilExit()
        #expect(expected.contains("iflag="))
        #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines) == expected.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @Test func childSignalDispositionsAreDefault() async throws {
        var previous = sigaction()
        var ignore = sigaction()
        ignore.__sigaction_u.__sa_handler = SIG_IGN
        // The shim resets every signal, so any one proves it. SIGVTALRM is
        // one nothing else in the run traps or sends; SIGPIPE's disposition
        // must stay fixed for the whole test process.
        sigaction(SIGVTALRM, &ignore, &previous)
        defer { sigaction(SIGVTALRM, &previous, nil) }
        let result = try await run("kill -VTALRM $$; echo survived")
        #expect(!result.output.contains("survived"))
        #expect(result.exitCode == 128 + SIGVTALRM)
    }

    @Test func execFailureReturnsErrno() {
        let spec = SpawnSpec(path: "/nonexistent/batty-shell", argv: ["x"], env: [:], cwd: "/", cols: 80, rows: 24)
        #expect(throws: PTYSpawnError(errno: ENOENT)) {
            try ShimPTYSpawner().spawn(spec, xpixel: 0, ypixel: 0)
        }
    }

    @Test func envAndCwdReachChild() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pty-shim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = try await run("echo \"FOO=$FOO\"; pwd -P", env: ["PATH": "/usr/bin:/bin", "FOO": "bar baz"], cwd: directory.path)
        #expect(result.output.contains("FOO=bar baz"))
        #expect(result.output.contains(directory.resolvingSymlinksInPath().path))
    }

    @Test func missingCwdFallsBackToRoot() async throws {
        let result = try await run("pwd -P", cwd: "/nonexistent/batty-cwd")
        #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines) == "/")
    }

    @Test func onlyStdioFdsInherited() async throws {
        // `ls` opens two descriptors of its own (measured with `/bin/sh -c
        // 'ls /dev/fd'` from a shell), so anything beyond 0-4 leaked.
        let result = try await run("ls /dev/fd")
        let fds = Set(result.output.split(whereSeparator: \.isWhitespace).compactMap { Int($0) })
        #expect(fds.isSuperset(of: [0, 1, 2]))
        #expect(fds.subtracting([0, 1, 2]).count <= 2, "\(result.output)")
    }
}
