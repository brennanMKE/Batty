// CommandWaitCLITests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct CommandWaitCLITests {
    @Test nonisolated func waitWithoutCommandIsRejected() {
        #expect(CommandWaitCLI.validationError(wait: true, timeout: nil, command: nil) == "--wait requires -c/--command")
        #expect(CommandWaitCLI.validationError(wait: true, timeout: nil, command: "")?.hasPrefix("--command is empty") == true)
    }

    @Test nonisolated func anEmptyCommandIsRefused() {
        #expect(CommandWaitCLI.validationError(wait: false, timeout: nil, command: "")?.hasPrefix("--command is empty") == true)
        #expect(CommandWaitCLI.validationError(wait: false, timeout: nil, command: nil) == nil)
        #expect(throws: (any Error).self) { try ServerStartCommand.parse(["--port", "8083", "--", ""]) }
    }

    @Test nonisolated func multiLineCommandWithoutWaitIsRejected() {
        #expect(CommandWaitCLI.validationError(wait: false, timeout: nil, command: "a\nb") == LaunchCommandRule.newlineError)
        #expect(CommandWaitCLI.validationError(wait: false, timeout: nil, command: "a\r\nb") == LaunchCommandRule.newlineError)
    }

    @Test nonisolated func singleLineCommandWithoutWaitIsAccepted() {
        #expect(CommandWaitCLI.validationError(wait: false, timeout: nil, command: "echo hi") == nil)
    }

    @Test nonisolated func timeoutWithoutWaitIsRejected() {
        #expect(CommandWaitCLI.validationError(wait: false, timeout: 5, command: "ls") == "--timeout requires --wait")
    }

    @Test nonisolated func nonPositiveTimeoutIsRejected() {
        #expect(CommandWaitCLI.validationError(wait: true, timeout: 0, command: "ls") == "--timeout must be a positive number of seconds")
        #expect(CommandWaitCLI.validationError(wait: true, timeout: -1, command: "ls") == "--timeout must be a positive number of seconds")
    }

    @Test nonisolated func nonFiniteAndHugeTimeoutsAreRejected() {
        #expect(CommandWaitCLI.validationError(wait: true, timeout: .infinity, command: "ls") == "--timeout must be a positive number of seconds")
        #expect(CommandWaitCLI.validationError(wait: true, timeout: .nan, command: "ls") == "--timeout must be a positive number of seconds")
        #expect(CommandWaitCLI.validationError(wait: true, timeout: 1e300, command: "ls") == "--timeout must be at most 86400 seconds")
        #expect(CommandWaitCLI.validationError(wait: true, timeout: 86_401, command: "ls") == "--timeout must be at most 86400 seconds")
        #expect(CommandWaitCLI.validationError(wait: true, timeout: 86_400, command: "ls") == nil)
    }

    @Test nonisolated func parsingRejectsAnOutOfRangeTimeoutAsAUsageError() {
        do {
            _ = try TabNewCommand.parse(["-c", "true", "--wait", "--timeout", "inf"])
            Issue.record("tab new accepted --timeout inf")
        } catch {
            #expect(TabNewCommand.message(for: error) == "--timeout must be a positive number of seconds")
            #expect(TabNewCommand.exitCode(for: error) == .validationFailure)
        }
        do {
            _ = try PaneSplitCommand.parse(["-c", "true", "--wait", "--timeout", "1e300"])
            Issue.record("pane split accepted --timeout 1e300")
        } catch {
            #expect(PaneSplitCommand.message(for: error) == "--timeout must be at most 86400 seconds")
            #expect(PaneSplitCommand.exitCode(for: error) == .validationFailure)
        }
        #expect(throws: Never.self) { try TabNewCommand.parse(["-c", "true", "--wait", "--timeout", "86400"]) }
    }

    @Test nonisolated func timeoutPropertyAdvertisesTheMaximum() {
        #expect(CommandWaitCLI.waitProperties()["timeout"]?.maximum == 86_400)
        #expect(CommandWaitCLI.timeoutDescription.contains("86400"))
    }

    @Test nonisolated func multiLineCommandIsRejectedWithWait() {
        #expect(CommandWaitCLI.validationError(wait: true, timeout: nil, command: "a\nb") == "--wait needs a single-line command")
        #expect(CommandWaitCLI.validationError(wait: true, timeout: 30, command: "ls") == nil)
    }

    @Test nonisolated func exitZeroIsSuccess() {
        let outcome = CommandWaitCLI.exit(for: .exited, exitCode: 0, timeoutSeconds: 600)
        #expect(outcome.status == 0)
        #expect(outcome.message == nil)
    }

    @Test nonisolated func nonZeroExitIsCommandFailedWithTheCode() {
        let outcome = CommandWaitCLI.exit(for: .exited, exitCode: 3, timeoutSeconds: 600)
        #expect(outcome.status == XPCExitCode.commandFailed)
        #expect(outcome.message == "command exited 3")
    }

    @Test nonisolated func missingExitCodeIsWaitIncomplete() {
        let outcome = CommandWaitCLI.exit(for: .exited, exitCode: nil, timeoutSeconds: 600)
        #expect(outcome.status == XPCExitCode.waitIncomplete)
        #expect(outcome.message == "command finished without an exit status")
    }

    @Test nonisolated func timedOutSaysStillRunningAfterTheTimeout() {
        #expect(CommandWaitCLI.exit(for: .timedOut, exitCode: nil, timeoutSeconds: 3).message == "still running after 3 seconds")
        #expect(CommandWaitCLI.exit(for: .timedOut, exitCode: nil, timeoutSeconds: 2.5).message == "still running after 2.5 seconds")
        #expect(CommandWaitCLI.exit(for: .timedOut, exitCode: nil, timeoutSeconds: 3).status == XPCExitCode.waitIncomplete)
    }

    @Test nonisolated func shellNotReadyNotStartedAndTabClosedAreWaitIncomplete() {
        for result in [CommandWaitResult.shellNotReady, .notStarted, .tabClosed] {
            let outcome = CommandWaitCLI.exit(for: result, exitCode: nil, timeoutSeconds: 10)
            #expect(outcome.status == XPCExitCode.waitIncomplete)
            #expect(outcome.message?.isEmpty == false)
        }
    }

    @Test nonisolated func newWaitCodesAreDistinctFromRequestFailed() {
        let codes: Set<Int32> = [XPCExitCode.commandFailed, XPCExitCode.waitIncomplete, XPCExitCode.requestFailed, 0]
        #expect(codes.count == 4)
    }

    @Test nonisolated func waitDescriptionNamesExitCodes() {
        #expect(CommandWaitCLI.waitDescription.contains("9"))
        #expect(CommandWaitCLI.waitDescription.contains("10"))
    }

    @Test nonisolated func tabClosedMessageSaysThereIsNoExitStatus() {
        let message = CommandWaitCLI.exit(for: .tabClosed, exitCode: nil, timeoutSeconds: 10).message ?? ""
        #expect(message.contains("no exit status"))
        #expect(CommandWaitCLI.waitDescription.contains("`exit N`"))
    }

    @Test nonisolated func noWaitResultIsSuccess() {
        let outcome = CommandWaitCLI.exit(for: nil, exitCode: nil, timeoutSeconds: 600)
        #expect(outcome.status == 0)
        #expect(outcome.message == nil)
    }

    @Test nonisolated func shellNotReadyNamesTheStartBound() {
        let message = CommandWaitCLI.exit(for: .shellNotReady, exitCode: nil, timeoutSeconds: 5).message
        #expect(message?.hasPrefix("not started after 30 seconds") == true)
    }

    @Test nonisolated func clientTimeoutAddsTheStartBoundAndSlack() {
        #expect(CommandWaitCLI.clientTimeout(wait: false, timeout: nil) == 3.0)
        #expect(CommandWaitCLI.clientTimeout(wait: true, timeout: nil) == 640)
        #expect(CommandWaitCLI.clientTimeout(wait: true, timeout: 30) == 70)
    }
}
