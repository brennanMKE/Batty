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
        ]
        #expect(expected.count == 37)
        #expect(Set(ShortcutAction.allCases.map(\.rawValue)) == expected)
    }
}
