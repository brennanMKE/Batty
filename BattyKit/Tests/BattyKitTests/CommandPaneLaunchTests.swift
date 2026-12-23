// CommandPaneLaunchTests.swift

import Foundation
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

    @Test(arguments: ["/bin/zsh", "/opt/homebrew/bin/nu"])
    func withoutAnExitReportTheLineIsUnchanged(shell: String) {
        #expect(CommandPaneLaunch.commandLine(for: "make test", shell: shell, exitReport: nil) == CommandPaneLaunch.commandLine(for: "make test", shell: shell))
    }

    @Test func exitReportWrapsTheLoginShellInAPosixParent() {
        let token = UUID()
        let line = CommandPaneLaunch.commandLine(for: "make test", shell: "/bin/zsh", exitReport: .init(token: token, label: "make"))
        #expect(line.hasPrefix("/bin/sh -c '"))
        #expect(line.contains("\\033]2;batty-exit-\(token.uuidString);%d\\007"))
        #expect(!line.contains("]777;"))
        #expect(line.contains("exited %d"))
        #expect(line.hasSuffix(" 'make' /bin/zsh -l -i -c 'make test'"))
    }

    @Test func exitReportForAnUnsupportedShellRunsTheCommandThroughBash() {
        let line = CommandPaneLaunch.commandLine(for: "make test", shell: "/opt/homebrew/bin/nu", exitReport: .init(token: UUID(), label: "make"))
        #expect(line.hasSuffix(" 'make' /bin/bash --noprofile --norc -c 'make test'"))
    }

    @Test func exitReportQuotesALabelWithAQuote() {
        let line = CommandPaneLaunch.commandLine(for: "x", shell: "/bin/zsh", exitReport: .init(token: UUID(), label: "it's"))
        #expect(line.contains(#" 'it'\''s' /bin/zsh"#))
    }

    @Test func exitReportWithoutTheExitLineKeepsOnlyTheOSC() {
        let token = UUID()
        let line = CommandPaneLaunch.commandLine(for: "make", shell: "/bin/zsh", exitReport: .init(token: token, label: "make", printsExitLine: false))
        #expect(!line.contains("exited %d"))
        #expect(line.contains("batty-exit-\(token.uuidString)"))
    }

    /// libghostty keeps up to 255 bytes of a title.
    @Test func theReportFitsInATitle() {
        #expect(CommandExitNotice.reportText(token: UUID(), status: "255").utf8.count < 256)
    }
}
