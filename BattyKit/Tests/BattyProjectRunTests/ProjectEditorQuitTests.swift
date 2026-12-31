// ProjectEditorQuitTests.swift

import AppKit
import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Quitting with unsaved Project Editor edits (#0481). Everything goes
/// through `AppStateStore.handleTerminateRequest` and its reply hook, never a
/// real `NSApp.terminate`; windows are real and never shown.
@MainActor
private final class QuitFixture {
    let base = TestTemporaryDirectory.runRoot.appendingPathComponent("batty-quit-\(UUID().uuidString)")
    let store: AppStateStore
    let model: ProjectEditorViewModel
    let projectID: UUID
    var replies: [Bool] = []
    var events: [String] = []
    var confirmAnswer = true

    init() throws {
        try FileManager.default.createDirectory(at: base.appendingPathComponent("root"), withIntermediateDirectories: true)
        store = AppStateStore(
            nameCache: SessionNameCache(fileURL: base.appendingPathComponent("cache.json")),
            projectsFileURL: base.appendingPathComponent("projects.json")
        )
        store.terminateHandler = {}
        let project = Project(name: "Stored", rootPath: base.appendingPathComponent("root").path, color: .violet)
        projectID = project.id
        let projectStore = ProjectStore(fileURL: base.appendingPathComponent("editor-projects.json"))
        try projectStore.upsert(project)
        model = ProjectEditorViewModel(store: projectStore, initialSelection: project.id)
        store.projectEditorModelOverride = { [model] in model }
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    func dirty(_ name: String = "Renamed") {
        model.setName(name)
    }

    func quit(promptsEditor: Bool = true, preconfirmed: PreconfirmedQuit = PreconfirmedQuit()) -> NSApplication.TerminateReply {
        store.handleTerminateRequest(
            promptsEditor: promptsEditor,
            preconfirmedQuit: preconfirmed,
            confirm: { [unowned self] _ in
                events.append("confirm")
                return confirmAnswer
            },
            reply: { [unowned self] proceed in
                events.append("reply")
                replies.append(proceed)
            }
        )
    }
}

@MainActor
struct ProjectEditorQuitTests {
    @Test func aDirtyEditorProducesAPendingQuestionAndNoReplyYet() throws {
        let f = try QuitFixture()
        f.dirty()

        #expect(f.quit() == .terminateLater)
        #expect(f.model.pendingNavigation == .terminate)
        #expect(f.replies.isEmpty)
        #expect(f.events.isEmpty, "neither the Quit Batty? alert nor a reply may precede the answer")
    }

    @Test func saveStoresTheEditsAndLetsTheQuitContinueThroughTheQuitAlert() throws {
        let f = try QuitFixture()
        f.dirty("Saved Name")
        _ = f.quit()

        f.model.resolveUnsaved(.save)

        #expect(f.replies == [true])
        #expect(f.events == ["confirm", "reply"], "the editor question comes before the Quit Batty? alert")
        #expect(f.model.isDirty == false)
        #expect(f.model.draft?.name == "Saved Name")
        #expect(f.model.pendingNavigation == nil)
    }

    @Test func aSaveThatFailsCancelsTheQuitAndLeavesTheErrorShowing() throws {
        let f = try QuitFixture()
        f.dirty("")
        _ = f.quit()

        f.model.resolveUnsaved(.save)

        #expect(f.replies == [false])
        #expect(f.events == ["reply"], "no Quit Batty? alert after a failed save")
        #expect(f.model.saveError != nil)
        #expect(f.model.isDirty)
        #expect(f.model.pendingNavigation == nil)
    }

    @Test func discardLetsTheQuitContinueWithoutTouchingTheDraft() throws {
        let f = try QuitFixture()
        f.dirty("Unsaved Edit")
        _ = f.quit()

        f.model.resolveUnsaved(.discard)

        #expect(f.replies == [true])
        #expect(f.model.draft?.name == "Unsaved Edit")
        #expect(f.model.isDirty)
    }

    @Test func cancelCancelsTheQuitAndLeavesTheEditorAsItWas() throws {
        let f = try QuitFixture()
        f.dirty("Unsaved Edit")
        _ = f.quit()

        f.model.resolveUnsaved(.cancel)

        #expect(f.replies == [false])
        #expect(f.events == ["reply"])
        #expect(f.model.draft?.name == "Unsaved Edit")
        #expect(f.model.isDirty)
        #expect(f.model.pendingNavigation == nil)
    }

    @Test func decliningTheQuitAlertAfterDiscardCancelsTheQuit() throws {
        let f = try QuitFixture()
        f.dirty()
        f.confirmAnswer = false
        _ = f.quit()

        f.model.resolveUnsaved(.discard)

        #expect(f.events == ["confirm", "reply"])
        #expect(f.replies == [false])
        #expect(f.model.isDirty, "a quit cancelled by the alert must not have thrown the edits away")
    }

    @Test func aSecondQuitRequestCancelsTheFirstAndDismissesTheQuestion() throws {
        let f = try QuitFixture()
        f.dirty()
        f.model.presentForQuit = { [model = f.model] in model.pendingNavigation == nil }
        #expect(f.quit() == .terminateLater)

        #expect(f.quit() == .terminateCancel)
        #expect(f.replies == [false])
        #expect(f.model.pendingNavigation == nil)
        f.model.resolveUnsaved(.discard)
        #expect(f.replies == [false], "nothing is left pending to answer")
    }

    @Test func anotherNavigationReplacingThePendingQuitCancelsIt() throws {
        let f = try QuitFixture()
        f.dirty()
        _ = f.quit()

        f.model.requestNavigation(.closeWindow)

        #expect(f.replies == [false])
        #expect(f.model.pendingNavigation == .closeWindow)
    }

    @Test func closingTheWindowWhileAQuitIsPendingCancelsIt() throws {
        let f = try QuitFixture()
        f.dirty()
        _ = f.quit()

        f.model.abandonQuit()

        #expect(f.replies == [false])
        #expect(f.model.pendingNavigation == nil)
    }

    @Test func aWindowThatCannotShowTheQuestionCancelsTheQuitAtOnce() throws {
        let f = try QuitFixture()
        f.dirty()
        f.model.presentForQuit = { false }

        #expect(f.quit() == .terminateCancel)
        #expect(f.replies.isEmpty, "an immediate answer is the return value, not a reply")
        #expect(f.model.pendingNavigation == nil)
        #expect(f.events.isEmpty)
    }

    @Test func aCleanEditorQuitsNowAfterOnlyTheQuitAlert() throws {
        let f = try QuitFixture()
        #expect(f.model.isDirty == false)

        #expect(f.quit() == .terminateNow)
        #expect(f.events == ["confirm"])
        #expect(f.replies.isEmpty)
        #expect(f.model.pendingNavigation == nil)
    }

    @Test func aCleanEditorStillHonoursACancelledQuitAlert() throws {
        let f = try QuitFixture()
        f.confirmAnswer = false

        #expect(f.quit() == .terminateCancel)
        #expect(f.replies.isEmpty)
    }

    @Test func noEditorQuitsNowAfterOnlyTheQuitAlert() throws {
        let f = try QuitFixture()
        f.store.projectEditorModelOverride = { nil }

        #expect(f.quit() == .terminateNow)
        #expect(f.events == ["confirm"])
        #expect(f.replies.isEmpty)
    }

    @Test func aQuitSkipsTheEditorQuestionWhenToldNotToPrompt() throws {
        let f = try QuitFixture()
        f.dirty("Unsaved Edit")

        #expect(f.quit(promptsEditor: false) == .terminateNow)
        #expect(f.model.pendingNavigation == nil)
        #expect(f.model.draft?.name == "Unsaved Edit")
        #expect(f.quit(promptsEditor: true) == .terminateLater)
    }

    @Test func uiTestModeSkipsTheEditorQuestionUnlessTheOverrideIsSet() {
        let mode = QuitConfirmation.testModeEnvVar
        let override = QuitConfirmation.promptEditorOnQuitEnvVar
        #expect(QuitConfirmation.promptsEditorOnQuit(environment: [:]))
        #expect(QuitConfirmation.promptsEditorOnQuit(environment: [override: "1"]), "the override alone changes nothing outside UI-test mode")
        #expect(!QuitConfirmation.promptsEditorOnQuit(environment: [mode: "1"]))
        #expect(!QuitConfirmation.promptsEditorOnQuit(environment: [mode: "1", override: "0"]))
        #expect(QuitConfirmation.promptsEditorOnQuit(environment: [mode: "1", override: "1"]))
    }

    // MARK: - Automatic quit when the last content window closes

    @Test func aDirtyEditorKeepsTheAppRunningWhenTheLastContentWindowCloses() throws {
        let f = try QuitFixture()
        f.dirty()

        f.store.removeWindow(id: f.store.windows[0].id)

        #expect(f.store.windows.isEmpty)
        #expect(f.store.terminationIsScheduled == false, "a held quit schedules no deferred terminate")
        #expect(f.store.quitWhenEditorCloses, "the held quit must be remembered for the editor's close")
    }

    @Test func aCleanEditorDoesNotKeepTheAppRunning() async throws {
        let f = try QuitFixture()
        let terminated = await terminationSignal(of: f.store) {
            f.store.removeWindow(id: f.store.windows[0].id)
        }

        #expect(terminated)
        #expect(f.store.quitWhenEditorCloses == false)
    }

    @Test func closingTheEditorAfterAHeldQuitQuits() async throws {
        let f = try QuitFixture()
        f.dirty()
        f.store.terminateHandler = {}
        f.store.removeWindow(id: f.store.windows[0].id)
        #expect(f.store.quitWhenEditorCloses)
        f.model.revert()
        #expect(f.model.isDirty == false)

        let terminated = await terminationSignal(of: f.store) {
            f.store.projectEditorDidClose()
        }

        #expect(terminated)
        #expect(f.store.quitWhenEditorCloses == false)
    }

    @Test func heldQuitFinishesWhenTheClosedWindowsRootViewIsRebuilt() async throws {
        let f = try QuitFixture()
        f.dirty()
        f.store.terminateHandler = {}
        let closed = f.store.windows[0].id
        f.store.removeWindow(id: closed)
        #expect(f.store.quitWhenEditorCloses)
        _ = RootWindowView(windowID: closed, store: f.store)
        #expect(f.store.windows.isEmpty, "rebuilding the closed window's root view revived its runtime")
        f.model.revert()

        let terminated = await terminationSignal(of: f.store) {
            f.store.projectEditorDidClose()
        }

        #expect(terminated)
    }

    @Test func lastWindowCloseTerminatesWhenItsRootViewIsRebuiltBeforeTheDeferredCheck() async throws {
        let f = try QuitFixture()
        let closed = f.store.windows[0].id

        let terminated = await terminationSignal(of: f.store) {
            f.store.removeWindow(id: closed)
            _ = RootWindowView(windowID: closed, store: f.store)
        }

        #expect(terminated)
    }

    @Test func aContentWindowThatReturnsBeforeTheEditorClosesStopsTheHeldQuit() async throws {
        let f = try QuitFixture()
        f.dirty()
        f.store.removeWindow(id: f.store.windows[0].id)
        #expect(f.store.quitWhenEditorCloses)
        _ = f.store.openWindowRuntime(for: WindowID())

        f.store.projectEditorDidClose()

        #expect(f.store.quitWhenEditorCloses == false)
        #expect(f.store.terminationIsScheduled == false, "the live window state vetoed the quit before anything was scheduled")
    }

    @Test func cancelledQuitWithWindowsOpenLeavesSavingOn() throws {
        let f = try QuitFixture()
        let file = HostLayoutFile(url: f.base.appendingPathComponent(HostLayoutFile.fileName))
        let persistence = HostSessionPersistence(file: file, gate: { true })
        var marks: [Bool] = []
        f.store.hostQuit = HostQuitSequence(persistence: persistence, gate: { true }, setTerminating: { marks.append($0) })
        f.dirty()
        #expect(f.quit() == .terminateLater)
        f.model.resolveUnsaved(.cancel)
        #expect(f.replies == [false])

        f.store.windows[0].addSession(title: "After the cancelled quit")
        #expect(persistence.persist(store: f.store))
        #expect(file.read()?.windows.first?.sessions.last?.title == "After the cancelled quit")
        #expect(marks.isEmpty)
    }

    /// Runs `body` and waits for `terminateHandler` to fire, bounded by a
    /// `MainQueueProgressGuard` as a failure guard only.
    private func terminationSignal(of store: AppStateStore, _ body: () -> Void) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = ResumeOnce(continuation)
            let hangGuard = MainQueueProgressGuard(progress: { 0 }, onExpire: { _ in once.resume(false) })
            once.setOnResumed { @Sendable in hangGuard.cancel() }
            store.terminateHandler = { once.resume(true) }
            body()
            hangGuard.arm()
        }
    }
}

@MainActor
struct ProjectEditorCloseItemTests {
    private func window(identifier: String? = nil) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        if let identifier { window.identifier = NSUserInterfaceItemIdentifier(identifier) }
        return window
    }

    private func sheet() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                            styleMask: [.titled], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        return panel
    }

    @Test func theEditorWindowItselfIsClosed() {
        let store = AppStateStore()
        let editor = window(identifier: ProjectEditorWindowController.windowIdentifier)
        var closed: [NSWindow] = []

        #expect(store.closeProjectEditor(from: editor) { closed.append($0) })
        #expect(closed == [editor])
    }

    @Test func aSheetOverTheEditorResolvesToTheEditorAndIsLeftAlone() {
        let store = AppStateStore()
        let editor = window(identifier: ProjectEditorWindowController.windowIdentifier)
        let overEditor = sheet()
        editor.beginSheet(overEditor)
        defer { editor.endSheet(overEditor) }
        var closed: [NSWindow] = []

        #expect(overEditor.sheetParent === editor)
        #expect(AppStateStore.projectEditorWindow(from: overEditor) === editor)
        #expect(store.closeProjectEditor(from: overEditor) { closed.append($0) }, "the editor, not the sheet, owns the chord")
        #expect(closed.isEmpty, "a sheet blocks closing, so the chord does nothing rather than closing the sheet")
    }

    @Test func theEditorWithAnAttachedSheetIsNotClosed() {
        final class SheetedWindow: NSWindow {
            var stub: NSWindow?
            override var attachedSheet: NSWindow? { stub }
        }
        let store = AppStateStore()
        let editor = SheetedWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                   styleMask: [.titled, .closable], backing: .buffered, defer: true)
        editor.isReleasedWhenClosed = false
        editor.identifier = NSUserInterfaceItemIdentifier(ProjectEditorWindowController.windowIdentifier)
        var closed: [NSWindow] = []
        #expect(store.closeProjectEditor(from: editor) { closed.append($0) })
        #expect(closed == [editor])
        closed = []
        editor.stub = sheet()
        #expect(store.closeProjectEditor(from: editor) { closed.append($0) })
        #expect(closed.isEmpty)
    }

    @Test func otherWindowsAndSheetsOverThemAreNotTheEditor() {
        let store = AppStateStore()
        let settings = window(identifier: "com_apple_SwiftUI_Settings_window")
        let overSettings = sheet()
        settings.beginSheet(overSettings)
        defer { settings.endSheet(overSettings) }
        var closed: [NSWindow] = []

        #expect(!store.closeProjectEditor(from: settings) { closed.append($0) })
        #expect(!store.closeProjectEditor(from: overSettings) { closed.append($0) })
        #expect(!store.closeProjectEditor(from: nil) { closed.append($0) })
        #expect(closed.isEmpty)
    }

    @Test func closeIsEnabledWithNoContentWindowSoTheEditorCanBeClosed() {
        let store = AppStateStore()
        store.terminateHandler = {}
        #expect(store.closeItemIsEnabled, "a content window with a selected Session enables it")

        store.removeWindow(id: store.windows[0].id)

        #expect(store.keyWindowOrFirstRegistered() == nil)
        #expect(store.closeItemIsEnabled)
    }
}

/// The Root, Tab and Git Status repository folder choosers are sheets on the editor window (#0497),
/// so the panel is driven through an injected presenter and never run.
@MainActor
struct ProjectEditorPanelTests {
    private final class Recorder {
        var windows: [NSWindow] = []
        var directories: [URL?] = []
        var completions: [(URL?) -> Void] = []

        var presenter: ProjectEditorPanels.Presenter {
            { [self] panel, window, completion in
                windows.append(window)
                directories.append(panel.directoryURL)
                completions.append(completion)
            }
        }
    }

    private func window() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
    }

    @Test func theRootChooserHangsFromTheEditorWindowAndAppliesTheChosenFolderOnCompletion() throws {
        let f = try QuitFixture()
        let recorder = Recorder()
        let editor = window()
        let chosen = f.base.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        let before = f.model.draft?.rootPath

        ProjectEditorPanels.chooseRoot(for: f.model, window: editor, present: recorder.presenter)

        #expect(recorder.windows == [editor])
        #expect(f.model.draft?.rootPath == before, "nothing applies before the panel completes")
        recorder.completions[0](chosen)
        #expect(f.model.draft?.rootPath == Project.standardizedRoot(chosen.path))
    }

    @Test func aCancelledRootChooserLeavesTheEditorAsItWas() throws {
        let f = try QuitFixture()
        let recorder = Recorder()
        f.dirty("Unsaved Edit")
        let before = f.model.draft

        ProjectEditorPanels.chooseRoot(for: f.model, window: window(), present: recorder.presenter)
        recorder.completions[0](nil)

        #expect(f.model.draft == before)
        #expect(f.model.draft?.name == "Unsaved Edit")
    }

    @Test func theFolderChooserAppliesToTheTabItWasOpenedFor() async throws {
        let f = try QuitFixture()
        let recorder = Recorder()
        let inside = f.base.appendingPathComponent("root/web")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let editor = window()

        ProjectEditorPanels.chooseFolder(for: f.model, tab: 0, window: editor, present: recorder.presenter)
        #expect(recorder.windows == [editor])
        #expect(f.model.selectedPane?.tabs[0].workingDirectory != "web", "nothing applies before the panel completes")
        recorder.completions[0](inside)
        await f.model.folderChoice?.value

        #expect(f.model.selectedPane?.tabs[0].workingDirectory == "web")
        #expect(f.model.saveError == nil)
    }

    @Test func theFolderChooserAppliesToTheRepositoryOfAGitStatusPane() async throws {
        let f = try QuitFixture()
        let recorder = Recorder()
        let inside = f.base.appendingPathComponent("root/repo")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        f.model.setKind(.gitStatus)
        #expect(f.model.selectedPane?.kind == .gitStatus)

        ProjectEditorPanels.chooseFolder(for: f.model, tab: nil, window: window(), present: recorder.presenter)
        recorder.completions[0](inside)
        await f.model.folderChoice?.value

        #expect(f.model.selectedPane?.repositoryPath == "repo")
    }

    @Test func aFolderOutsideTheRootIsRefusedAndAppliesNothing() async throws {
        let f = try QuitFixture()
        let recorder = Recorder()
        let before = f.model.selectedPane?.tabs[0].workingDirectory

        ProjectEditorPanels.chooseFolder(for: f.model, tab: 0, window: window(), present: recorder.presenter)
        recorder.completions[0](f.base)
        await f.model.folderChoice?.value

        #expect(f.model.saveError != nil)
        #expect(f.model.selectedPane?.tabs[0].workingDirectory == before)
    }

    @Test func noWindowMeansNoPanelAndNoChange() throws {
        let f = try QuitFixture()
        let recorder = Recorder()
        f.dirty("Unsaved Edit")

        ProjectEditorPanels.chooseDirectory(startingAt: nil, message: "m", window: nil, present: recorder.presenter) { _ in
            Issue.record("completion must not run without a panel")
        }

        #expect(recorder.completions.isEmpty)
        #expect(f.model.draft?.name == "Unsaved Edit")
    }

    // MARK: - Preconfirmed quit (#0718)

    @Test func preconfirmedQuitSkipsTheQuitAlert() throws {
        let f = try QuitFixture()
        let flag = PreconfirmedQuit()
        flag.mark(.sparkleInstall)

        #expect(f.quit(preconfirmed: flag) == .terminateNow)
        #expect(!f.events.contains("confirm"))
        #expect(flag.pending == nil)
    }

    @Test func ordinaryQuitStillRunsTheQuitAlert() throws {
        let f = try QuitFixture()
        f.confirmAnswer = false

        #expect(f.quit() == .terminateCancel)
        #expect(f.events == ["confirm"])
    }

    @Test func preconfirmedQuitStillAsksAboutADirtyEditor() throws {
        let f = try QuitFixture()
        f.dirty()
        let flag = PreconfirmedQuit()
        flag.mark(.sparkleInstall)

        #expect(f.quit(preconfirmed: flag) == .terminateLater)
        f.model.resolveUnsaved(.save)
        #expect(f.replies == [true])
        #expect(f.events == ["reply"])
    }

    @Test func cancelledPreconfirmedQuitLeavesNoFlag() throws {
        let f = try QuitFixture()
        f.dirty()
        let flag = PreconfirmedQuit()
        flag.mark(.sparkleInstall)

        #expect(f.quit(preconfirmed: flag) == .terminateLater)
        f.model.resolveUnsaved(.cancel)
        #expect(f.replies == [false])
        #expect(flag.pending == nil)

        f.events = []
        f.confirmAnswer = false
        #expect(f.quit(promptsEditor: false, preconfirmed: flag) == .terminateCancel)
        #expect(f.events == ["confirm"])
    }

    @Test func confirmQuitOffNeverPromptsWithOrWithoutTheFlag() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(false, forKey: SettingsPreference.confirmQuitKey)
        let store = AppStateStore(preferences: testDefaults.defaults)
        store.terminateHandler = {}
        let flag = PreconfirmedQuit()

        #expect(store.handleTerminateRequest(promptsEditor: false, preconfirmedQuit: flag, reply: { _ in }) == .terminateNow)
        flag.mark(.sparkleInstall)
        #expect(store.handleTerminateRequest(promptsEditor: false, preconfirmedQuit: flag, reply: { _ in }) == .terminateNow)
        #expect(flag.pending == nil)
    }

    @Test func restartStillAsksAboutADirtyEditor() throws {
        let f = try QuitFixture()
        f.dirty()
        let p = PreconfirmedQuit()
        var reply: NSApplication.TerminateReply?
        HostRestart.request(quitGuard: HostQuitGuard(control: RecordingSuddenTermination()), preconfirmedQuit: p) {
            HostRestart.quitRequestReceived()
            reply = f.quit(preconfirmed: p)
        }
        #expect(reply == .terminateLater)
        #expect(HostRestart.isRequested)
        f.model.resolveUnsaved(.save)
        #expect(f.replies == [true])
        #expect(f.events == ["reply"], "Restart skips the Quit Batty? alert")
        var spawned = 0
        HostRestart.launchRelauncherIfRequested(pid: 1, bundleURL: URL(fileURLWithPath: "/tmp/x.app"), bundleIdentifier: "x", outcomeURL: URL(fileURLWithPath: "/tmp/x.txt")) { _ in
            spawned += 1
            return .success(2)
        }
        #expect(spawned == 1)
        #expect(!HostRestart.isRequested)
    }

    @Test func restartCancelledAtTheEditorSpawnsNothingAndLeavesNoMark() throws {
        let f = try QuitFixture()
        f.dirty()
        let p = PreconfirmedQuit()
        let quitGuard = HostQuitGuard(control: RecordingSuddenTermination())
        HostRestart.request(quitGuard: quitGuard, preconfirmedQuit: p) {
            HostRestart.quitRequestReceived()
            _ = f.quit(preconfirmed: p)
        }
        f.model.resolveUnsaved(.cancel)
        #expect(f.replies == [false])
        HostRestart.cancel(quitGuard: quitGuard)
        var spawned = 0
        HostRestart.launchRelauncherIfRequested(pid: 1, bundleURL: URL(fileURLWithPath: "/tmp/x.app"), bundleIdentifier: "x", outcomeURL: URL(fileURLWithPath: "/tmp/x.txt")) { _ in
            spawned += 1
            return .success(2)
        }
        #expect(spawned == 0)
        #expect(p.pending == nil)
        f.confirmAnswer = false
        #expect(f.quit(promptsEditor: false, preconfirmed: p) == .terminateCancel)
        #expect(f.events.last == "confirm")
    }
}
