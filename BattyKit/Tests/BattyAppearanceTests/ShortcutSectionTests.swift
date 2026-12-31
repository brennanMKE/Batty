// ShortcutSectionTests.swift

import SwiftUI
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

    @Test func theBellFeedShortcutIsInItsSection() {
        #expect(ShortcutSection.allCases.filter { $0.actions.contains(.toggleBellFeed) } == [.bellFeedAndReminders])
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
            "newRemoteTerminal", "createRemoteTerminal", "newLocalTab",
            "takeControl", "observeOnly", "retryRemoteTab", "forgetRemoteTerminal",
            "endRemoteTerminal", "reconnectLastRemoteTerminal", "toggleRemoteTerminals", "disconnectRemoteTab", "switchSession",
        ]
        #expect(expected.count == 49)
        #expect(Set(ShortcutAction.allCases.map(\.rawValue)) == expected)
    }

    @Test func gatedActionsAreHiddenWhenTheGateIsClosed() {
        let visible = ShortcutAction.visible(ShortcutAction.allCases, isOpen: { _ in false })
        #expect(!visible.contains(.newRemoteTerminal))
        #expect(!visible.contains(.createRemoteTerminal))
        #expect(visible == ShortcutAction.allCases.filter { $0.gate == nil })
    }

    @Test func gatedActionsAreShownWhenTheGateIsOpen() {
        #expect(ShortcutAction.visible(ShortcutAction.allCases, isOpen: { _ in true }) == ShortcutAction.allCases)
        #expect(ShortcutAction.visible(ShortcutSection.tabs.actions, isOpen: { $0 == .remoteTerminals }).contains(.newRemoteTerminal))
        #expect(ShortcutAction.visible(ShortcutSection.tabs.actions, isOpen: { $0 == .remoteTerminals }).contains(.createRemoteTerminal))
    }

    @Test func onlyTheRemoteActionsAreGated() {
        let remote: Set<ShortcutAction> = [.newRemoteTerminal, .createRemoteTerminal, .newLocalTab, .takeControl, .observeOnly, .retryRemoteTab, .forgetRemoteTerminal, .endRemoteTerminal, .reconnectLastRemoteTerminal, .toggleRemoteTerminals, .disconnectRemoteTab]
        for action in ShortcutAction.allCases {
            #expect(action.gate == (remote.contains(action) ? .remoteTerminals : nil), "\(action.rawValue)")
        }
    }

    @Test func newLocalTabHasNoDefaultBindingAndTheRemoteGate() {
        #expect(ShortcutAction.newLocalTab.defaultBinding.isUnbound)
        #expect(ShortcutAction.newLocalTab.gate == .remoteTerminals)
        #expect(ShortcutAction.newLocalTab.section == .tabs)
        #expect(!ShortcutAction.dispatches(.newLocalTab, isOpen: { _ in false }))
        #expect(Array(ShortcutAction.allCases.suffix(10)) == [.newLocalTab, .takeControl, .observeOnly, .retryRemoteTab, .forgetRemoteTerminal, .endRemoteTerminal, .reconnectLastRemoteTerminal, .toggleRemoteTerminals, .disconnectRemoteTab, .switchSession], "raw values are append-only")
    }

    @Test func toggleRemoteTerminalsIsGatedAndDefaultsToCmdU() {
        let action = ShortcutAction.toggleRemoteTerminals
        #expect(action.defaultBinding == ShortcutBinding(key: "u", modifiers: EventModifiers([.command]).rawValue))
        #expect(action.gate == .remoteTerminals)
        #expect(action.section == .bellFeedAndReminders)
        #expect(action.displayName == "Show Remote Terminals")
        #expect(!action.dispatchesWhileGateClosed)
        #expect(!ShortcutAction.dispatches(action, isOpen: { _ in false }))
        #expect(ShortcutAction.dispatches(action, isOpen: { _ in true }))
    }

    @Test func gateClosedHidesToggleRemoteTerminalsInSettings() {
        #expect(!ShortcutAction.visible(ShortcutSection.bellFeedAndReminders.actions, isOpen: { _ in false }).contains(.toggleRemoteTerminals))
        #expect(ShortcutAction.visible(ShortcutSection.bellFeedAndReminders.actions, isOpen: { _ in true }).contains(.toggleRemoteTerminals))
    }

    @Test func remoteControlActionsAreInTabsWithNoDefaultChord() {
        for action in [ShortcutAction.takeControl, .observeOnly, .retryRemoteTab, .forgetRemoteTerminal] {
            #expect(action.defaultBinding.isUnbound)
            #expect(action.gate == .remoteTerminals)
            #expect(action.section == .tabs)
            #expect(!action.dispatchesWhileGateClosed)
            #expect(!ShortcutAction.dispatches(action, isOpen: { _ in false }))
        }
        #expect(ShortcutAction.takeControl.displayName == "Take Control")
        #expect(ShortcutAction.observeOnly.displayName == "Observe Only")
        #expect(ShortcutAction.retryRemoteTab.displayName == "Try Again")
        #expect(ShortcutAction.forgetRemoteTerminal.displayName == "Forget")
        let tabs = ShortcutSection.tabs.actions
        #expect(Array(tabs.suffix(7)) == [.takeControl, .observeOnly, .retryRemoteTab, .forgetRemoteTerminal, .disconnectRemoteTab, .endRemoteTerminal, .reconnectLastRemoteTerminal])
    }

    @Test func disconnectEndAndReconnectLastAreGatedTabsActions() {
        for action in [ShortcutAction.disconnectRemoteTab, .endRemoteTerminal, .reconnectLastRemoteTerminal] {
            #expect(action.gate == .remoteTerminals)
            #expect(action.section == .tabs)
            #expect(!action.dispatchesWhileGateClosed)
            #expect(!ShortcutAction.dispatches(action, isOpen: { _ in false }))
            #expect(ShortcutAction.dispatches(action, isOpen: { _ in true }))
        }
    }

    @Test func onlyTheSheetActionDispatchesWhileGateClosed() {
        #expect(!ShortcutAction.dispatches(.createRemoteTerminal, isOpen: { _ in false }))
        #expect(ShortcutAction.dispatches(.newRemoteTerminal, isOpen: { _ in false }))
        #expect(ShortcutAction.dispatches(.createRemoteTerminal, isOpen: { _ in true }))
        #expect(ShortcutAction.dispatches(.newRemoteTerminal, isOpen: { _ in true }))
        for action in ShortcutAction.allCases where action.gate == nil {
            #expect(ShortcutAction.dispatches(action, isOpen: { _ in false }), "\(action.rawValue)")
        }
    }
}
