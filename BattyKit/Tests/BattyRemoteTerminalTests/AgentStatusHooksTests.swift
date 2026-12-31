// AgentStatusHooksTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import Testing

/// `docs/claude-code-agent-hooks.json`, each command run by `sh` as Claude Code
/// runs it, with a stand-in for `belfry` that writes down what it was asked.
nonisolated struct AgentStatusHooksTests {
    private struct Settings: Decodable {
        var hooks: [String: [Group]]
    }

    private struct Group: Decodable {
        var matcher: String?
        var hooks: [Hook]
    }

    private struct Hook: Decodable {
        var type: String
        var command: String
        var timeout: Int
    }

    private struct Run {
        var exitCode: Int32
        /// What reached the session: standard output and standard error.
        var printed: String
        /// One line per call of `belfry`: its arguments, then what it was given to post.
        var calls: [String]
    }

    private static func settings() throws -> Settings {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() }
        return try JSONDecoder().decode(Settings.self, from: Data(contentsOf: url.appending(path: "docs/claude-code-agent-hooks.json")))
    }

    private static func command(_ event: String, _ matcher: String? = nil) throws -> String {
        let group = try #require(try settings().hooks[event]?.first { matcher == nil || $0.matcher == matcher })
        return try #require(group.hooks.first).command
    }

    /// `attention`: as `belfry info` prints it.
    private static func run(_ command: String, attention: String = "none", terminalID: String? = "t1", fails: Bool = false) throws -> Run {
        let folder = TestTemporaryDirectory.directory("agent hooks")
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = folder.appending(path: "log")
        let belfry = folder.appending(path: "belfry")
        try """
        #!/bin/sh
        echo "noise"; echo "noise" >&2
        if [ "$1" = info ]; then printf 'title: attention: approval: wants to use a tool\\nattention: %s\\nstatus: -\\n' "$ATTENTION"
        elif [ "$1 $5" = "status -" ]; then echo "$* $(cat)" >> "$LOG"
        else echo "$*" >> "$LOG"; fi
        exit \(fails ? 1 : 0)
        """.write(to: belfry, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: belfry.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ["PATH": "\(folder.path):/usr/bin:/bin", "LOG": log.path, "ATTENTION": attention]
        process.environment?["BELFRY_TERMINAL_ID"] = terminalID
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let printed = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let calls = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return Run(exitCode: process.terminationStatus, printed: String(decoding: printed, as: UTF8.self),
                   calls: calls.split(separator: "\n").map(String.init))
    }

    private static let clearing = ["SessionStart", "PostToolUse", "PostToolUseFailure", "Stop", "StopFailure", "Interrupt"]

    /// Nothing printed, always a success, nothing outside a Belfry terminal, a
    /// time limit on each, and no hook that could hold a tool for long.
    @Test func noHookIsNoticed() throws {
        for (event, groups) in try Self.settings().hooks {
            for hook in groups.flatMap(\.hooks) {
                #expect(hook.type == "command")
                #expect((1...(event.hasPrefix("PostToolUse") ? 2 : 5)).contains(hook.timeout), "\(event)")
                #expect(!hook.command.contains("SECRET"))
                for fails in [false, true] {
                    let run = try Self.run(hook.command, fails: fails)
                    #expect(run.exitCode == 0 && run.printed.isEmpty && !run.calls.isEmpty, "\(event)")
                }
                let outside = try Self.run(hook.command, terminalID: nil)
                #expect(outside.exitCode == 0 && outside.printed.isEmpty && outside.calls.isEmpty, "\(event)")
            }
        }
    }

    /// What each posts is what Batty reads.
    @Test(arguments: [("UserPromptSubmit", "busy", true), ("PostToolUse", "busy", true), ("PostToolUseFailure", "busy", true), ("Stop", "idle", true),
                      ("SessionStart", "idle", false), ("StopFailure", "idle", false), ("Interrupt", "idle", false)])
    func whatAHookPostsIsRead(event: String, state: String, hasTime: Bool) throws {
        let prefix = "status --schema \(RemoteAgentStatus.schema) --set - "
        let call = try #require(try Self.run(try Self.command(event)).calls.last)
        #expect(call.hasPrefix(prefix))
        let now = Date()
        var info = TerminalInfo(id: "a1", title: "zsh", createdAt: now.addingTimeInterval(-60), lastOutputAt: now, columns: 80, rows: 24, state: .running)
        info.status = TerminalStatus(schema: RemoteAgentStatus.schema, body: String(call.dropFirst(prefix.count)))
        switch RemoteAgentStatus.of(info, now: now) {
        case .busy: #expect(state == "busy")
        case .idle(let finishedAt): #expect(state == "idle" && (finishedAt != nil) == hasTime)
        case nil: Issue.record("\(event) isn't read: \(call)")
        }
    }

    /// Every question that a hook asks is one that the others take back.
    @Test func theHooksTakeBackTheirOwnQuestions() throws {
        for (event, matcher) in [("PreToolUse", "AskUserQuestion"), ("PreToolUse", "ExitPlanMode"), ("Notification", "permission_prompt"),
                                 ("Notification", "elicitation_dialog|elicitation_url_dialog")] {
            let asked = try Self.run(try Self.command(event, matcher)).calls
            let words = try #require(asked.first?.wholeMatch(of: /attention --level (\w+) --reason (.+)/))
            for clearing in Self.clearing {
                let calls = try Self.run(try Self.command(clearing), attention: "\(words.1): \(words.2)").calls
                #expect(calls.first == "attention --level none", "\(clearing) after \(matcher)")
            }
        }
    }

    /// The agent's own `belfry attention`, from a command it runs, outlives that
    /// command and its turn. The next prompt takes it back.
    @Test func theAgentsOwnQuestionStays() throws {
        for attention in ["none", "question", "question: push to main?", "review: asks a question", "approval: wants to use a tool now"] {
            for event in Self.clearing {
                let calls = try Self.run(try Self.command(event), attention: attention).calls
                #expect(calls.count == 1 && calls.first?.hasPrefix("status ") == true, "\(event) after \(attention)")
            }
        }
        #expect(try Self.run(try Self.command("UserPromptSubmit"), attention: "question: push to main?").calls.first == "attention --level none")
        #expect(try Self.run(try Self.command("SessionEnd")).calls == ["attention --level none", "status --clear"])
    }
}
