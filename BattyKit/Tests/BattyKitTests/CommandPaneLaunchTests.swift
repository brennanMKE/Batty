// CommandPaneLaunchTests.swift

import Testing
@testable import BattyKit

nonisolated struct CommandPaneLaunchTests {
    @Test func zshWrapsTheCommandInALoginInteractiveShell() {
        #expect(CommandPaneLaunch.commandLine(for: "go version", shell: "/bin/zsh") == "/bin/zsh -l -i -c 'go version'")
    }

    @Test(arguments: ["/bin/bash", "/opt/homebrew/bin/fish", "/bin/sh", "/bin/dash"])
    func bashAndFishAndShAndDashAreWrapped(shell: String) {
        #expect(CommandPaneLaunch.commandLine(for: "make", shell: shell) == "\(shell) -l -i -c 'make'")
    }

    @Test(arguments: ["/bin/tcsh", "/opt/homebrew/bin/nu"])
    func unsupportedShellKeepsTheDirectCommand(shell: String) {
        #expect(CommandPaneLaunch.commandLine(for: "make test", shell: shell) == "make test")
    }

    @Test func singleQuotesInTheCommandAreEscaped() {
        #expect(CommandPaneLaunch.shellQuoted("echo it's") == #"'echo it'\''s'"#)
        #expect(CommandPaneLaunch.commandLine(for: "echo it's", shell: "/bin/zsh") == #"/bin/zsh -l -i -c 'echo it'\''s'"#)
    }

    @Test func customShellWithArgumentsKeepsThemBeforeTheFlags() {
        #expect(CommandPaneLaunch.commandLine(for: "top", shell: "/bin/zsh -o foo") == "/bin/zsh -o foo -l -i -c 'top'")
    }

    @Test func loginDashPrefixedShellIsRecognised() {
        #expect(CommandPaneLaunch.commandLine(for: "top", shell: "-zsh") == "-zsh -l -i -c 'top'")
    }
}
