// CommandWaitShellTests.swift

import Foundation
import Testing
@testable import BattyKit

struct CommandWaitShellTests {
    @Test nonisolated func bashAndZshAreSupported() {
        for shell in ["/bin/zsh", "/opt/homebrew/bin/bash", "-zsh", "zsh -l"] {
            #expect(CommandWaitShell.supportsShellIntegration(shell), "\(shell)")
        }
    }

    @Test nonisolated func shellsWithoutIntegrationAreRefused() {
        for shell in ["/opt/homebrew/bin/fish", "elvish", "nu", "/bin/sh", "/usr/bin/env zsh", ""] {
            #expect(!CommandWaitShell.supportsShellIntegration(shell), "\(shell)")
        }
    }

    @Test @MainActor func singleLineAcceptsOneLineAndRejectsTwo() {
        #expect(CommandWaitShell.singleLine("make test") == "make test")
        #expect(CommandWaitShell.singleLine("make test\n") == "make test")
        #expect(CommandWaitShell.singleLine("a\nb") == nil)
        #expect(CommandWaitShell.singleLine("\n  \n") == nil)
    }

    @Test nonisolated func subshellLineWrapsAPlainLine() {
        #expect(CommandWaitShell.subshellLine("echo hi; exit 3") == "( echo hi; exit 3 )")
    }

    @Test nonisolated func subshellLinePutsTheParenOnItsOwnLineWhenTheLineHasAHash() {
        #expect(CommandWaitShell.subshellLine("echo a # b") == "( echo a # b\n)")
        #expect(CommandWaitShell.subshellLine("gh issue view #12") == "( gh issue view #12\n)")
    }

    @Test nonisolated func subshellLineLeavesQuotesAsTyped() {
        #expect(CommandWaitShell.subshellLine("echo '#1'") == "( echo '#1'\n)")
        #expect(CommandWaitShell.subshellLine("echo 'a b'") == "( echo 'a b' )")
    }

    @Test nonisolated func subshellLinePutsTheParenOnItsOwnLineForATrailingBackslash() {
        #expect(CommandWaitShell.subshellLine(#"echo a \"#) == "( echo a \\\n)")
    }

    @Test nonisolated func subshellLineKeepsATrailingSemicolonOrAmpersandValid() {
        #expect(CommandWaitShell.subshellLine("a;") == "( a; )")
        #expect(CommandWaitShell.subshellLine("make &") == "( make & )")
    }
}
