// BattyTabChipAccessibilityTests.swift

import Testing
@testable import BattyKit

@MainActor
struct BattyTabChipAccessibilityTests {
    private func label(
        remoteHelp: String? = nil,
        requestHelp: String? = nil,
        isStartupWaiting: Bool = false,
        showsReadOnlyHint: Bool = false
    ) -> String {
        BattyTabChip.accessibilityLabel(
            title: "zsh",
            remoteHelp: remoteHelp,
            requestHelp: requestHelp,
            isStartupWaiting: isStartupWaiting,
            showsReadOnlyHint: showsReadOnlyHint
        )
    }

    @Test func localLabelIsTheTitle() {
        #expect(label() == "zsh")
        #expect(label(remoteHelp: "") == "zsh")
    }

    @Test func remoteLabelStartsWithTheHelpText() {
        let help = "zsh, on gordon, controller"
        #expect(label(remoteHelp: help) == help)
        #expect(label(remoteHelp: help, isStartupWaiting: true, showsReadOnlyHint: true)
            == "\(help), \(BattyTabChip.startupWaitingHelp), \(BattyTabChip.readOnlyHintText)")
    }

    @Test func aWaitingRequestIsInTheLabel() {
        let help = "zsh, on gordon, controller"
        let mark = RemoteTabStatusText.requestMark(server: "gordon")
        #expect(mark == "A program on gordon is asking for permission")
        #expect(label(remoteHelp: help, requestHelp: mark) == "\(help), \(mark)")
        #expect(label(remoteHelp: help, requestHelp: mark, isStartupWaiting: true) == "\(help), \(mark), \(BattyTabChip.startupWaitingHelp)")
    }

    @Test func labelNamesAWaitingStartupCommand() {
        #expect(label(isStartupWaiting: true) == "zsh, \(BattyTabChip.startupWaitingHelp)")
    }

    @Test func aCommandWithoutItsFolderSaysSo() {
        let notRun = StartupCommandNotRun(command: "make", reason: .folder(UnopenedProjectFolder(root: "/work/app", relative: "web", problem: .missing)))
        let label = BattyTabChip.accessibilityLabel(
            title: "zsh", remoteHelp: nil, isStartupWaiting: false, startupNotRunHelp: notRun.help, showsReadOnlyHint: false)
        #expect(label == "zsh, Startup command not run \u{2014} this Tab\u{2019}s folder, web, doesn\u{2019}t exist")
    }

    @Test func aCommandForATerminalThatMayNotBeNewSaysSo() {
        let notRun = StartupCommandNotRun(command: "make", reason: .uncertainTerminal)
        let label = BattyTabChip.accessibilityLabel(
            title: "zsh", remoteHelp: "zsh, on gordon, controller", isStartupWaiting: false, startupNotRunHelp: notRun.help, showsReadOnlyHint: false)
        #expect(label == "zsh, on gordon, controller, Startup command not run \u{2014} Batty couldn\u{2019}t tell whether this terminal is new. Check it, then run the command yourself.")
    }

    @Test func labelIncludesTheReadOnlyHintWhileShown() {
        #expect(label(showsReadOnlyHint: true) == "zsh, \(BattyTabChip.readOnlyHintText)")
    }

    @Test func valueNamesActiveAndInactive() {
        #expect(BattyTabChip.accessibilityValue(isActive: true, showsUnseenDot: false) == "active")
        #expect(BattyTabChip.accessibilityValue(isActive: false, showsUnseenDot: false) == "inactive")
    }

    @Test func unseenBellsAreAddedOnlyWhileTheDotShows() {
        #expect(BattyTabChip.accessibilityValue(isActive: false, showsUnseenDot: true) == "inactive, unseen bells")
        #expect(!BattyTabChip.accessibilityValue(isActive: false, showsUnseenDot: false).contains("unseen"))
    }
}
