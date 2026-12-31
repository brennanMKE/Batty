// HostQuitSequenceTests.swift

import AppKit
import Foundation
import HostProtocol
import Testing
@testable import BattyKit
@testable import BattyHostTerminals

/// The last Window closing without a quit (#1098). Windows are real and never
/// shown; the terminating mark is recorded, never the process-wide one.
@MainActor
private final class HeldQuitFixture {
    let file: HostLayoutFile
    let persistence: HostSessionPersistence
    let sequence: HostQuitSequence
    let store = AppStateStore()
    let firstWindow = HeldQuitFixture.window()
    private final class Mark { var values: [Bool] = [] }
    private let mark = Mark()

    var marks: [Bool] { mark.values }
    var isTerminating: Bool { marks.last ?? false }

    init(gateOn: Bool = true) {
        file = HostLayoutFile(url: TestTemporaryDirectory.runRoot
            .appendingPathComponent("held-quit-\(UUID().uuidString)")
            .appendingPathComponent(HostLayoutFile.fileName))
        persistence = HostSessionPersistence(file: file, gate: { gateOn })
        sequence = HostQuitSequence(persistence: persistence, gate: { gateOn }, setTerminating: { [mark] in mark.values.append($0) })
        store.hostQuit = sequence
        store.terminateHandler = {}
        store.registerNSWindow(firstWindow, for: store.windows[0].id)
    }

    static func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    /// `RootWindowView`'s `windowWillClose`, without its view teardown.
    func close(_ window: NSWindow, _ id: WindowID) {
        if store.isLastRegisteredContentWindow(window) { sequence.lastWindowWillClose(store: store) }
        store.unregisterNSWindow(window)
        store.removeWindow(id: id)
    }

    func openWindow(title: String) throws -> (WindowRuntime, NSWindow) {
        let runtime = try #require(store.runtimeForPresentedWindow(WindowID()))
        if runtime.sessions.isEmpty { runtime.addSession(title: title) }
        let window = Self.window()
        store.registerNSWindow(window, for: runtime.id)
        return (runtime, window)
    }

    var savedTabIDs: [UUID] { file.read()?.allTabIDs ?? [] }

    func tabIDs(_ window: WindowRuntime) -> [UUID] {
        window.sessions.flatMap { $0.tree.allPanes.flatMap { $0.tabs.map(\.id) } }
    }

    deinit { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
}

@MainActor
struct HostQuitSequenceTests {
    @Test func layoutIsStillSavedWhenTheLastWindowClosedButBattyStayed() throws {
        let f = HeldQuitFixture()
        let old = try #require(f.tabIDs(f.store.windows[0]).first)
        f.close(f.firstWindow, f.store.windows[0].id)
        let (window, _) = try f.openWindow(title: "New work")
        let pane = try #require(window.sessions.first?.tree.allPanes.first)
        let tab = try #require(pane.tabs.first)
        f.persistence.persist(store: f.store)
        f.sequence.quitIsCertain(store: f.store)

        let snapshot = try #require(HostSessionPersistence.launchSnapshot(file: f.file, gateOn: true))
        #expect(snapshot.allTabIDs.contains(tab.id))
        #expect(!snapshot.allTabIDs.contains(old))
        let info = HostSessionInfo(id: tab.id, pid: 9, cols: 80, rows: 24, createdAt: Date(), state: .running, clientMetadata: HostClientPlacement(paneID: pane.id, sessionID: nil).encoded(), attached: false)
        let plan = HostRestorePlanner.plan(restoredTabIDs: snapshot.allTabIDs, restoredPaneIDs: Set(snapshot.terminalPaneIDs), sessions: [info])
        #expect(plan.claimed.contains(tab.id))
    }

    @Test func windowlessHeldQuitKeepsTheClosedWindowsLayout() throws {
        let f = HeldQuitFixture()
        let tabs = f.tabIDs(f.store.windows[0])
        f.close(f.firstWindow, f.store.windows[0].id)
        let written = try Data(contentsOf: f.file.url)

        #expect(!f.persistence.persist(store: f.store))
        #expect(try Data(contentsOf: f.file.url) == written)
        #expect(f.savedTabIDs == tabs)
    }

    @Test func closingATabAfterAHeldQuitEndsItsTerminal() throws {
        let f = HeldQuitFixture()
        f.close(f.firstWindow, f.store.windows[0].id)
        #expect(f.isTerminating)
        _ = try f.openWindow(title: "New work")
        #expect(f.marks == [true, false])
    }

    @Test func aWindowAppearingBeforeTheDeferredQuitResumesSaving() async throws {
        let f = HeldQuitFixture()
        var terminated = false
        f.store.terminateHandler = { terminated = true }
        f.close(f.firstWindow, f.store.windows[0].id)
        #expect(f.store.terminationIsScheduled)
        let (window, _) = try f.openWindow(title: "New work")
        // The main queue is FIFO, so the deferred check has run after this.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        #expect(!terminated)
        #expect(!f.isTerminating)
        f.persistence.persist(store: f.store)
        #expect(f.savedTabIDs == f.tabIDs(window))
    }

    @Test func reRegisteringTheClosedWindowDoesNotResume() {
        let f = HeldQuitFixture()
        let id = f.store.windows[0].id
        f.close(f.firstWindow, id)
        f.store.registerNSWindow(f.firstWindow, for: id)
        #expect(f.persistence.isFrozen)
        #expect(f.isTerminating)
        #expect(f.sequence.state == .lastWindowClosed)
    }

    @Test func aWindowRegisteringDuringACertainQuitDoesNotResume() throws {
        let f = HeldQuitFixture()
        let tabs = f.tabIDs(f.store.windows[0])
        f.sequence.quitIsCertain(store: f.store)
        _ = try f.openWindow(title: "Too late")
        #expect(f.persistence.isFrozen)
        #expect(f.isTerminating)
        #expect(f.savedTabIDs == tabs)
    }

    @Test func closingTheNewLastWindowFreezesAgainWithItsLayout() throws {
        let f = HeldQuitFixture()
        f.close(f.firstWindow, f.store.windows[0].id)
        let (window, nsWindow) = try f.openWindow(title: "New work")
        let tabs = f.tabIDs(window)
        f.close(nsWindow, window.id)
        #expect(f.persistence.isFrozen)
        #expect(f.isTerminating)
        #expect(f.savedTabIDs == tabs)
    }

    @Test func heldQuitThenEditorClosedKeepsTheFirstFinalWrite() {
        let f = HeldQuitFixture()
        let tabs = f.tabIDs(f.store.windows[0])
        f.close(f.firstWindow, f.store.windows[0].id)
        f.sequence.quitIsCertain(store: f.store)
        #expect(!tabs.isEmpty)
        #expect(f.savedTabIDs == tabs)
        #expect(f.isTerminating)
    }

    @Test func gateOffDoesNothing() throws {
        let f = HeldQuitFixture(gateOn: false)
        let content = Data("kept as it is".utf8)
        try f.file.write(content)
        f.close(f.firstWindow, f.store.windows[0].id)
        #expect(f.marks.isEmpty)
        #expect(!f.persistence.isFrozen)
        _ = try f.openWindow(title: "New work")
        #expect(f.marks.isEmpty)
        #expect(try Data(contentsOf: f.file.url) == content)
    }
}
