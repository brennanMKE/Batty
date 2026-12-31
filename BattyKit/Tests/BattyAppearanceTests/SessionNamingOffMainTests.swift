// SessionNamingOffMainTests.swift

@testable import BattyHostTestSupport
import Foundation
import Observation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

private final class CountingNameSuggester: SessionNameSuggesting {
    private(set) var requestedPaths: [String] = []

    func suggestName(forPath path: String) async -> String? {
        requestedPaths.append(path)
        return "AI Name"
    }
}

private final class CountingSymbolSuggester: SessionSymbolSuggesting {
    private(set) var requestedPaths: [String] = []

    func suggestSymbol(forPath path: String) async -> SessionSymbolSuggestion? {
        requestedPaths.append(path)
        return nil
    }
}

private final class CountingAppearanceSuggester: SessionAppearanceSuggesting {
    private(set) var requestedPaths: [String] = []

    func suggestAppearance(_ request: SessionAppearanceRequest) async -> SessionAppearanceSuggestion? {
        requestedPaths.append(request.path)
        return nil
    }
}

/// Every title a Session had, in order. Registers again inside `onChange`,
/// which runs before the write, so no write is missed.
@MainActor
private final class TitleRecorder {
    private let session: SessionRuntime
    private var before: [String] = []

    init(_ session: SessionRuntime) {
        self.session = session
        watch()
    }

    var titles: [String] { before + [session.title] }

    private func watch() {
        withObservationTracking { _ = session.title } onChange: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.before.append(self.session.title)
                self.watch()
            }
        }
    }
}

/// Naming a Session never waits for its folder's disk (#1108).
@MainActor
final class SessionNamingOffMainTests {
    private let testDefaults = TestDefaults()
    private let held = HeldFolders()
    private let alpha = "/Users/test/alpha"
    private let beta = "/Users/test/beta"
    private let store: AppStateStore
    private var session: SessionRuntime { store.sessions[0] }
    private var tab: TabRuntime { session.tree.root.firstLeafPane.tabs[0] }

    init() {
        let defaults = testDefaults.defaults
        defaults.set(false, forKey: SettingsPreference.autoNameWithAIKey)
        defaults.set(false, forKey: SettingsPreference.autoAppearanceWithAIKey)
        store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero, homeDirectory: "/Users/test", temporaryDirectory: "/nonexistent"),
            localFolders: held.folders,
            preferences: defaults
        )
        held.disk.addProject(alpha, named: "alpha-name")
        held.disk.addProject(beta, named: "beta-name")
    }

    @MainActor deinit {
        held.disk.releaseAll()
        testDefaults.tearDown()
    }

    /// The Session's part of a report, so exactly one caller waits.
    @discardableResult
    private func move(to folder: String) -> Task<Void, Never>? {
        tab.terminal.configuration.workingDirectory = folder
        return store.handleWorkingDirectoryChange(forTabID: tab.id)
    }

    /// Awaits the held read and lets its time pass.
    private func letTimePass(for wait: Task<Void, Never>?) async {
        #expect(await held.disk.started.next() != nil)
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.advance(by: .seconds(1))
        await wait?.value
    }

    // MARK: - Never on the main thread

    @Test func aPromptInAHeldFolderReturnsWithTheNameUnchanged() async {
        await move(to: alpha)?.value
        #expect(session.title == "alpha-name")
        held.disk.hold(alpha)
        let wait = store.applyReportedWorkingDirectory(alpha, to: tab)
        #expect(wait != nil)
        #expect(await held.disk.started.next() == alpha)
        #expect(session.title == "alpha-name")
        #expect(TabTitleFormatter.chipTitle(for: tab) == "alpha-name")
        held.disk.releaseAll()
        await wait?.value
        #expect(session.title == "alpha-name")
    }

    @Test func noFolderIsReadOnTheMainThread() async throws {
        let appearance = CountingAppearanceSuggester()
        let appearanceClock = TestClock()
        store.appearanceSuggester = appearance
        store.appearanceClock = appearanceClock
        store.preferences.set(true, forKey: SettingsPreference.autoAppearanceWithAIKey)
        held.disk.addFile(alpha + "/.git/config", "[remote \"origin\"]\nurl = git@host.example:o/alpha.git\n")
        held.disk.addFile(alpha + "/.git", kind: .folder)
        await store.applyReportedWorkingDirectory(alpha, to: tab)?.value
        tab.terminal.configuration.workingDirectory = alpha
        #expect(TabTitleFormatter.chipTitle(for: tab) == "alpha-name")
        let settle = try #require(store.appearanceSettleTasks[session.id]?.task)
        #expect(await appearanceClock.waitForSleepers(1))
        await appearanceClock.advance(by: AppStateStore.appearanceSettleInterval)
        await settle.value
        #expect(appearance.requestedPaths == [alpha])

        let symbols = CountingSymbolSuggester()
        store.symbolSuggester = symbols
        store.preferences.set(false, forKey: SettingsPreference.autoAppearanceWithAIKey)
        store.preferences.set(true, forKey: SettingsPreference.autoSymbolWithAIKey)
        await move(to: beta)?.value
        await store.symbolSuggestionTasks[session.id]?.task.value
        #expect(symbols.requestedPaths == [beta])

        store.renameSession(id: session.id, to: "Mine")
        await store.clearSessionName(id: session.id)?.value
        #expect(session.title == "beta-name")
        #expect(held.disk.count(.list, alpha) > 0)
        #expect(held.disk.count(.read, alpha + "/.git/config") == 1)
        #expect(!held.disk.touchedTheMainThread)
    }

    // MARK: - When the name changes

    @Test func theNameChangesOnceFromOldToNew() async {
        await move(to: alpha)?.value
        let recorder = TitleRecorder(session)
        let wait = move(to: beta)
        #expect(session.title == "alpha-name")
        await wait?.value
        #expect(recorder.titles == ["alpha-name", "beta-name"])
    }

    @Test func aKeptNameAppliesInTheSameTurn() async {
        await move(to: alpha)?.value
        await move(to: beta)?.value
        let recorder = TitleRecorder(session)
        let wait = move(to: alpha)
        #expect(session.title == "alpha-name")
        await wait?.value
        #expect(recorder.titles == ["beta-name", "alpha-name"])
    }

    @Test func aRememberedNameNeedsNoRead() {
        store.nameCache.record(path: alpha, name: "Mine")
        #expect(move(to: alpha) == nil)
        #expect(session.title == "Mine")
        #expect(held.disk.calls.isEmpty)
    }

    @Test func aChangedProjectFileRenamesAtTheNextPrompt() async {
        await move(to: alpha)?.value
        held.disk.addProject(alpha, named: "renamed")
        await move(to: alpha)?.value
        #expect(session.title == "renamed")
    }

    // MARK: - Order of the answers

    @Test func cdTwiceBeforeTheFirstAnswerUsesTheLastFolder() async {
        held.disk.hold(alpha)
        let first = move(to: alpha)
        #expect(await held.disk.started.next() == alpha)
        await move(to: beta)?.value
        #expect(session.title == "beta-name")
        held.disk.releaseAll()
        #expect(await held.returned.next(where: { $0 == "/Users/test/alpha" }) != nil)
        await first?.value
        #expect(session.title == "beta-name")
    }

    @Test func cdAwayAndBackUsesTheAnswerOnce() async {
        held.disk.hold(alpha)
        let recorder = TitleRecorder(session)
        let first = move(to: alpha)
        #expect(await held.disk.started.next() == alpha)
        let away = move(to: beta)
        let back = move(to: alpha)
        held.disk.releaseAll()
        await first?.value
        await away?.value
        await back?.value
        #expect(recorder.titles == ["Session 1", "alpha-name"])
        #expect(held.disk.count(.list, alpha) == 1)
    }

    /// Inside the pwd callback libghostty's own folder is still the old one.
    @Test func anAnswerThatBeatsLibghosttysUpdateStillApplies() async {
        tab.terminal.configuration.workingDirectory = beta
        await store.applyReportedWorkingDirectory(alpha, to: tab)?.value
        #expect(session.anchorLocalFolder?.path == beta)
        #expect(session.title == "alpha-name")
    }

    @Test func aRenameWhileWaitingWins() async {
        held.disk.hold(alpha)
        let wait = move(to: alpha)
        #expect(await held.disk.started.next() == alpha)
        store.renameSession(id: session.id, to: "Mine")
        held.disk.releaseAll()
        #expect(await held.returned.next() == alpha)
        await wait?.value
        #expect(session.title == "Mine")
        #expect(session.titleOverride)
    }

    @Test func aSplitWhileWaitingKeepsTheTitle() async {
        held.disk.hold(alpha)
        let wait = move(to: alpha)
        #expect(await held.disk.started.next() == alpha)
        session.tree.splitFocusedPane(direction: .horizontal)
        held.disk.releaseAll()
        await wait?.value
        #expect(session.title == "Session 1")
    }

    @Test func closingTheSessionWhileWaitingWritesNothing() async throws {
        let other = try #require(store.addSession(title: nil, workingDirectory: alpha))
        let before = other.title
        held.disk.hold(alpha)
        let wait = store.handleWorkingDirectoryChange(forTabID: other.tree.root.firstLeafPane.tabs[0].id)
        #expect(await held.disk.started.next() == alpha)
        store.removeSession(id: other.id)
        #expect(other.nameRequest == nil)
        held.disk.releaseAll()
        #expect(await held.returned.next() == alpha)
        await wait?.value
        #expect(other.title == before)
    }

    // MARK: - No answer

    @Test func noAnswerAfterAMoveShowsTheDefaultName() async {
        await move(to: alpha)?.value
        held.disk.hold(beta)
        let wait = move(to: beta)
        #expect(session.title == "alpha-name")
        await letTimePass(for: wait)
        #expect(session.title == "Session 1")
    }

    @Test func noAnswerInTheSameFolderKeepsTheName() async {
        await move(to: alpha)?.value
        held.disk.hold(alpha)
        await letTimePass(for: move(to: alpha))
        #expect(session.title == "alpha-name")
        // And at every later prompt, without another wait.
        await move(to: alpha)?.value
        #expect(session.title == "alpha-name")
    }

    @Test func aRestoredNameSurvivesADeadFolder() async {
        session.title = "restored"
        held.disk.hold(alpha)
        await letTimePass(for: move(to: alpha))
        #expect(session.title == "restored")
    }

    @Test func aLateAnswerChangesNothingUntilTheNextPrompt() async {
        await move(to: beta)?.value
        #expect(await held.returned.next() == beta)
        held.disk.hold(alpha)
        await letTimePass(for: move(to: alpha))
        #expect(session.title == "Session 1")
        held.disk.releaseAll()
        #expect(await held.returned.next() == alpha)
        #expect(session.title == "Session 1")
        move(to: alpha)
        #expect(session.title == "alpha-name")
    }

    @Test func aDeadFolderIsNotSentToTheSuggester() async {
        let suggester = CountingNameSuggester()
        store.nameSuggester = suggester
        store.preferences.set(true, forKey: SettingsPreference.autoNameWithAIKey)
        held.disk.addFolder("/Users/test/notes", ["a.txt"])
        held.disk.hold("/Users/test/notes")
        await letTimePass(for: move(to: "/Users/test/notes"))
        #expect(store.nameSuggestionTasks[session.id] == nil)
        #expect(suggester.requestedPaths.isEmpty)
        // Nothing was memoized for it: once it answers it is asked about.
        held.disk.releaseAll()
        #expect(await held.returned.next() != nil)
        await move(to: "/Users/test/notes")?.value
        await store.nameSuggestionTasks[session.id]?.task.value
        #expect(suggester.requestedPaths == ["/Users/test/notes"])
        #expect(session.title == "AI Name")
    }

    @Test func aClearedNameFallsBackToTheFoldersOwnWithoutAnAnswer() async {
        tab.terminal.configuration.workingDirectory = alpha
        store.renameSession(id: session.id, to: "Mine")
        held.disk.hold(alpha)
        await letTimePass(for: store.clearSessionName(id: session.id))
        #expect(session.title == "alpha")
        #expect(!session.titleOverride)
    }
}
