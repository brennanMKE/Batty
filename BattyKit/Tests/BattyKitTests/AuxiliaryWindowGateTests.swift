// AuxiliaryWindowGateTests.swift

@testable import BattyHostTestSupport
import AppKit
import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

nonisolated private final class PostCounter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func increment() { value.withLock { $0 += 1 } }
    func reset() { value.withLock { $0 = 0 } }
}

/// Menu chords pressed while Settings or Help is key must not reach the
/// content window behind them. These use real, never-shown windows: the
/// classifier reads `styleMask` and `sheetParent`, which a mock would
/// only echo back.
@MainActor
struct AuxiliaryWindowGateTests {
    private func titledWindow(identifier: String? = nil) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        if let identifier { window.identifier = NSUserInterfaceItemIdentifier(identifier) }
        return window
    }

    private func registeredContentWindow(in store: AppStateStore) -> NSWindow {
        let window = titledWindow()
        store.registerNSWindow(window, for: store.windows[0].id)
        return window
    }

    // MARK: - Classifier

    @Test func aRegisteredContentWindowIsNotAuxiliary() {
        let store = AppStateStore()
        let content = registeredContentWindow(in: store)
        #expect(content.styleMask.contains(.titled))
        #expect(!store.isAuxiliaryWindow(content))
    }

    @Test func anUnregisteredTitledWindowIsAuxiliary() {
        let store = AppStateStore()
        let settings = titledWindow(identifier: "com_apple_SwiftUI_Settings_window")
        let help = titledWindow(identifier: "help")
        #expect(store.isAuxiliaryWindow(settings))
        #expect(store.isAuxiliaryWindow(help))
    }

    @Test func nonActivatingPanelsAndBorderlessWindowsAreNotAuxiliary() {
        let store = AppStateStore()
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        let borderless = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                                  styleMask: [], backing: .buffered, defer: true)
        borderless.isReleasedWhenClosed = false

        #expect(panel.styleMask.contains(.titled))
        #expect(!borderless.styleMask.contains(.titled))
        #expect(!store.isAuxiliaryWindow(panel))
        #expect(!store.isAuxiliaryWindow(borderless))
    }

    @Test func aSheetIsJudgedByTheWindowItHangsFrom() {
        let store = AppStateStore()
        let content = registeredContentWindow(in: store)
        let settings = titledWindow(identifier: "com_apple_SwiftUI_Settings_window")
        let overContent = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                                  styleMask: [.titled], backing: .buffered, defer: true)
        overContent.isReleasedWhenClosed = false
        let overSettings = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                                   styleMask: [.titled], backing: .buffered, defer: true)
        overSettings.isReleasedWhenClosed = false

        content.beginSheet(overContent)
        settings.beginSheet(overSettings)
        defer {
            content.endSheet(overContent)
            settings.endSheet(overSettings)
        }

        #expect(overContent.sheetParent === content)
        #expect(overSettings.sheetParent === settings)
        #expect(!store.isAuxiliaryWindow(overContent))
        #expect(store.isAuxiliaryWindow(overSettings))
    }

    @Test func aChildWindowIsJudgedByTheWindowItHangsFrom() {
        let store = AppStateStore()
        let content = registeredContentWindow(in: store)
        let settings = titledWindow(identifier: "com_apple_SwiftUI_Settings_window")
        let overContent = titledWindow()
        let overSettings = titledWindow()
        content.addChildWindow(overContent, ordered: .above)
        settings.addChildWindow(overSettings, ordered: .above)
        defer {
            content.removeChildWindow(overContent)
            settings.removeChildWindow(overSettings)
        }

        #expect(overContent.parent === content)
        #expect(!store.isAuxiliaryWindow(overContent))
        #expect(store.isAuxiliaryWindow(overSettings))
    }

    @Test func nilIsNotAuxiliary() {
        #expect(!AppStateStore().isAuxiliaryWindow(nil))
    }

    /// A standalone open panel (Git Status > Change Directory...) is titled,
    /// so menu chords do not reach the terminal behind it.
    @Test func aStandaloneOpenPanelIsAuxiliary() {
        let panel = NSOpenPanel()
        #expect(AppStateStore().isAuxiliaryWindow(panel))
    }

    @Test func aTitledPanelThatIsNotNonActivatingIsAuxiliary() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                            styleMask: [.titled, .utilityWindow], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        #expect(AppStateStore().isAuxiliaryWindow(panel))
    }

    @Test func theRegistryDecidesNotTheWindowsIdentifier() {
        let store = AppStateStore()
        let window = titledWindow(identifier: "com_apple_SwiftUI_Settings_window")
        #expect(store.isAuxiliaryWindow(window))
        store.registerNSWindow(window, for: store.windows[0].id)
        #expect(!store.isAuxiliaryWindow(window))
        store.unregisterNSWindow(window)
    }

    // MARK: - Key-window state

    @Test func auxiliaryWindowIsKeyReadsTheKeyWindowProvider() {
        let store = AppStateStore()
        let settings = titledWindow()
        let content = registeredContentWindow(in: store)

        store.keyWindowProvider = { settings }
        #expect(store.auxiliaryWindowIsKey)
        store.keyWindowProvider = { content }
        #expect(!store.auxiliaryWindowIsKey)
        store.keyWindowProvider = { nil }
        #expect(!store.auxiliaryWindowIsKey)
    }

    // MARK: - Menu target

    @Test func menuTargetIsNilOnlyWhileAnAuxiliaryWindowIsKey() {
        let store = AppStateStore()
        let content = store.windows[0]
        #expect(store.menuTargetWindow(projectEditorIsKey: false, projectPickerIsKey: false, auxiliaryWindowIsKey: false)?.id == content.id)
        #expect(store.menuTargetWindow(projectEditorIsKey: false, projectPickerIsKey: false, auxiliaryWindowIsKey: true) == nil)
    }

    @Test func enablementAndCLIResolutionIgnoreTheAuxiliaryKeyState() {
        let store = AppStateStore()
        let content = store.windows[0]
        store.keyWindowProvider = { self.titledWindow() }
        #expect(store.auxiliaryWindowIsKey)

        #expect(store.menuTargetWindow() == nil)
        #expect(store.keyWindowOrFirstRegistered()?.id == content.id)
        #expect(store.defaultTargetWindow()?.id == content.id)
        #expect(store.focusedSessionIDFallback() == content.selectedSession?.id)
    }

    @Test func menuTargetComesBackWhenAContentWindowIsKeyAgain() {
        let store = AppStateStore()
        let content = store.windows[0]
        let contentWindow = registeredContentWindow(in: store)
        let settings = titledWindow()

        store.keyWindowProvider = { settings }
        #expect(store.menuTargetWindow() == nil)
        store.keyWindowProvider = { contentWindow }
        #expect(store.menuTargetWindow()?.id == content.id)
    }

    @Test func theFocusedTerminalTabIsNilWhileAnAuxiliaryWindowIsKey() {
        let store = AppStateStore()
        let expected = store.windows[0].selectedSession?.focusedTerminalPane?.activeTab
        #expect(expected != nil)

        #expect(store.focusedTerminalTab(projectEditorIsKey: false, auxiliaryWindowIsKey: false)?.id == expected?.id)
        #expect(store.focusedTerminalTab(projectEditorIsKey: false, auxiliaryWindowIsKey: true) == nil)
    }

    // MARK: - Dispatchers

    @Test func exitShellSendsNothingWhileAnAuxiliaryWindowIsKey() {
        let store = AppStateStore()

        let baseline = recordingExitShell { ExitDispatcher.sendExit(store: store) }
        #expect(!baseline.events.isEmpty, "baseline: with no auxiliary window key the shell is sent exit")

        store.keyWindowProvider = { self.titledWindow() }
        let gated = recordingExitShell { ExitDispatcher.sendExit(store: store) }
        #expect(gated.events.isEmpty)
    }

    @Test func pasteGoesToTheStandardActionAndNeverToTheTerminalWhileAnAuxiliaryWindowIsKey() async throws {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(PasteStrictness.alwaysOnMultiline.rawValue, forKey: SettingsPreference.pasteStrictnessKey)
        let store = AppStateStore(preferences: testDefaults.defaults)

        store.pasteRequests = PasteRequests(clipboard: FakeClipboard(text: "line one\nline two\n"), clock: TestClock())
        let tabID = try #require(store.focusedTerminalTab).id

        let posted = PostCounter()
        let observer = NotificationCenter.default.addObserver(forName: .battyRequestPaste, object: nil, queue: nil) { note in
            if (note.userInfo?["paste"] as? PendingPaste)?.tabID == tabID { posted.increment() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        var forwarded = 0

        await awaitTaskBounded(PasteDispatcher.handlePasteRequest(store: store))
        #expect(posted.count == 1, "baseline: a content window key requests the paste confirmation")

        posted.reset()
        store.keyWindowProvider = { self.titledWindow() }
        // Swapped only around a synchronous call: other suites use the same seam.
        let savedForwardStandardPaste = PasteDispatcher.forwardStandardPaste
        PasteDispatcher.forwardStandardPaste = { forwarded += 1 }
        let task = PasteDispatcher.handlePasteRequest(store: store)
        PasteDispatcher.forwardStandardPaste = savedForwardStandardPaste
        #expect(task == nil)
        #expect(posted.count == 0, "the paste must not be requested for the terminal behind Settings")
        #expect(forwarded == 1, "the standard paste action must run so a focused Settings text field still pastes")
    }

    @Test func copyGoesToTheStandardActionAndNeverToTheTerminalWhileAnAuxiliaryWindowIsKey() throws {
        let store = AppStateStore()
        let focused = try #require(store.focusedTerminalTab)
        let recorder = CopyRecorder()
        defer { recorder.restore() }
        recorder.selection = true

        CopyDispatcher.handleCopyRequest(store: store)
        #expect(recorder.copiedTabIDs == [focused.id] && recorder.forwards == 0, "baseline: a content window key copies from the focused Tab")

        recorder.copiedTabIDs = []
        store.keyWindowProvider = { self.titledWindow() }
        CopyDispatcher.handleCopyRequest(store: store)
        #expect(recorder.copiedTabIDs.isEmpty, "the copy must not come from the terminal behind Settings")
        #expect(recorder.forwards == 1, "the standard copy action must run so a focused Settings text field still copies")
    }

    // MARK: - Attached sheet

    private func sheetedContentWindow(in store: AppStateStore) -> SheetedWindow {
        let window = SheetedWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                   styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        store.registerNSWindow(window, for: store.windows[0].id)
        return window
    }

    private func sheetPanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                            styleMask: [.titled], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        return panel
    }

    @Test func menuTargetWindowIsNilWhileItsWindowHasAnAttachedSheet() {
        let store = AppStateStore()
        let content = store.windows[0]
        #expect(store.menuTargetWindow(projectEditorIsKey: false, projectPickerIsKey: false, auxiliaryWindowIsKey: false, targetHasAttachedSheet: true) == nil)
        #expect(store.menuTargetWindow(projectEditorIsKey: false, projectPickerIsKey: false, auxiliaryWindowIsKey: false, targetHasAttachedSheet: false)?.id == content.id)
    }

    @Test func menuTargetWindowReadsTheTargetWindowsAttachedSheetByDefault() {
        let store = AppStateStore()
        let content = store.windows[0]
        let window = sheetedContentWindow(in: store)
        store.keyWindowProvider = { nil }

        #expect(store.menuTargetWindow()?.id == content.id)
        window.stub = sheetPanel()
        #expect(store.menuTargetWindow() == nil)
        #expect(store.defaultTargetWindow()?.id == content.id)
        #expect(store.keyWindowOrFirstRegistered()?.id == content.id)
        window.stub = nil
        #expect(store.menuTargetWindow()?.id == content.id)
        #expect(store.defaultTargetWindow()?.id == content.id)
        #expect(store.keyWindowOrFirstRegistered()?.id == content.id)
    }

    @Test func newItemRouteIsNoneWhileTheTargetWindowHasAnAttachedSheet() {
        let store = AppStateStore()
        let content = store.windows[0]
        #expect(store.newItemRoute(projectEditorIsKey: false, projectPickerIsKey: false, auxiliaryWindowIsKey: false, targetHasAttachedSheet: true) == .none)
        #expect(store.newItemRoute(projectEditorIsKey: false, projectPickerIsKey: false, auxiliaryWindowIsKey: false, targetHasAttachedSheet: false) == .newSession(content.id))
        #expect(store.newItemRoute(projectEditorIsKey: true, projectPickerIsKey: false, auxiliaryWindowIsKey: false, targetHasAttachedSheet: true) == .newProject)
    }

    @Test func focusedTerminalTabIsNilWhileTheTargetWindowHasAnAttachedSheet() {
        let store = AppStateStore()
        let expected = store.windows[0].selectedSession?.focusedTerminalPane?.activeTab
        #expect(expected != nil)

        #expect(store.focusedTerminalTab(projectEditorIsKey: false, auxiliaryWindowIsKey: false, targetHasAttachedSheet: true) == nil)
        #expect(store.focusedTerminalTab(projectEditorIsKey: false, auxiliaryWindowIsKey: false, targetHasAttachedSheet: false)?.id == expected?.id)
    }

    @Test func exitShellSendsNothingWhileTheTargetWindowHasAnAttachedSheet() {
        let store = AppStateStore()
        let window = sheetedContentWindow(in: store)

        let baseline = recordingExitShell { ExitDispatcher.sendExit(store: store) }
        #expect(!baseline.events.isEmpty, "baseline: with no sheet attached the shell is sent exit")

        window.stub = sheetPanel()
        let gated = recordingExitShell { ExitDispatcher.sendExit(store: store) }
        #expect(gated.events.isEmpty)
    }

    @Test func pasteGoesToTheStandardActionWhileTheTargetWindowHasAnAttachedSheet() async throws {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(PasteStrictness.alwaysOnMultiline.rawValue, forKey: SettingsPreference.pasteStrictnessKey)
        let store = AppStateStore(preferences: testDefaults.defaults)
        let window = sheetedContentWindow(in: store)

        store.pasteRequests = PasteRequests(clipboard: FakeClipboard(text: "line one\nline two\n"), clock: TestClock())
        let tabID = try #require(store.focusedTerminalTab).id

        let posted = PostCounter()
        let observer = NotificationCenter.default.addObserver(forName: .battyRequestPaste, object: nil, queue: nil) { note in
            if (note.userInfo?["paste"] as? PendingPaste)?.tabID == tabID { posted.increment() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        var forwarded = 0

        await awaitTaskBounded(PasteDispatcher.handlePasteRequest(store: store))
        #expect(posted.count == 1, "baseline: with no sheet attached the paste confirmation is requested")

        posted.reset()
        window.stub = sheetPanel()
        // Swapped only around a synchronous call: other suites use the same seam.
        let savedForwardStandardPaste = PasteDispatcher.forwardStandardPaste
        PasteDispatcher.forwardStandardPaste = { forwarded += 1 }
        let task = PasteDispatcher.handlePasteRequest(store: store)
        PasteDispatcher.forwardStandardPaste = savedForwardStandardPaste
        #expect(task == nil)
        #expect(posted.count == 0, "the paste must not be requested for the terminal behind the sheet")
        #expect(forwarded == 1, "the standard paste action must run so a text field in the sheet still pastes")
    }

    @Test func pasteConfirmStillSendsWhileTheConfirmationSheetIsAttached() throws {
        let store = AppStateStore()
        let window = sheetedContentWindow(in: store)
        window.stub = sheetPanel()
        let expected = store.windows[0].selectedSession?.focusedTerminalPane?.activeTab
        #expect(expected != nil)

        let saved = PasteDispatcher.sendText
        defer { PasteDispatcher.sendText = saved }
        var sent: [(UUID, String)] = []
        PasteDispatcher.sendText = { tab, text in sent.append((tab.id, text)) }

        PasteDispatcher.confirm(PendingPaste(text: "a\nb\n", tabID: try #require(expected).id), store: store)
        #expect(sent.count == 1)
        #expect(sent.first?.0 == expected?.id)
        #expect(sent.first?.1 == "a\nb\n")
    }

    @Test func paletteExitShellStillSendsWhileThePaletteSheetIsAttached() {
        let store = AppStateStore()
        let window = sheetedContentWindow(in: store)
        window.stub = sheetPanel()

        let rec = recordingExitShell {
            CommandPaletteView(isPresented: .constant(true), store: store).dispatch(.exitShell)
        }
        #expect(rec.events == [.paste("exit"), .pressReturn])
    }
}

/// A window whose `attachedSheet` is stubbed: a never-shown window reports
/// none even after `beginSheet`.
private final class SheetedWindow: NSWindow {
    var stub: NSWindow?
    override var attachedSheet: NSWindow? { stub }
}

@MainActor
struct AuxiliaryWindowCloseTests {
    @Test func anAuxiliaryWindowWithAnAttachedSheetIsLeftAlone() {
        let store = AppStateStore()
        let settings = SheetedWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                     styleMask: [.titled, .closable], backing: .buffered, defer: true)
        settings.isReleasedWhenClosed = false
        var closed: [NSWindow] = []
        #expect(store.closeAuxiliaryWindow(from: settings) { closed.append($0) })
        #expect(closed == [settings])
        closed = []
        settings.stub = sheetPanel()
        #expect(store.closeAuxiliaryWindow(from: settings) { closed.append($0) })
        #expect(closed.isEmpty)
    }

    private func titledWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    private func sheetPanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                            styleMask: [.titled], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        return panel
    }

    @Test func theAuxiliaryWindowItselfIsClosed() {
        let store = AppStateStore()
        let settings = titledWindow()
        var closed: [NSWindow] = []
        #expect(store.closeAuxiliaryWindow(from: settings) { closed.append($0) })
        #expect(closed == [settings])
    }

    @Test func aSheetOverTheAuxiliaryWindowIsLeftAlone() {
        let store = AppStateStore()
        let settings = titledWindow()
        let sheet = sheetPanel()
        settings.beginSheet(sheet)
        defer { settings.endSheet(sheet) }
        var closed: [NSWindow] = []
        #expect(store.closeAuxiliaryWindow(from: sheet) { closed.append($0) })
        #expect(closed.isEmpty)
    }

    @Test func aChildWindowOfTheAuxiliaryWindowIsLeftAlone() {
        let store = AppStateStore()
        let settings = titledWindow()
        let child = titledWindow()
        settings.addChildWindow(child, ordered: .above)
        defer { settings.removeChildWindow(child) }
        var closed: [NSWindow] = []
        #expect(store.closeAuxiliaryWindow(from: child) { closed.append($0) })
        #expect(closed.isEmpty)
    }

    @Test func aSheetOverAContentWindowIsNotHandled() {
        let store = AppStateStore()
        let content = titledWindow()
        store.registerNSWindow(content, for: store.windows[0].id)
        let sheet = sheetPanel()
        content.beginSheet(sheet)
        defer { content.endSheet(sheet) }
        var closed: [NSWindow] = []
        #expect(!store.closeAuxiliaryWindow(from: sheet) { closed.append($0) })
        #expect(!store.closeAuxiliaryWindow(from: content) { closed.append($0) })
        #expect(closed.isEmpty)
    }

    @Test func nilIsNotHandled() {
        var closed: [NSWindow] = []
        #expect(!AppStateStore().closeAuxiliaryWindow(from: nil) { closed.append($0) })
        #expect(closed.isEmpty)
    }
}
