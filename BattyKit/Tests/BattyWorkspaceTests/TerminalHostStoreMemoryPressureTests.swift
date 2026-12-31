// TerminalHostStoreMemoryPressureTests.swift

import AppKit
import Foundation
import GhosttyTerminal
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct TerminalHostStoreMemoryPressureTests {
    @MainActor
    private final class Recorder {
        var ids: [ObjectIdentifier] = []
    }

    private let store = TerminalHostStore()
    private let recorder = Recorder()
    private let windowID = WindowID()

    init() {
        let recorder = recorder
        store.redrawTerminalView = { recorder.ids.append(ObjectIdentifier($0)) }
    }

    private func shownTab() throws -> (TabRuntime, AppTerminalView) {
        let tab = TabRuntime()
        let view = try #require(store.terminalView(for: tab, windowID: windowID))
        store.setTabShown(true, forTabID: tab.id)
        store.reportFrame(NSRect(x: 0, y: 0, width: 10, height: 10), forTabID: tab.id)
        return (tab, view)
    }

    @Test func redrawReachesEveryShownTerminal() throws {
        let (_, first) = try shownTab()
        let (_, second) = try shownTab()
        #expect(store.redrawVisibleSurfaces() == 2)
        #expect(Set(recorder.ids) == [ObjectIdentifier(first), ObjectIdentifier(second)])
    }

    @Test func redrawSkipsTabsThatAreNotShown() throws {
        let (_, shown) = try shownTab()
        let hiddenTab = TabRuntime()
        let hidden = try #require(store.terminalView(for: hiddenTab, windowID: windowID))
        store.setTabShown(false, forTabID: hiddenTab.id)
        #expect(store.redrawVisibleSurfaces() == 1)
        #expect(recorder.ids == [ObjectIdentifier(shown)])
        #expect(!recorder.ids.contains(ObjectIdentifier(hidden)))
    }

    @Test func redrawSkipsTerminalsInAnOccludedWindow() throws {
        _ = try shownTab()
        store.setWindowOcclusionVisible(false, forWindowID: windowID)
        #expect(store.redrawVisibleSurfaces() == 0)
        #expect(recorder.ids.isEmpty)
    }

    @Test func redrawSkipsReleasedTabs() throws {
        let (released, releasedView) = try shownTab()
        let (_, kept) = try shownTab()
        store.releaseTerminalView(forTabID: released.id)
        #expect(store.redrawVisibleSurfaces() == 1)
        #expect(recorder.ids == [ObjectIdentifier(kept)])
        #expect(!recorder.ids.contains(ObjectIdentifier(releasedView)))
    }
}
