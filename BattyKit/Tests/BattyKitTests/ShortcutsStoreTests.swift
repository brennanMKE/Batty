// ShortcutsStoreTests.swift

import Foundation
import SwiftUI
import Testing
@testable import BattyKit

@MainActor
@Suite("ShortcutsStore")
struct ShortcutsStoreTests {
    private let testDefaults = TestDefaultsBag()

    private func makeDefaults() -> UserDefaults {
        testDefaults.make()
    }

    @Test func defaultsLoadWhenEmpty() {
        let defaults = makeDefaults()
        let store = ShortcutsStore(userDefaults: defaults)
        for action in ShortcutAction.allCases {
            #expect(store.binding(for: action) == action.defaultBinding)
        }
    }

    @Test func remindMeDefaultsToCommandShiftRAndCollidesWithNoOtherDefault() {
        let binding = ShortcutAction.remindMe.defaultBinding
        #expect(binding == ShortcutBinding(key: "r", modifiers: EventModifiers([.command, .shift]).rawValue))
        #expect(ShortcutAction.remindMe.displayName == "Remind Me…")
        for action in ShortcutAction.allCases where action != .remindMe {
            #expect(action.defaultBinding != binding, "\(action.rawValue)")
        }
        #expect(!ShortcutsStore.reservedShortcuts.contains(binding))
    }

    @Test func toggleRemindersDefaultsToOptionCommandR() {
        #expect(ShortcutAction.toggleReminders.defaultBinding
            == ShortcutBinding(key: "r", modifiers: EventModifiers([.command, .option]).rawValue))
        #expect(ShortcutAction.toggleReminders.displayName == "Show Reminders")
    }

    @Test func jumpToLatestBellDefaultsToOptionCommandJ() {
        #expect(ShortcutAction.jumpToLatestBell.defaultBinding
            == ShortcutBinding(key: "j", modifiers: EventModifiers([.command, .option]).rawValue))
        #expect(ShortcutAction.jumpToLatestBell.displayName == "Jump to Latest Unread Bell")
    }

    @Test func newRemoteTerminalDefaultsToOptionCommandT() {
        #expect(ShortcutAction.newRemoteTerminal.defaultBinding
            == ShortcutBinding(key: "t", modifiers: EventModifiers([.command, .option]).rawValue))
        #expect(ShortcutAction.newRemoteTerminal.displayName == "New Remote Terminal\u{2026}")
    }

    @Test func createRemoteTerminalDefaultsToControlCommandT() {
        #expect(ShortcutAction.createRemoteTerminal.defaultBinding
            == ShortcutBinding(key: "t", modifiers: EventModifiers([.command, .control]).rawValue))
        #expect(ShortcutAction.createRemoteTerminal.displayName == "New Remote Terminal")
        #expect(Array(ShortcutAction.allCases.suffix(11)) == [.createRemoteTerminal, .newLocalTab, .takeControl, .observeOnly, .retryRemoteTab, .forgetRemoteTerminal, .endRemoteTerminal, .reconnectLastRemoteTerminal, .toggleRemoteTerminals, .disconnectRemoteTab, .switchSession], "the catalog is append-only")
    }

    // MARK: - Disconnect and End Remote Terminal (#1331)

    private static let blobKey = "co.sstools.Batty.keyboardShortcuts"
    private static let optionCommandW = ShortcutBinding(key: "w", modifiers: EventModifiers([.command, .option]).rawValue)
    private static let another = ShortcutBinding(key: "e", modifiers: EventModifiers([.command, .control, .option]).rawValue)

    /// What a Batty from before Disconnect saved: every action it knew, End
    /// Remote Terminal on ⌥⌘W, and what the user `changed`.
    private func saveAsOlderBatty(_ defaults: UserDefaults, _ changed: [ShortcutAction: ShortcutBinding] = [:]) throws {
        var blob: [String: ShortcutBinding] = [:]
        for action in ShortcutAction.allCases where action != .disconnectRemoteTab { blob[action.rawValue] = action.defaultBinding }
        blob[ShortcutAction.endRemoteTerminal.rawValue] = Self.optionCommandW
        for (action, binding) in changed { blob[action.rawValue] = binding }
        defaults.set(try JSONEncoder().encode(blob), forKey: Self.blobKey)
    }

    private func dispatched(_ chord: ShortcutBinding, _ store: ShortcutsStore) -> ShortcutAction? {
        BattyShortcuts.action(for: chord, in: store, isOpen: { _ in true })
    }

    @Test func disconnectDefaultsToOptionCommandWAndEndHasNoKey() {
        #expect(ShortcutAction.disconnectRemoteTab.defaultBinding == Self.optionCommandW)
        #expect(ShortcutAction.disconnectRemoteTab.displayName == "Disconnect")
        #expect(!ShortcutsStore.isReserved(Self.optionCommandW))
        #expect(ShortcutAction.endRemoteTerminal.defaultBinding.isUnbound)
        #expect(ShortcutAction.endRemoteTerminal.displayName == "End Remote Terminal\u{2026}")
        #expect(dispatched(Self.optionCommandW, ShortcutsStore(userDefaults: makeDefaults())) == .disconnectRemoteTab)
    }

    @Test func anOldBlobGivesOptionCommandWToDisconnect() throws {
        let defaults = makeDefaults()
        try saveAsOlderBatty(defaults, [.newTab: Self.another])
        let store = ShortcutsStore(userDefaults: defaults)
        #expect(store.binding(for: .endRemoteTerminal).isUnbound)
        #expect(store.binding(for: .disconnectRemoteTab) == Self.optionCommandW)
        #expect(dispatched(Self.optionCommandW, store) == .disconnectRemoteTab)
        #expect(store.binding(for: .newTab) == Self.another, "what the user changed stays")
        for action in ShortcutAction.allCases where action != .newTab {
            #expect(store.binding(for: action) == action.defaultBinding, "\(action.rawValue)")
        }
    }

    @Test func anOldBlobKeepsAnotherKeyOnEnd() throws {
        let defaults = makeDefaults()
        try saveAsOlderBatty(defaults, [.endRemoteTerminal: Self.another])
        let store = ShortcutsStore(userDefaults: defaults)
        #expect(store.binding(for: .endRemoteTerminal) == Self.another)
        #expect(store.binding(for: .disconnectRemoteTab) == Self.optionCommandW)
    }

    /// Whether End was still on the same key or not.
    @Test func anActionTheUserPutOnOptionCommandWKeepsIt() throws {
        for action in ShortcutAction.allCases where action != .endRemoteTerminal && action != .disconnectRemoteTab {
            for end in [Self.optionCommandW, Self.another] {
                let defaults = makeDefaults()
                try saveAsOlderBatty(defaults, [action: Self.optionCommandW, .endRemoteTerminal: end])
                let store = ShortcutsStore(userDefaults: defaults)
                #expect(dispatched(Self.optionCommandW, store) == action)
                #expect(store.binding(for: .disconnectRemoteTab).isUnbound, "\(action.rawValue)")
                #expect(store.collisions(Self.optionCommandW, excluding: action).isEmpty, "\(action.rawValue)")
            }
        }
    }

    @Test func endGetsOptionCommandWBackOnlyFromTheUser() throws {
        let defaults = makeDefaults()
        try saveAsOlderBatty(defaults)
        ShortcutsStore(userDefaults: defaults).setBinding(Self.another, for: .newTab)
        #expect(ShortcutsStore(userDefaults: defaults).binding(for: .endRemoteTerminal).isUnbound)

        ShortcutsStore(userDefaults: defaults).setBinding(Self.optionCommandW, for: .endRemoteTerminal)
        let store = ShortcutsStore(userDefaults: defaults)
        #expect(store.binding(for: .endRemoteTerminal) == Self.optionCommandW)
        #expect(dispatched(Self.optionCommandW, store) == .endRemoteTerminal)
        #expect(store.collisions(Self.optionCommandW, excluding: .endRemoteTerminal) == [.disconnectRemoteTab], "Settings says so")

        store.resetToDefault(.endRemoteTerminal)
        #expect(dispatched(Self.optionCommandW, ShortcutsStore(userDefaults: defaults)) == .disconnectRemoteTab)
    }

    @Test func aChangedDisconnectStays() {
        let defaults = makeDefaults()
        ShortcutsStore(userDefaults: defaults).setBinding(Self.another, for: .disconnectRemoteTab)
        let store = ShortcutsStore(userDefaults: defaults)
        #expect(store.binding(for: .disconnectRemoteTab) == Self.another)
        #expect(dispatched(Self.optionCommandW, store) == nil)
    }

    @Test func loadingWritesNothing() throws {
        let defaults = makeDefaults()
        _ = ShortcutsStore(userDefaults: defaults)
        #expect(defaults.data(forKey: Self.blobKey) == nil)
        try saveAsOlderBatty(defaults, [.newTab: Self.another])
        let saved = defaults.data(forKey: Self.blobKey)
        let first = ShortcutsStore(userDefaults: defaults).bindings
        #expect(defaults.data(forKey: Self.blobKey) == saved)
        #expect(ShortcutsStore(userDefaults: defaults).bindings == first, "the next launch gives the same")
    }

    /// An older Batty reads what it knows of a new blob, and drops Disconnect
    /// when it saves. End has no key there either, so nothing moves twice.
    @Test func aBlobSavedByAnOlderBattyMigratesAgain() throws {
        let defaults = makeDefaults()
        ShortcutsStore(userDefaults: defaults).setBinding(Self.another, for: .newTab)
        let new = try JSONDecoder().decode([String: ShortcutBinding].self, from: try #require(defaults.data(forKey: Self.blobKey)))
        let asOlderReadsIt = new.filter { $0.key != ShortcutAction.disconnectRemoteTab.rawValue }
        #expect(asOlderReadsIt[ShortcutAction.endRemoteTerminal.rawValue]?.isUnbound == true)
        #expect(asOlderReadsIt.count == ShortcutAction.allCases.count - 1)

        defaults.set(try JSONEncoder().encode(asOlderReadsIt), forKey: Self.blobKey)
        let store = ShortcutsStore(userDefaults: defaults)
        #expect(store.binding(for: .newTab) == Self.another)
        #expect(store.binding(for: .endRemoteTerminal).isUnbound)
        #expect(store.binding(for: .disconnectRemoteTab) == Self.optionCommandW)
    }

    @Test func switchSessionDefaultsToCommandK() {
        let commandK = ShortcutBinding(key: "k", modifiers: EventModifiers([.command]).rawValue)
        #expect(ShortcutAction.switchSession.defaultBinding == commandK)
        #expect(ShortcutAction.switchSession.displayName == "Switch Session\u{2026}")
        #expect(ShortcutAction.switchSession.gate == nil)
        let store = ShortcutsStore(userDefaults: makeDefaults())
        #expect(BattyShortcuts.action(for: commandK, in: store, isOpen: { _ in false }) == .switchSession)
    }

    /// Bindings saved by an older Batty don't name the new action.
    @Test func anActionTheUserPutOnCommandKKeepsIt() throws {
        let commandK = ShortcutBinding(key: "k", modifiers: EventModifiers([.command]).rawValue)
        for action in ShortcutAction.allCases where action != .switchSession {
            let defaults = makeDefaults()
            defaults.set(try JSONEncoder().encode([action.rawValue: commandK]), forKey: "co.sstools.Batty.keyboardShortcuts")
            let store = ShortcutsStore(userDefaults: defaults)
            #expect(BattyShortcuts.action(for: commandK, in: store, isOpen: { _ in true }) == action)
            #expect(store.collisions(commandK, excluding: .switchSession) == [action], "Settings says that the chord is taken")
        }
    }

    @Test func aChangedSwitchSessionShortcutLeavesCommandK() {
        let store = ShortcutsStore(userDefaults: makeDefaults())
        let other = ShortcutBinding(key: "k", modifiers: EventModifiers([.command, .shift]).rawValue)
        store.setBinding(other, for: .switchSession)
        #expect(BattyShortcuts.action(for: other, in: store, isOpen: { _ in true }) == .switchSession)
        #expect(BattyShortcuts.action(for: ShortcutAction.switchSession.defaultBinding, in: store, isOpen: { _ in true }) == nil)
    }

    @Test func reconnectLastRemoteTerminalIsUnbound() {
        #expect(ShortcutAction.reconnectLastRemoteTerminal.defaultBinding.isUnbound)
        #expect(ShortcutAction.reconnectLastRemoteTerminal.displayName == "Reconnect Last Remote Terminal")
    }

    @Test func createRemoteTerminalDefaultCollidesWithNoOtherDefault() {
        let binding = ShortcutAction.createRemoteTerminal.defaultBinding
        for action in ShortcutAction.allCases where action != .createRemoteTerminal {
            #expect(action.defaultBinding != binding, "\(action.rawValue)")
        }
        #expect(!ShortcutsStore.reservedShortcuts.contains(binding))
    }

    /// The File item's ⌥ and ⌥⇧ alternates add one modifier to ⌃⌘T.
    @Test func remoteSplitAlternateChordsAreFree() {
        let alternates = [
            ShortcutBinding(key: "t", modifiers: EventModifiers([.command, .control, .option]).rawValue),
            ShortcutBinding(key: "t", modifiers: EventModifiers([.command, .control, .option, .shift]).rawValue),
        ]
        for binding in alternates {
            for action in ShortcutAction.allCases {
                #expect(action.defaultBinding != binding, "\(action.rawValue)")
            }
            #expect(!ShortcutsStore.reservedShortcuts.contains(binding))
        }
    }

    @Test func newRemoteTerminalDefaultCollidesWithNoOtherDefault() {
        let binding = ShortcutAction.newRemoteTerminal.defaultBinding
        for action in ShortcutAction.allCases where action != .newRemoteTerminal {
            #expect(action.defaultBinding != binding, "\(action.rawValue)")
        }
        #expect(!ShortcutsStore.reservedShortcuts.contains(binding))
    }

    @Test func jumpToLatestBellDefaultCollidesWithNoOtherDefault() {
        let binding = ShortcutAction.jumpToLatestBell.defaultBinding
        for action in ShortcutAction.allCases where action != .jumpToLatestBell {
            #expect(action.defaultBinding != binding, "\(action.rawValue)")
        }
        #expect(!ShortcutsStore.reservedShortcuts.contains(binding))
    }

    @Test func toggleRemindersDefaultCollidesWithNoOtherDefault() {
        let binding = ShortcutAction.toggleReminders.defaultBinding
        for action in ShortcutAction.allCases where action != .toggleReminders {
            #expect(action.defaultBinding != binding, "\(action.rawValue)")
        }
        #expect(!ShortcutsStore.reservedShortcuts.contains(binding))
    }

    @Test func toggleSidebarStyleDefaultsToOptionCommandB() {
        #expect(ShortcutAction.toggleSidebarStyle.defaultBinding
            == ShortcutBinding(key: "b", modifiers: EventModifiers([.command, .option]).rawValue))
        #expect(ShortcutAction.toggleSidebarStyle.displayName == "Toggle Symbols-Only Sidebar")
    }

    @Test func toggleSidebarStyleDefaultCollidesWithNoOtherDefault() {
        let binding = ShortcutAction.toggleSidebarStyle.defaultBinding
        for action in ShortcutAction.allCases where action != .toggleSidebarStyle {
            #expect(action.defaultBinding != binding, "\(action.rawValue)")
        }
        #expect(!ShortcutsStore.reservedShortcuts.contains(binding))
    }

    @Test func bindingRoundTripsThroughUserDefaults() {
        let defaults = makeDefaults()
        let store1 = ShortcutsStore(userDefaults: defaults)
        let custom = ShortcutBinding(key: "k", modifiers: EventModifiers([.command]).rawValue)
        store1.setBinding(custom, for: .closeTab)

        let store2 = ShortcutsStore(userDefaults: defaults)
        #expect(store2.binding(for: .closeTab) == custom)
    }

    @Test func collisionsReportOtherActions() {
        let defaults = makeDefaults()
        let store = ShortcutsStore(userDefaults: defaults)
        let combo = ShortcutBinding(key: "x", modifiers: EventModifiers([.command]).rawValue)
        store.setBinding(combo, for: .newTab)
        store.setBinding(combo, for: .closeTab)

        let hits = store.collisions(combo, excluding: .newTab)
        #expect(hits.contains(.closeTab))
        #expect(!hits.contains(.newTab))
    }

    @Test func unboundActionsDoNotCollideButASharedChordStillDoes() {
        let store = ShortcutsStore(userDefaults: makeDefaults())
        store.setBinding(.unbound, for: .newTab)
        #expect(store.binding(for: .takeControl).isUnbound)
        #expect(store.binding(for: .observeOnly).isUnbound)
        #expect(store.binding(for: .retryRemoteTab).isUnbound)
        #expect(store.binding(for: .forgetRemoteTerminal).isUnbound)
        #expect(store.collisions(.unbound, excluding: .takeControl).isEmpty)
        #expect(store.collisions(store.binding(for: .newLocalTab), excluding: .newLocalTab).isEmpty)

        let combo = ShortcutBinding(key: "j", modifiers: EventModifiers([.command, .control, .option]).rawValue)
        store.setBinding(combo, for: .takeControl)
        store.setBinding(combo, for: .observeOnly)
        #expect(store.collisions(combo, excluding: .takeControl) == [.observeOnly])
    }

    @Test func sidebarStyleBindingReportsACollision() {
        let store = ShortcutsStore(userDefaults: makeDefaults())
        let optionCmdB = ShortcutAction.toggleSidebarStyle.defaultBinding
        store.setBinding(optionCmdB, for: .newTab)
        #expect(store.collisions(optionCmdB, excluding: .newTab) == [.toggleSidebarStyle])
    }

    @Test func isReservedFlagsCmdQ() {
        let cmdQ = ShortcutBinding(key: "q", modifiers: EventModifiers([.command]).rawValue)
        #expect(ShortcutsStore.isReserved(cmdQ))

        let cmdComma = ShortcutBinding(key: ",", modifiers: EventModifiers([.command]).rawValue)
        #expect(ShortcutsStore.isReserved(cmdComma))

        let cmdK = ShortcutBinding(key: "k", modifiers: EventModifiers([.command]).rawValue)
        #expect(!ShortcutsStore.isReserved(cmdK))
    }

    @Test func resetToDefaultFlipsCustomizedBinding() {
        let defaults = makeDefaults()
        let store = ShortcutsStore(userDefaults: defaults)
        let custom = ShortcutBinding(key: "z", modifiers: EventModifiers([.command]).rawValue)
        store.setBinding(custom, for: .newTab)
        #expect(store.binding(for: .newTab) == custom)

        store.resetToDefault(.newTab)
        #expect(store.binding(for: .newTab) == ShortcutAction.newTab.defaultBinding)
    }

    @Test func resetAllToDefaultsClearsAll() {
        let defaults = makeDefaults()
        let store = ShortcutsStore(userDefaults: defaults)
        let custom = ShortcutBinding(key: "z", modifiers: EventModifiers([.command]).rawValue)
        store.setBinding(custom, for: .newTab)
        store.setBinding(custom, for: .closeTab)

        store.resetAllToDefaults()
        for action in ShortcutAction.allCases {
            #expect(store.binding(for: action) == action.defaultBinding)
        }
    }

    @Test func partialPersistedBlobFallsBackToDefaultsForMissingActions() throws {
        let defaults = makeDefaults()
        let partial: [String: ShortcutBinding] = [
            ShortcutAction.newTab.rawValue: ShortcutBinding(
                key: "y", modifiers: EventModifiers([.command]).rawValue
            )
        ]
        let data = try JSONEncoder().encode(partial)
        defaults.set(data, forKey: "co.sstools.Batty.keyboardShortcuts")

        let store = ShortcutsStore(userDefaults: defaults)
        #expect(store.binding(for: .newTab).key == "y")
        #expect(store.binding(for: .closeTab) == ShortcutAction.closeTab.defaultBinding)
        #expect(store.binding(for: .newSession) == ShortcutAction.newSession.defaultBinding)
    }

    @Test func exitShellIsInCatalogWithADistinctDefaultBinding() {
        #expect(ShortcutAction.allCases.contains(.exitShell))
        #expect(!ShortcutAction.exitShell.displayName.isEmpty)

        let expected = ShortcutBinding(key: "x", modifiers: EventModifiers([.command, .shift]).rawValue)
        #expect(ShortcutAction.exitShell.defaultBinding == expected)
        #expect(!ShortcutsStore.isReserved(ShortcutAction.exitShell.defaultBinding))

        // Must not collide with the "Cut" chord (⌘X) the shortcut was
        // deliberately chosen to avoid (#0309).
        let cut = ShortcutBinding(key: "x", modifiers: EventModifiers([.command]).rawValue)
        #expect(ShortcutAction.exitShell.defaultBinding != cut)
    }

    @Test func resizeSplitActionsAreInCatalogWithDistinctCmdCtrlArrowBindings() {
        let actions: [(ShortcutAction, ShortcutBinding.SpecialKey)] = [
            (.resizeSplitLeft, .leftArrow),
            (.resizeSplitRight, .rightArrow),
            (.resizeSplitUp, .upArrow),
            (.resizeSplitDown, .downArrow),
        ]
        for (action, specialKey) in actions {
            #expect(ShortcutAction.allCases.contains(action))
            #expect(!action.displayName.isEmpty)

            let expected = ShortcutBinding(
                key: specialKey.rawValue,
                modifiers: EventModifiers([.command, .control]).rawValue
            )
            #expect(action.defaultBinding == expected)
            #expect(!ShortcutsStore.isReserved(action.defaultBinding))

            // Must not collide with the Cmd-Option-arrow focus-pane bindings
            // (#0325's chord-collision check): same key, different modifier.
            let focusPaneEquivalent = ShortcutBinding(
                key: specialKey.rawValue,
                modifiers: EventModifiers([.command, .option]).rawValue
            )
            #expect(action.defaultBinding != focusPaneEquivalent)
        }
    }

    @Test func everyActionHasAUniqueDefaultBinding() {
        var seen: [ShortcutBinding: ShortcutAction] = [:]
        for action in ShortcutAction.allCases where !action.defaultBinding.isUnbound {
            let binding = action.defaultBinding
            if let existing = seen[binding] {
                Issue.record("\(action) and \(existing) share default binding \(binding)")
            }
            seen[binding] = action
        }
    }

    @Test func unknownActionIdsInPersistedBlobAreIgnored() throws {
        let defaults = makeDefaults()
        let blob: [String: ShortcutBinding] = [
            "someFutureAction": ShortcutBinding(
                key: "z", modifiers: EventModifiers([.command]).rawValue
            ),
            ShortcutAction.closeTab.rawValue: ShortcutBinding(
                key: "k", modifiers: EventModifiers([.command]).rawValue
            )
        ]
        let data = try JSONEncoder().encode(blob)
        defaults.set(data, forKey: "co.sstools.Batty.keyboardShortcuts")

        let store = ShortcutsStore(userDefaults: defaults)
        #expect(store.binding(for: .closeTab).key == "k")
    }
}
