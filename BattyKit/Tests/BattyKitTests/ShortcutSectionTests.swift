// ShortcutSectionTests.swift

import Testing
@testable import BattyKit

struct ShortcutSectionTests {

    @Test func everyActionAppearsInExactlyOneSection() {
        let listed = ShortcutSection.allCases.flatMap(\.actions)
        #expect(listed.count == Set(listed).count)
        #expect(listed.count == ShortcutAction.allCases.count)
        #expect(Set(listed) == Set(ShortcutAction.allCases))
    }

    @Test func sectionPropertyAgreesWithSectionActions() {
        for action in ShortcutAction.allCases {
            #expect(action.section.actions.contains(action), "\(action.rawValue)")
        }
        for section in ShortcutSection.allCases {
            for action in section.actions {
                #expect(action.section == section, "\(action.rawValue)")
            }
        }
    }

    @Test func noSectionIsEmpty() {
        for section in ShortcutSection.allCases {
            #expect(!section.actions.isEmpty, "\(section.rawValue)")
        }
    }

    @Test func sectionOrderMatchesTheIssue() {
        #expect(ShortcutSection.allCases.map(\.rawValue) == [
            "sessions", "tabs", "panes", "paneViews",
            "windowAndSidebar", "bellFeedAndReminders", "palettes",
        ])
    }

    @Test func sectionDisplayNamesAreDistinct() {
        let names = ShortcutSection.allCases.map(\.displayName)
        #expect(names.count == Set(names).count)
    }

    @Test func rawValuesAreUnchanged() {
        let expected: Set<String> = [
            "newSession", "closeTab", "newTab",
            "splitHorizontal", "splitVertical", "splitFullHeightColumn", "splitFullWidthRow",
            "splitHorizontalGitStatus", "splitVerticalGitStatus",
            "splitHorizontalProcessStatus", "splitVerticalProcessStatus",
            "splitHorizontalLMStudioDashboard", "splitVerticalLMStudioDashboard",
            "splitHorizontalSystemMetrics", "splitVerticalSystemMetrics",
            "focusPaneLeft", "focusPaneRight", "focusPaneUp", "focusPaneDown",
            "previousTab", "nextTab", "toggleSidebar", "toggleBellFeed",
            "commandPalette", "openQuickly", "layoutPicker", "themeSelector",
            "newWindow", "exitShell",
            "resizeSplitLeft", "resizeSplitRight", "resizeSplitUp", "resizeSplitDown",
            "remindMe", "toggleReminders", "toggleSidebarStyle", "jumpToLatestBell",
            "newRemoteTerminal",
        ]
        #expect(expected.count == 38)
        #expect(Set(ShortcutAction.allCases.map(\.rawValue)) == expected)
    }

    @Test func gatedActionsAreHiddenWhenTheGateIsClosed() {
        let visible = ShortcutAction.visible(ShortcutAction.allCases, isOpen: { _ in false })
        #expect(!visible.contains(.newRemoteTerminal))
        #expect(visible == ShortcutAction.allCases.filter { $0 != .newRemoteTerminal })
    }

    @Test func gatedActionsAreShownWhenTheGateIsOpen() {
        #expect(ShortcutAction.visible(ShortcutAction.allCases, isOpen: { _ in true }) == ShortcutAction.allCases)
        #expect(ShortcutAction.visible(ShortcutSection.tabs.actions, isOpen: { $0 == .remoteTerminals }).contains(.newRemoteTerminal))
    }

    @Test func onlyRemoteActionsAreGated() {
        for action in ShortcutAction.allCases {
            #expect(action.gate == (action == .newRemoteTerminal ? .remoteTerminals : nil), "\(action.rawValue)")
        }
    }
}
