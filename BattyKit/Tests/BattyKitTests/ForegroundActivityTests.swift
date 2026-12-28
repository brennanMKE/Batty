// ForegroundActivityTests.swift

import Testing
@testable import BattyKit

struct ForegroundActivityTests {
    private static let shells = StuckMouseReportGuard.shellNames

    private func activity(_ name: String?, _ arguments: [String]?) -> ForegroundActivity {
        ForegroundActivity.of(name: name, arguments: arguments, shells: Self.shells)
    }

    @Test(arguments: ["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "elvish"])
    func aShellAtItsPromptIsIdle(shell: String) {
        #expect(activity(shell, ["-\(shell)"]) == .idle)
        #expect(activity(shell, [shell]) == .idle)
        #expect(activity(shell, ["/opt/homebrew/bin/\(shell)", "-l"]) == .idle)
    }

    @Test func optionsWithoutACommandAreIdle() {
        #expect(activity("bash", ["-bash", "--posix"]) == .idle)
        #expect(activity("bash", ["bash", "--login", "-i"]) == .idle)
        #expect(activity("zsh", ["zsh", "+m", "-"]) == .idle)
    }

    /// With Keep terminals running off, libghostty starts Nushell this way.
    @Test func nushellWithLibghosttysIntegrationIsIdle() {
        #expect(activity("nu", ["-nu", "--execute", "use ghostty *"]) == .idle)
        #expect(activity("nu", ["nu", "--execute", "use ghostty *", "build.nu"]) == .running(program: "nu"))
        #expect(activity("nu", ["nu", "--execute", "make"]) == .running(program: "nu"))
    }

    @Test(arguments: [
        ["bash", "-c", "make"], ["zsh", "-l", "-c", "make"], ["zsh", "-lc", "make"], ["fish", "--command=make"], ["fish", "-cmake"], ["nu", "--commands", "make"],
        ["bash", "./build.sh"], ["bash", "--rcfile", "x"], ["zsh", "--", "build.sh"],
    ])
    func aShellWithACommandOrAScriptIsRunning(arguments: [String]) {
        #expect(activity(arguments[0], arguments) == .running(program: arguments[0]))
    }

    @Test(arguments: ["vim", "ssh", "sudo", "tmux", "claude", "sleep"])
    func anythingElseIsRunning(program: String) {
        #expect(activity(program, [program]) == .running(program: program))
        #expect(activity(program, nil) == .running(program: program))
    }

    @Test func whatCantBeReadIsUnknown() {
        #expect(activity("zsh", nil) == .unknown)
        #expect(activity("zsh", []) == .unknown)
        #expect(activity(nil, ["-zsh"]) == .unknown)
        #expect(activity("", ["-zsh"]) == .unknown)
    }
}
