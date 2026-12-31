// CommandWaitSubshellProcessTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Feeds `CommandWaitShell.subshellLine` to real interactive zsh and bash on
/// stdin, one line at a time as a Tab's shell reads typed input, followed by a
/// line that proves the outer shell survived and saw the subshell's status.
/// `-i` matters: it is what makes zsh's `interactivecomments` rule apply.
/// ZLE and job control are off and the prompts empty so neither shell reads
/// or writes a controlling terminal the test runner may have.
nonisolated struct CommandWaitSubshellProcessTests {
    private static let zshArguments = ["/bin/zsh", "-f", "-i", "+Z", "+m", "-o", "nopromptsp", "-o", "nopromptcr"]
    private static let zsh = zshArguments
    private static let zshWithComments = zshArguments + ["-o", "interactivecomments"]
    private static let bash = ["/bin/bash", "--noprofile", "--norc", "-i", "+m"]
    private static let shells = [zsh, zshWithComments, bash]

    private func run(_ shell: [String], _ script: String) async throws -> String {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("subshell-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell[0])
        process.arguments = Array(shell.dropFirst())
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "PS1": "", "PS2": ""]
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try stdin.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        try stdin.fileHandleForWriting.close()
        let exited = ChildProcessFixture.exitEvent(of: process)
        try fixture.run(process)
        #expect(await exited())
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
    }

    private func wrapped(_ line: String) -> String {
        "\(CommandWaitShell.subshellLine(line))\necho \"survived:$?\"\n"
    }

    private func unwrapped(_ line: String) -> String {
        "\(line)\necho \"survived:$?\"\n"
    }

    private func name(_ shell: [String]) -> String {
        shell.joined(separator: " ")
    }

    @Test func exitInsideTheSubshellReportsItsStatusAndTheShellSurvives() async throws {
        for shell in Self.shells {
            let output = try await run(shell, wrapped("echo hi; exit 3"))
            #expect(output == "hi\nsurvived:3\n", "\(name(shell))")
        }
    }

    @Test func execInsideTheSubshellLeavesTheShell() async throws {
        for shell in Self.shells {
            let output = try await run(shell, wrapped("exec sh -c 'exit 4'"))
            #expect(output == "survived:4\n", "\(name(shell))")
        }
    }

    @Test func hashMeansWhatItMeansUnwrappedInEachShell() async throws {
        let line = "printf '<%s>\\n' issue view #12"
        for shell in Self.shells {
            let output = try await run(shell, wrapped(line))
            let expected = try await run(shell, unwrapped(line))
            #expect(output == expected, "\(name(shell))")
        }
        #expect(try await run(Self.zsh, wrapped(line)) == "<issue>\n<view>\n<#12>\nsurvived:0\n")
        #expect(try await run(Self.zshWithComments, wrapped(line)) == "<issue>\n<view>\nsurvived:0\n")
        #expect(try await run(Self.bash, wrapped(line)) == "<issue>\n<view>\nsurvived:0\n")
    }

    @Test func aCommentEndsAtTheLineAndCannotSwallowTheParen() async throws {
        let line = "echo a # b; exit 5"
        #expect(try await run(Self.zsh, wrapped(line)) == "a # b\nsurvived:5\n")
        #expect(try await run(Self.zshWithComments, wrapped(line)) == "a\nsurvived:0\n")
        #expect(try await run(Self.bash, wrapped(line)) == "a\nsurvived:0\n")
    }

    @Test func aTrailingBackslashJoinsTheParenWithoutWaitingForMoreInput() async throws {
        for shell in Self.shells {
            let output = try await run(shell, wrapped(#"echo a \"#))
            #expect(output == "a\nsurvived:0\n", "\(name(shell))")
        }
    }

    @Test func quotesKeepTheirMeaning() async throws {
        for shell in Self.shells {
            let output = try await run(shell, wrapped(##"echo 'x'\''y' "#q" a#b '(' ")"; exit 6"##))
            #expect(output == "x'y #q a#b ( )\nsurvived:6\n", "\(name(shell))")
        }
    }

    @Test func aFunctionIsVisibleInTheSubshell() async throws {
        let output = try await run(Self.zsh, "f() { return 7 }\n" + wrapped("f"))
        #expect(output == "survived:7\n")
    }
}
