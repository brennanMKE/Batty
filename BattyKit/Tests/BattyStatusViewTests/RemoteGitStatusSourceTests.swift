// RemoteGitStatusSourceTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

@MainActor
private final class GitSourceRecorder {
    var states: [GitStatusPaneState] = []
    var statuses: [RemoteViewStatus] = []
}

private let offersRescan: @MainActor (String) -> [String]? = { _ in ["git/1", ServerCapability.gitRescan] }

@MainActor
private func makeSource(gateOpen: Bool = true, path: String = "~/Developer/Batty", paused: Bool = false,
                        now: @escaping () -> Date = { RemoteDataFixtures.scannedAt },
                        capabilities: @escaping @MainActor (String) -> [String]? = { _ in nil })
    -> (RemoteGitStatusSource, FakeRemoteData, GitSourceRecorder) {
    let data = FakeRemoteData(gateOpen: gateOpen)
    let recorder = GitSourceRecorder()
    let source = RemoteGitStatusSource(server: RemoteDataFixtures.server, data: data, now: now, capabilities: capabilities)
    source.onStatus = { recorder.statuses.append($0) }
    source.start(path: path, paused: paused, onState: { recorder.states.append($0) }, onRefreshing: { _ in
        Issue.record("a remote source never reports refreshing")
    })
    return (source, data, recorder)
}

private let opened = RemoteDataEvent.opened(DataOpened(service: "git", version: 1))
private let filesOpened = RemoteDataEvent.opened(DataOpened(service: "files", version: 1))

private func update(_ update: GitStatusUpdate, seq: UInt64) throws -> RemoteDataEvent {
    .snapshot(seq: seq, json: try RemoteDataFixtures.json(update))
}

private func openedPath(_ open: DataOpen) throws -> String {
    try #require(open.params).decode(GitStatusParams.self).path
}

private func openedTouch(_ open: DataOpen) throws -> Bool? {
    try #require(open.params).decode(GitStatusParams.self).touch
}

private let serverRefusal = GitStatusUpdate(
    state: .scanFailed, failure: GitScanFailure(code: .needsPermissionOnServer, message: "m", accessUnknown: true))

private let snapshotUpdate = GitStatusUpdate(state: .snapshot, status: RemoteDataFixtures.statusFixture())

@MainActor
struct RemoteGitStatusSourceTests {
    // MARK: Subscribing

    @Test func aSignInBringsTheStatusBack() async throws {
        let (source, data, recorder) = makeSource()
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        let needed = RemoteDataFixtures.error(.signInRequired)
        git.send(.needsUser(needed))
        #expect(recorder.statuses.last == .stopped(needed))
        source.setPaused(true)
        source.setPaused(false)
        await source.refresh()
        #expect(data.subscribes.count == 1)
        git.send(opened)
        git.send(try update(snapshotUpdate, seq: 1))
        #expect(recorder.statuses.last == .live)
        #expect(recorder.states.count == 1)
    }

    @Test(arguments: ["~/Developer/Batty", "/private/tmp/x", "~/My Projects/a b"])
    func startSubscribesToGitStatusWithThePathAsTyped(path: String) throws {
        let (source, data, recorder) = makeSource(path: path)
        defer { source.stop() }
        #expect(data.subscribes.count == 1)
        let open = try #require(data.subscribes.first).open
        #expect(open.service == "git")
        #expect(open.version == GitService.version)
        #expect(open.topic == GitService.statusTopic)
        #expect(try openedPath(open) == path)
        #expect(try openedTouch(open) == nil)
        #expect(data.subscribes.first?.paused == false)
        #expect(recorder.statuses == [.connecting])
    }

    @Test func anUntouchedOpenHasNoTouchKey() throws {
        let (source, data, _) = makeSource(path: "~/Developer/r")
        defer { source.stop() }
        guard case .object(let fields) = try #require(data.subscribes.first?.open.params) else {
            Issue.record("the open's params aren't an object")
            return
        }
        #expect(Set(fields.keys) == ["path"])
    }

    @Test func emptyPathAwaitsAFolderAndSubscribesNothing() {
        let (source, data, recorder) = makeSource(path: "")
        defer { source.stop() }
        #expect(recorder.states == [.awaitingFolder])
        #expect(data.subscribes.isEmpty)
        #expect(recorder.statuses.isEmpty)
    }

    @Test func retargetFromAnEmptyPathSubscribesTheNewPath() throws {
        let (source, data, _) = makeSource(path: "")
        defer { source.stop() }
        source.retarget(path: "/srv/repo")
        #expect(data.subscribes.count == 1)
        #expect(try #require(data.subscribes.first).open == RemoteGitStatusSource.statusOpen(path: "/srv/repo"))
    }

    @Test func retargetWhilePausedFromAnEmptyPathSubscribesOnResume() throws {
        let (source, data, recorder) = makeSource(path: "", paused: true)
        defer { source.stop() }
        source.retarget(path: "/srv/repo")
        #expect(data.subscribes.isEmpty)
        #expect(recorder.states.isEmpty)
        source.setPaused(false)
        #expect(data.subscribes.count == 1)
        #expect(try openedPath(try #require(data.subscribes.first).open) == "/srv/repo")
    }

    @Test func startPausedHoldsNothingUntilResumed() {
        let (source, data, recorder) = makeSource(paused: true)
        #expect(data.subscribes.isEmpty)
        #expect(recorder.statuses.isEmpty)
        source.setPaused(false)
        #expect(data.subscribes.count == 1)
        #expect(recorder.statuses == [.connecting])
    }

    @Test func twoSourcesForOneFolderOpenIdenticalSubscriptions() {
        let (firstSource, first, _) = makeSource()
        let (secondSource, second, _) = makeSource()
        defer { firstSource.stop(); secondSource.stop() }
        #expect(first.subscribes.first?.open == second.subscribes.first?.open)
        #expect(RemoteGitStatusSource.statusOpen(path: "~/r") == RemoteGitStatusSource.statusOpen(path: "~/r"))
    }

    @Test func closedGateReportsGateOffAndSubscribesNothing() throws {
        let (source, data, recorder) = makeSource(gateOpen: false)
        #expect(data.subscribes.isEmpty)
        #expect(recorder.statuses == [.gateOff])
        #expect(recorder.states.isEmpty)
        source.retarget(path: "~/other")
        #expect(data.subscribes.isEmpty)
        #expect(recorder.states.isEmpty)
    }

    // MARK: Updates

    @Test func loadingUpdateDeliversLoading() throws {
        let (source, data, recorder) = makeSource()
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(.loading, seq: 1))
        #expect(recorder.states == [.loading])
        #expect(recorder.statuses == [.connecting, .live, .live])
    }

    @Test func snapshotIsDecodedMappedAndDelivered() throws {
        let (source, data, recorder) = makeSource()
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(snapshotUpdate, seq: 1))
        let expected = GitRepositoryStatusMapping.snapshot(from: RemoteDataFixtures.statusFixture(), updatedAt: RemoteDataFixtures.scannedAt)
        #expect(recorder.states == [.snapshot(expected)])
        guard case .snapshot(let snapshot)? = recorder.states.last else { return }
        #expect(snapshot.repoName == "Batty")
        #expect(snapshot.staged.map(\.path) == ["a.txt"])
    }

    @Test func undecodablePayloadIsDroppedAndKeepsTheLastState() throws {
        let (source, data, recorder) = makeSource()
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(.loading, seq: 1))
        git.send(.snapshot(seq: 2, json: Data("{\"nope\":1}".utf8)))
        #expect(recorder.states == [.loading])
        // The bad payload didn't advance the seq.
        git.send(try update(snapshotUpdate, seq: 2))
        #expect(recorder.states.count == 2)
    }

    @Test func aRepeatedSeqIsDeliveredOnce() throws {
        let (source, data, recorder) = makeSource()
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(.loading, seq: 3))
        git.send(try update(.loading, seq: 3))
        git.send(try update(.loading, seq: 2))
        #expect(recorder.states == [.loading])
    }

    @Test func seqCountResetsOnOpened() throws {
        let (source, data, recorder) = makeSource()
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(.loading, seq: 5))
        git.send(opened)
        git.send(try update(snapshotUpdate, seq: 1))
        #expect(recorder.states.count == 2)
    }

    @Test(arguments: [
        (GitScanFailure(code: .gitUnavailable), "git isn't installed on cameron. On a Mac, install the Command Line Tools."),
        (GitScanFailure(code: .needsPermissionOnServer), RemoteViewStatusText.needsPermission(server: "cameron")),
        (GitScanFailure(code: .timedOut), "git took longer than 10 seconds on cameron. Git Status updates when a scan finishes."),
        (GitScanFailure(code: .outputTooLarge), "The repository on cameron has too many changes to list."),
        (GitScanFailure(code: .failed, message: "fatal: bad object"), "git failed on cameron: fatal: bad object"),
        (GitScanFailure(code: .failed), "git failed on cameron."),
        (GitScanFailure(code: GitScanFailureCode(rawValue: "quantum")), "git failed on cameron (quantum)."),
    ])
    func eachScanFailureCodeHasItsOwnText(failure: GitScanFailure, text: String) throws {
        let (source, data, recorder) = makeSource()
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(try update(GitStatusUpdate(state: .scanFailed, failure: failure), seq: 1))
        #expect(recorder.states == [.scanFailed(text)])
    }

    // MARK: Missing folder

    @Test func notARepositoryStatsTheFolderOverFilesAfterItOpens() async throws {
        let (source, data, recorder) = makeSource(path: "~/Developer/Gone")
        let git = try #require(data.subscriptions.first)
        git.send(try update(.notARepository, seq: 1))
        #expect(recorder.states == [.notARepository(path: "~/Developer/Gone")])
        #expect(data.subscribes.count == 2)
        #expect(data.subscribes.last?.open == RemoteGitStatusSource.filesOpen)
        let files = try #require(data.subscriptions.last)
        #expect(files.requests.isEmpty)
        #expect(source.statTaskForTesting == nil)
        files.send(filesOpened)
        await source.statTaskForTesting?.value
        #expect(files.requests.count == 1)
        let request = try #require(files.requests.first)
        #expect(request.name == FilesService.Request.stat)
        #expect(try #require(request.params).decode(FileStatParams.self).path == "~/Developer/Gone")
        #expect(git.requests.isEmpty)
    }

    private func stat(exists: Bool, kind: FileKind? = nil, denied: Bool? = nil) throws -> JSONValue {
        try JSONValue(encoding: FileStat(resolved: "/Users/b/Developer/Gone", exists: exists, kind: kind, readable: exists, home: "/Users/b",
                                         denied: denied))
    }

    /// Reaches the stat: not a repository, files opened, answered by `respond`.
    private func runStat(_ respond: @escaping (DataRequest) throws(RemoteTerminalError) -> JSONValue)
        async throws -> (RemoteGitStatusSource, FakeRemoteData, GitSourceRecorder) {
        let (source, data, recorder) = makeSource(path: "~/Developer/Gone")
        let git = try #require(data.subscriptions.first)
        git.send(try update(.notARepository, seq: 1))
        let files = try #require(data.subscriptions.last)
        files.respond = respond
        files.send(filesOpened)
        await source.statTaskForTesting?.value
        return (source, data, recorder)
    }

    @Test func missingFolderDeliversFolderMissing() async throws {
        let answer = try stat(exists: false)
        let (_, data, recorder) = try await runStat { _ in answer }
        #expect(recorder.states == [.notARepository(path: "~/Developer/Gone"), .folderMissing(path: "~/Developer/Gone")])
        // The git subscription stays, so a folder that appears later shows.
        #expect(data.subscriptions.first?.cancelCount == 0)
    }

    @Test func existingFolderStaysNotARepository() async throws {
        let answer = try stat(exists: true, kind: .directory)
        let (_, _, recorder) = try await runStat { _ in answer }
        #expect(recorder.states == [.notARepository(path: "~/Developer/Gone")])
    }

    @Test func aStatOfALinkThatCantBeFollowedDeliversFolderMissing() async throws {
        let answer = try JSONValue(encoding: FileStat(resolved: "/Users/b/Developer/Gone", exists: true, kind: .symlink, readable: false,
                                                      home: "/Users/b"))
        let (_, _, recorder) = try await runStat { _ in answer }
        #expect(recorder.states == [.notARepository(path: "~/Developer/Gone"), .folderMissing(path: "~/Developer/Gone")])
    }

    @Test func deniedOrTimedOutStatDeliversNeedsPermission() async throws {
        let needsPermission = GitStatusPaneState.scanFailed(RemoteViewStatusText.needsPermission(server: "cameron"))
        let denied = try stat(exists: false, denied: true)
        let (_, _, deniedRecorder) = try await runStat { _ in denied }
        #expect(deniedRecorder.states.last == needsPermission)

        let (_, _, timedOutRecorder) = try await runStat { _ throws(RemoteTerminalError) in
            throw RemoteDataFixtures.error(.timedOut)
        }
        #expect(timedOutRecorder.states.last == needsPermission)

        let (_, _, failedRecorder) = try await runStat { _ throws(RemoteTerminalError) in
            throw RemoteDataFixtures.error(.serverError)
        }
        #expect(failedRecorder.states == [.notARepository(path: "~/Developer/Gone")])
    }

    @Test func filesEndedKeepsNotARepository() throws {
        let (source, data, recorder) = makeSource(path: "~/Developer/Gone")
        let git = try #require(data.subscriptions.first)
        git.send(try update(.notARepository, seq: 1))
        let files = try #require(data.subscriptions.last)
        files.send(.ended(RemoteDataFixtures.error(.unsupportedService)))
        #expect(recorder.states == [.notARepository(path: "~/Developer/Gone")])
        #expect(recorder.statuses.contains { if case .stopped = $0 { true } else { false } } == false)
        #expect(source.statTaskForTesting == nil)
    }

    @Test func aLateStatAnswerAfterRetargetIsDropped() async throws {
        let (source, data, recorder) = makeSource(path: "~/Developer/Gone")
        let git = try #require(data.subscriptions.first)
        git.send(try update(.notARepository, seq: 1))
        let files = try #require(data.subscriptions.last)
        let answer = try stat(exists: false)
        files.respond = { _ in answer }
        files.send(filesOpened)
        let task = try #require(source.statTaskForTesting)
        source.retarget(path: "~/Developer/Other")
        await task.value
        #expect(!recorder.states.contains(.folderMissing(path: "~/Developer/Gone")))
        #expect(recorder.states.contains { if case .folderMissing = $0 { true } else { false } } == false)
    }

    @Test func aNewerGitUpdateWinsOverAStatAnswer() async throws {
        let (source, data, recorder) = makeSource(path: "~/Developer/Gone")
        let git = try #require(data.subscriptions.first)
        git.send(try update(.notARepository, seq: 1))
        let files = try #require(data.subscriptions.last)
        let answer = try stat(exists: false)
        files.respond = { _ in answer }
        files.send(filesOpened)
        let task = try #require(source.statTaskForTesting)
        git.send(try update(snapshotUpdate, seq: 2))
        await task.value
        guard case .snapshot? = recorder.states.last else {
            Issue.record("expected the snapshot to stay, got \(String(describing: recorder.states.last))")
            return
        }
    }

    // MARK: Pause, refresh, retarget

    @Test func setPausedPassesThroughOncePerChange() throws {
        let (source, data, _) = makeSource()
        let git = try #require(data.subscriptions.first)
        source.setPaused(true)
        source.setPaused(true)
        source.setPaused(false)
        source.setPaused(false)
        #expect(git.pausedValues == [true, false])
        #expect(data.subscribes.count == 1)
    }

    @Test func resumeDeliversTheResentSnapshot() throws {
        let (source, data, recorder) = makeSource()
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(.loading, seq: 1))
        source.setPaused(true)
        source.setPaused(false)
        git.send(try update(snapshotUpdate, seq: 2))
        #expect(recorder.states.count == 2)
        #expect(data.subscribes.count == 1)
    }

    @Test(arguments: [["git/1"], nil] as [[String]?])
    func refreshSendsNothingWithoutTheRescanCapability(_ offered: [String]?) async throws {
        let (source, data, _) = makeSource(capabilities: { _ in offered })
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        await source.refresh()
        #expect(git.requests.isEmpty)
        #expect(data.subscribes.count == 1)
    }

    @Test func refreshSendsRescanWhenTheServerOffersIt() async throws {
        let (source, data, recorder) = makeSource(capabilities: offersRescan)
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.respond = { _ in .object([:]) }
        await source.refresh()
        #expect(git.requests.count == 1)
        let request = try #require(git.requests.first)
        #expect(request.name == GitService.Request.rescan)
        #expect(request.params == nil)
        #expect(recorder.states.isEmpty)
        #expect(data.subscribes.count == 1)
    }

    @Test func refreshReturnsOnlyOnceTheServerAnswers() async throws {
        let (source, data, _) = makeSource(capabilities: offersRescan)
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.holdsRequests = true
        let refresh = Task { await source.refresh() }
        #expect(await git.waitForHeldRequests(1))
        git.answerHeld(at: 0, with: .success(.object([:])))
        await refresh.value
        #expect(git.requests.map(\.name) == [GitService.Request.rescan])
    }

    @Test func refreshSendsNothingWhilePausedStoppedOrBeforeSubscribing() async throws {
        let (paused, pausedData, _) = makeSource(paused: true, capabilities: offersRescan)
        await paused.refresh()
        #expect(pausedData.subscribes.isEmpty)

        let (hidden, hiddenData, _) = makeSource(capabilities: offersRescan)
        let hiddenGit = try #require(hiddenData.subscriptions.first)
        hiddenGit.send(opened)
        hidden.setPaused(true)
        await hidden.refresh()
        #expect(hiddenGit.requests.isEmpty)

        let (stopped, stoppedData, _) = makeSource(capabilities: offersRescan)
        let stoppedGit = try #require(stoppedData.subscriptions.first)
        stoppedGit.send(opened)
        stopped.stop()
        await stopped.refresh()
        #expect(stoppedGit.requests.isEmpty)

        let (gateOff, gateOffData, _) = makeSource(gateOpen: false, capabilities: offersRescan)
        await gateOff.refresh()
        #expect(gateOffData.subscriptions.isEmpty)

        let (waiting, waitingData, _) = makeSource(path: "", capabilities: offersRescan)
        await waiting.refresh()
        #expect(waitingData.subscribes.isEmpty)
    }

    @Test func aRescanErrorKeepsTheStateAndDeliversNothing() async throws {
        let (source, data, recorder) = makeSource(capabilities: offersRescan)
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(snapshotUpdate, seq: 1))
        let states = recorder.states
        let statuses = recorder.statuses
        for kind in [RemoteErrorKind.invalidRequest, .notPermitted, .serverError, .timedOut, .gone] {
            git.respond = { _ throws(RemoteTerminalError) in throw RemoteDataFixtures.error(kind) }
            await source.refresh()
        }
        #expect(git.requests.count == 5)
        #expect(recorder.states == states)
        #expect(recorder.statuses == statuses)
        #expect(git.cancelCount == 0)
    }

    @Test func offersRescanFollowsTheCapability() {
        var offered: [String]?
        let (source, _, _) = makeSource(capabilities: { pin in
            #expect(pin == RemoteDataFixtures.server.pin)
            return offered
        })
        #expect(!source.offersRescan)
        offered = ["git/1"]
        #expect(!source.offersRescan)
        offered = ["git/1", ServerCapability.gitRescan]
        #expect(source.offersRescan)
    }

    @Test func retargetCancelsTheOldSubscriptionAndSubscribesTheNewPath() throws {
        let (source, data, recorder) = makeSource()
        let old = try #require(data.subscriptions.first)
        old.send(try update(snapshotUpdate, seq: 1))
        source.retarget(path: "/srv/other")
        #expect(old.cancelCount == 1)
        #expect(data.subscribes.count == 2)
        #expect(try openedPath(data.subscribes[1].open) == "/srv/other")
        // The new subscription's seq starts over.
        try #require(data.subscriptions.last).send(try update(.loading, seq: 1))
        #expect(recorder.states.last == .loading)
    }

    @Test func retargetWhilePausedSubscribesOnlyOnResume() throws {
        let (source, data, _) = makeSource()
        source.setPaused(true)
        source.retarget(path: "/srv/other")
        #expect(data.subscribes.count == 1)
        #expect(data.subscriptions.first?.cancelCount == 1)
        source.setPaused(false)
        #expect(data.subscribes.count == 2)
        #expect(try openedPath(data.subscribes[1].open) == "/srv/other")
    }

    // MARK: Protected folders

    @Test(arguments: ["~/Documents/r", "/Users/b/Desktop/r", "~/Library/Mobile Documents/x", "/Volumes/Ext/r", "~/Downloads",
                      "/Users/b/Library/CloudStorage/Dropbox", "~/Developer/../Documents/x", "~/Desktop/../proj"])
    func protectedPathsWarnBeforeAnySubscription(path: String) {
        let (source, data, recorder) = makeSource(path: path)
        defer { source.stop() }
        #expect(data.subscribes.isEmpty)
        #expect(recorder.states == [.protectedFolder(path: path)])
        #expect(recorder.statuses.isEmpty)
    }

    @Test(arguments: ["~/documents/r", "/users/b/DESKTOP/r", "~/library/mobile documents/x"])
    func caseVariantsWarnBeforeAnySubscription(path: String) {
        let (source, data, recorder) = makeSource(path: path)
        defer { source.stop() }
        #expect(data.subscribes.isEmpty)
        #expect(recorder.states == [.protectedFolder(path: path)])
        #expect(recorder.statuses.isEmpty)
    }

    @Test(arguments: ["~/Developer/r", "/home/b/Documents/r", "~/DocumentsArchive/r", "/Users/b/Developer/r", "~", "/Users/Documents", "~/Developer/../proj"])
    func unprotectedPathsDoNotWarn(path: String) {
        let (source, data, recorder) = makeSource(path: path)
        defer { source.stop() }
        #expect(data.subscribes.count == 1)
        #expect(recorder.states.isEmpty)
    }

    @Test func confirmingAProtectedFolderSubscribesAndIsRememberedAcrossPauseAndRetarget() throws {
        let (source, data, recorder) = makeSource(path: "~/Documents/r")
        source.confirmProtectedFolder()
        #expect(recorder.states == [.protectedFolder(path: "~/Documents/r"), .loading])
        #expect(data.subscribes.count == 1)
        #expect(try openedPath(data.subscribes[0].open) == "~/Documents/r")
        #expect(try openedTouch(data.subscribes[0].open) == true)

        source.setPaused(true)
        source.setPaused(false)
        #expect(data.subscribes.count == 1)

        source.retarget(path: "~/Desktop/x")
        #expect(recorder.states.last == .protectedFolder(path: "~/Desktop/x"))
        #expect(data.subscribes.count == 1)
        source.retarget(path: "~/Documents/r")
        #expect(data.subscribes.count == 2)
        #expect(try openedTouch(data.subscribes[1].open) == true)
        #expect(recorder.states.last == .protectedFolder(path: "~/Desktop/x"))
    }

    @Test func confirmingWhilePausedSubscribesWithTouchOnResume() throws {
        let (source, data, _) = makeSource(path: "~/Documents/r")
        defer { source.stop() }
        source.setPaused(true)
        source.confirmProtectedFolder()
        #expect(data.subscribes.isEmpty)
        source.setPaused(false)
        #expect(data.subscribes.count == 1)
        #expect(try openedTouch(data.subscribes[0].open) == true)
    }

    @Test(arguments: ["~/../b/Desktop/r", "/home/b/Documents/r", "~/proj/link"])
    func aServerRefusalShowsTheProtectedFolderWarning(path: String) throws {
        let (source, data, recorder) = makeSource(path: path)
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(serverRefusal, seq: 1))
        #expect(recorder.states.last == .protectedFolder(path: path))
        #expect(git.cancelCount == 0)
    }

    @Test(arguments: ["~/../b/Desktop/r", "~/proj/link"])
    func continueAfterAServerRefusalResubscribesWithTouch(path: String) throws {
        #expect(!ProtectedServerPath.mayPrompt(path))
        let (source, data, recorder) = makeSource(path: path)
        defer { source.stop() }
        let first = try #require(data.subscriptions.first)
        first.send(opened)
        first.send(try update(serverRefusal, seq: 1))
        source.confirmProtectedFolder()
        #expect(first.cancelCount == 1)
        #expect(data.subscribes.count == 2)
        #expect(try openedPath(data.subscribes[1].open) == path)
        #expect(try openedTouch(data.subscribes[1].open) == true)
        #expect(recorder.states.last == .loading)
    }

    @Test func aRefusalWithTouchShowsNeedsPermissionNotTheWarning() throws {
        let (source, data, recorder) = makeSource(path: "~/Documents/r")
        defer { source.stop() }
        source.confirmProtectedFolder()
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(serverRefusal, seq: 1))
        #expect(recorder.states.last == .scanFailed(RemoteViewStatusText.needsPermission(server: "cameron")))
    }

    @Test func statCarriesTouchOnlyForAConfirmedFolder() async throws {
        for (path, confirm, touch) in [("~/Developer/Gone", false, nil as Bool?), ("~/Documents/Gone", true, true)] {
            let (source, data, _) = makeSource(path: path)
            if confirm { source.confirmProtectedFolder() }
            let git = try #require(data.subscriptions.first)
            git.send(try update(.notARepository, seq: 1))
            let files = try #require(data.subscriptions.last)
            files.send(filesOpened)
            await source.statTaskForTesting?.value
            let request = try #require(files.requests.first)
            #expect(try #require(request.params).decode(FileStatParams.self).touch == touch, "\(path)")
            source.stop()
        }
    }

    @Test func anAccessUnknownStatShowsTheWarningNotFolderMissing() async throws {
        let answer = try JSONValue(encoding: FileStat(resolved: "/Users/b/Developer/Gone", exists: false, readable: false,
                                                      home: "/Users/b", protected: true, accessUnknown: true))
        let (_, _, recorder) = try await runStat { _ in answer }
        #expect(recorder.states.last == .protectedFolder(path: "~/Developer/Gone"))
    }

    // MARK: Connection

    @Test func interruptedKeepsTheLastStateAndReportsItsTime() throws {
        let (source, data, recorder) = makeSource()
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(snapshotUpdate, seq: 1))
        let error = RemoteDataFixtures.error(.unreachable)
        git.send(.interrupted(error, attempt: 1, retrying: true))
        #expect(recorder.statuses.last == .interrupted(error, lastUpdated: RemoteDataFixtures.scannedAt))
        #expect(recorder.states.count == 1)
    }

    @Test func aWaitingViewKeepsItsSnapshotAndGoesLive() throws {
        let (source, data, recorder) = makeSource()
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(snapshotUpdate, seq: 1))
        let error = RemoteDataFixtures.error(.rateLimited, category: .limitReached)
        git.send(.interrupted(error, attempt: 1, retrying: true))
        #expect(recorder.statuses.last == .interrupted(error, lastUpdated: RemoteDataFixtures.scannedAt))
        #expect(recorder.states.count == 1)
        git.send(opened)
        #expect(recorder.statuses.last == .live)
        git.send(try update(snapshotUpdate, seq: 1))
        #expect(recorder.states.count == 2)
        #expect(data.subscribes.count == 1)
    }

    @Test func reopenedAfterInterruptionReportsLive() throws {
        let (source, data, recorder) = makeSource()
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(.interrupted(RemoteDataFixtures.error(.unreachable), attempt: 1, retrying: true))
        #expect(recorder.statuses.last == .interrupted(RemoteDataFixtures.error(.unreachable), lastUpdated: nil))
        git.send(opened)
        #expect(recorder.statuses.last == .live)
    }

    @Test(arguments: [(RemoteErrorKind.unsupportedService, RemoteErrorCategory.serverProblem), (.notPaired, .notPermitted)])
    func endedIsFinal(kind: RemoteErrorKind, category: RemoteErrorCategory) throws {
        let (source, data, recorder) = makeSource()
        let git = try #require(data.subscriptions.first)
        let error = RemoteDataFixtures.error(kind, category: category)
        git.send(.ended(error))
        #expect(recorder.statuses.last == .stopped(error))
        source.setPaused(true)
        source.setPaused(false)
        #expect(data.subscribes.count == 1)
    }

    @Test func aRetryableEndReopensOnRefreshAndWhenShownAgain() async throws {
        // No capabilities known: subscribing again doesn't need `git.rescan`.
        let (source, data, recorder) = makeSource()
        defer { source.stop() }
        let gone = RemoteDataFixtures.error(.gatewayUnavailable)
        try #require(data.subscriptions.first).send(.ended(gone))
        #expect(recorder.statuses.last == .stopped(gone))
        await source.refresh()
        #expect(data.subscribes.count == 2)
        #expect(recorder.statuses.last == .connecting)
        try #require(data.subscriptions.last).send(.ended(gone))
        source.setPaused(true)
        await source.refresh()
        #expect(data.subscribes.count == 2)
        source.setPaused(false)
        #expect(data.subscribes.count == 3)
        #expect(data.subscribes.allSatisfy { $0 == data.subscribes[0] })
    }

    @Test func aFinalEndIgnoresRefresh() async throws {
        let (source, data, recorder) = makeSource(capabilities: offersRescan)
        defer { source.stop() }
        let error = RemoteDataFixtures.error(.notPaired, category: .notPermitted)
        let git = try #require(data.subscriptions.first)
        git.send(.ended(error))
        await source.refresh()
        #expect(data.subscribes.count == 1)
        #expect(git.requests.isEmpty)
        #expect(recorder.statuses.last == .stopped(error))
    }

    @Test func aStatWaitsForFilesToReopen() async throws {
        let (source, data, _) = makeSource(path: "~/Developer/Gone")
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(GitStatusUpdate(state: .notARepository), seq: 1))
        let files = try #require(data.subscription(service: "files"))
        files.send(filesOpened)
        await source.statTaskForTesting?.value
        #expect(files.requests.count == 1)

        let dropped = RemoteDataEvent.interrupted(RemoteDataFixtures.error(.gatewayUnavailable), attempt: 1, retrying: true)
        git.send(dropped)
        files.send(dropped)
        git.send(opened)
        git.send(try update(GitStatusUpdate(state: .notARepository), seq: 1))
        await source.statTaskForTesting?.value
        #expect(files.requests.count == 1)
        files.send(filesOpened)
        await source.statTaskForTesting?.value
        #expect(files.requests.count == 2)
        #expect(data.subscribes(service: "files").count == 1)
    }

    /// The stat's subscription would keep the connection wanted for a view nobody sees.
    @Test func hidingClosesTheStatSubscription() async throws {
        let (source, data, _) = makeSource(path: "~/Developer/Gone")
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(GitStatusUpdate(state: .notARepository), seq: 1))
        let files = try #require(data.subscription(service: "files"))
        source.setPaused(true)
        #expect(files.cancelCount == 1)
        #expect(git.cancelCount == 0)
        source.setPaused(false)
        // The stat never answered, so it is asked again.
        #expect(data.subscribes(service: "files").count == 2)
        try #require(data.subscription(service: "files")).send(filesOpened)
        await source.statTaskForTesting?.value
        #expect(data.subscription(service: "files")?.requests.count == 1)
    }

    @Test func notPermittedStopsThenGoesLiveOnOpened() throws {
        let (source, data, recorder) = makeSource()
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        git.send(try update(.loading, seq: 5))
        let error = RemoteDataFixtures.error(.notPermitted)
        git.send(.notPermitted(error))
        #expect(recorder.statuses.last == .stopped(error))
        #expect(git.cancelCount == 0)
        git.send(opened)
        #expect(recorder.statuses.last == .live)
        git.send(try update(snapshotUpdate, seq: 1))
        #expect(recorder.states.count == 2)
        #expect(recorder.states.last.map { if case .snapshot = $0 { true } else { false } } == true)
    }

    @Test func filesNotPermittedCancelsTheHelperAndKeepsNotARepository() throws {
        let (source, data, recorder) = makeSource(path: "~/Developer/Gone")
        defer { source.stop() }
        let git = try #require(data.subscriptions.first)
        git.send(try update(.notARepository, seq: 1))
        let files = try #require(data.subscriptions.last)
        files.send(.notPermitted(RemoteDataFixtures.error(.notPermitted)))
        #expect(files.cancelCount == 1)
        #expect(recorder.states == [.notARepository(path: "~/Developer/Gone")])
        #expect(recorder.statuses.contains { if case .stopped = $0 { true } else { false } } == false)
    }

    @Test func stopCancelsBothSubscriptionsAndDeliversNothingAfter() throws {
        let (source, data, recorder) = makeSource(path: "~/Developer/Gone")
        let git = try #require(data.subscriptions.first)
        git.send(try update(.notARepository, seq: 1))
        let files = try #require(data.subscriptions.last)
        let before = (recorder.states.count, recorder.statuses.count)
        source.stop()
        source.stop()
        #expect(git.cancelCount == 1)
        #expect(files.cancelCount == 1)
        source.handleGit(try update(snapshotUpdate, seq: 2))
        source.setPaused(true)
        source.retarget(path: "/x")
        #expect(recorder.states.count == before.0)
        #expect(recorder.statuses.count == before.1)
        #expect(data.subscribes.count == 2)
    }

    // MARK: Diff

    private func liveSource() throws -> (RemoteGitStatusSource, FakeRemoteSubscription) {
        let (source, data, _) = makeSource()
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        return (source, git)
    }

    @Test func diffSendsFileStagedAndOrigPath() async throws {
        let (source, git) = try liveSource()
        let entry = GitStatusFileEntry(path: "new/name.swift", origPath: "old/name.swift", statusKind: .renamed)
        _ = await source.diff(atPath: "/srv/r", entry: entry, staged: true)
        let request = try #require(git.requests.first)
        #expect(request.name == GitService.Request.diff)
        #expect(try #require(request.params).decode(GitDiffParams.self)
            == GitDiffParams(file: "new/name.swift", staged: true, origPath: "old/name.swift"))
    }

    @Test func diffTextTruncatedAndBinaryMapToPeeks() async throws {
        let (source, git) = try liveSource()
        let entry = GitStatusFileEntry(path: "a.txt", statusKind: .modified)
        for (answer, peek) in [
            (GitDiff(text: "+x"), GitDiffPeek.text("+x", truncated: false)),
            (GitDiff(text: "+y", truncated: true), .text("+y", truncated: true)),
            (GitDiff(text: nil, binary: true), .binary),
            (GitDiff(text: nil), .text("", truncated: false)),
        ] {
            let json = try JSONValue(encoding: answer)
            git.respond = { _ in json }
            #expect(await source.diff(atPath: "/r", entry: entry, staged: false) == peek)
        }
    }

    @Test func diffTimedOutMentionsThePermissionPrompt() async throws {
        let (source, git) = try liveSource()
        git.respond = { _ throws(RemoteTerminalError) in throw RemoteDataFixtures.error(.timedOut) }
        let peek = await source.diff(atPath: "/r", entry: GitStatusFileEntry(path: "a.txt", statusKind: .modified), staged: false)
        #expect(peek == .unavailable(GitStatusRemoteText.diffTimedOut(server: "cameron")))
        #expect(GitStatusRemoteText.diffTimedOut(server: "cameron").contains("cameron's screen"))
    }

    @Test func diffGoneAndFailedAreUnavailable() async throws {
        let (source, git) = try liveSource()
        let entry = GitStatusFileEntry(path: "a.txt", statusKind: .modified)
        git.respond = { _ throws(RemoteTerminalError) in throw RemoteDataFixtures.error(.gone) }
        #expect(await source.diff(atPath: "/r", entry: entry, staged: false) == .unavailable(GitStatusRemoteText.diffGone(server: "cameron")))
        git.respond = { _ throws(RemoteTerminalError) in throw RemoteDataFixtures.error(.serverError) }
        #expect(await source.diff(atPath: "/r", entry: entry, staged: false) == .unavailable("server-error message"))
        git.respond = { _ throws(RemoteTerminalError) in throw RemoteDataFixtures.error(.cancelled) }
        #expect(await source.diff(atPath: "/r", entry: entry, staged: false) == .unavailable(nil))
    }

    @Test func diffAfterContinueGoesOverTheTouchedSubscription() async throws {
        let (source, data, _) = makeSource(path: "~/../b/Desktop/r")
        defer { source.stop() }
        let first = try #require(data.subscriptions.first)
        first.send(opened)
        first.send(try update(serverRefusal, seq: 1))
        source.confirmProtectedFolder()
        let second = try #require(data.subscriptions.last)
        second.send(opened)
        _ = await source.diff(atPath: "~/../b/Desktop/r", entry: GitStatusFileEntry(path: "a.txt", statusKind: .modified), staged: false)
        #expect(second.requests.count == 1)
        #expect(first.requests.isEmpty)
        #expect(try openedTouch(data.subscribes[1].open) == true)
    }

    @Test func diffNeedsPermissionShowsThePermissionText() async throws {
        let (source, git) = try liveSource()
        git.respond = { _ throws(RemoteTerminalError) in
            throw RemoteTerminalError(.dataRequestFailed(DataError(code: .needsPermissionOnServer)), operation: .data, serverName: "cameron")
        }
        let peek = await source.diff(atPath: "/r", entry: GitStatusFileEntry(path: "a.txt", statusKind: .modified), staged: false)
        #expect(peek == .unavailable(RemoteViewStatusText.needsPermission(server: "cameron")))
    }

    @Test func diffOfANameWithAReplacementCharacterSendsNoRequest() async throws {
        let (source, git) = try liveSource()
        let entry = GitStatusFileEntry(path: "caf\u{FFFD}.txt", statusKind: .modified)
        #expect(await source.diff(atPath: "/r", entry: entry, staged: false) == .unavailable(GitStatusRemoteText.diffUnreadableName))
        let renamed = GitStatusFileEntry(path: "ok.txt", origPath: "caf\u{FFFD}.txt", statusKind: .renamed)
        #expect(await source.diff(atPath: "/r", entry: renamed, staged: true) == .unavailable(GitStatusRemoteText.diffUnreadableName))
        #expect(git.requests.isEmpty)
    }

    @Test func diffOfAnUntrackedFolderSendsNoRequest() async throws {
        let (source, git) = try liveSource()
        let entry = GitStatusFileEntry(path: "build/", statusKind: .untracked)
        #expect(await source.diff(atPath: "/r", entry: entry, staged: false) == .unavailable(nil))
        #expect(git.requests.isEmpty)
    }
}

nonisolated struct ProtectedServerPathTests {
    @Test(arguments: ["/Users/cam/Desktop", "/Users/cam/Desktop/x", "/Users/cam/Documents/../Documents/x", "/Users/cam/./Downloads//a",
                      "/Users/cam/x/../../cam/Library/CloudStorage/Box", "/Users/cam/Library/Mobile Documents",
                      "/Users/cam/Desktop/../proj", "/Volumes/Backup/x"])
    func guardsBelfrysProtectedExamples(path: String) {
        #expect(ProtectedServerPath.mayPrompt(path))
    }

    @Test(arguments: ["/Users/cam", "/Users/cam/Developer/../Desktopish", "/Users/cam/Library", "/Volumes", "/"])
    func leavesBelfrysUnprotectedExamplesAlone(path: String) {
        #expect(!ProtectedServerPath.mayPrompt(path))
    }

    @Test(arguments: [("~/Desktop", true), ("~/Documents/../Documents/x", true), ("~/Desktop/../proj", true), ("~/./Downloads//a", true),
                      ("~/Library/CloudStorage/Box/a", true), ("~/Developer/../Documents/x", true), ("~/Developer/../proj", false), ("~", false)])
    func tildePathsResolveDotDotTheSameWay(path: String, guarded: Bool) {
        #expect(ProtectedServerPath.mayPrompt(path) == guarded)
    }

    @Test(arguments: ["/System/Volumes/Data/Users/x/Documents/a", "/System/Volumes/Data/Users/x/Desktop",
                      "/System/Volumes/Data/Users/x/Downloads/a", "/System/Volumes/Data/Users/x/Library/Mobile Documents/a",
                      "/System/Volumes/Data/Users/x/Library/CloudStorage/Box", "/System/Volumes/Data/Users/x/Developer/../Documents/a"])
    func guardsTheHomeSpelledThroughTheDataVolume(path: String) {
        #expect(ProtectedServerPath.mayPrompt(path))
    }

    @Test(arguments: ["/System/Volumes/Data/Users/x/Developer", "/System/Volumes/Data/Users/x", "/System/Volumes/Data/Volumes/Ext/r",
                      "/System/Volumes/Data/private/tmp/x", "/System/Volumes/Preboot/Users/x/Documents", "/System/Volumes/Data"])
    func leavesOtherDataVolumePathsAlone(path: String) {
        #expect(!ProtectedServerPath.mayPrompt(path))
    }

    @Test func dotDotPastTheHomeIsLeftToTheServer() {
        #expect(!ProtectedServerPath.mayPrompt("~/../cam/Desktop"))
    }

    @Test(arguments: ["~/documents/", "~/DOCUMENTS/x", "/users/cam/Documents/", "~/desktop/", "~/Library/mobile documents/",
                      "~/library/cloudstorage/Box", "/USERS/cam/Downloads", "/volumes/Backup/x", "/system/volumes/data/users/cam/documents/a",
                      "~/De\u{17F}ktop", "~/dOwNlOaDs/../x", "/Users/cam/x/../../CAM/library/CLOUDSTORAGE"])
    func guardsCaseVariantsOfProtectedFolders(path: String) {
        #expect(ProtectedServerPath.mayPrompt(path))
    }

    @Test func foldsSharpSLikeAPFS() {
        #expect(ProtectedServerPath.folded("Stra\u{DF}e") == "strasse")
        #expect(ProtectedServerPath.folded("STRA\u{1E9E}E") == "strasse")
        #expect(ProtectedServerPath.folded("STRASSE") == "strasse")
    }

    @Test(arguments: [("/Users/Zo\u{EB}/Documents", true), ("/Users/Zo\u{EB}/documents", true), ("/USERS/ZO\u{CB}/Library/Mobile Documents/x", true),
                      ("/System/Volumes/Data/Users/Zo\u{EB}/DESKTOP", true), ("~/Caf\u{E9}/../Desktop", true),
                      ("/Users/Zo\u{EB}/Developer", false), ("~/Caf\u{E9}", false)])
    func normalizationFormsGetTheSameAnswer(path: String, guarded: Bool) {
        let nfc = path.precomposedStringWithCanonicalMapping
        let nfd = path.decomposedStringWithCanonicalMapping
        #expect(nfc.unicodeScalars.count != nfd.unicodeScalars.count)
        #expect(ProtectedServerPath.mayPrompt(nfc) == guarded)
        #expect(ProtectedServerPath.mayPrompt(nfd) == guarded)
    }

    @Test(arguments: ["/users/cam/library", "/USERS/cam", "/users/cam/developer/../desktopish", "/volumes",
                      "/system/volumes/data/volumes/Ext/r", "/SYSTEM/VOLUMES/PREBOOT/users/x/documents", "/system/volumes/data",
                      "/USERS/Documents", "~/Documentsx", "~/documentsx/a", "~/Documents x", "/USERS/cam/Desktopish",
                      "~/Documents\u{301}", "~/\u{FF24}ocuments", "~/library"])
    func leavesCaseVariantLookAlikesAlone(path: String) {
        #expect(!ProtectedServerPath.mayPrompt(path))
    }
}

nonisolated struct GitRepositoryStatusMappingTests {
    private let at = Date(timeIntervalSince1970: 1_900_000_000)

    @Test func mapsEveryHeaderField() {
        let status = GitRepositoryStatus(repoName: "Batty", toplevel: "/srv/Batty", branch: "main", ahead: 2, behind: 3,
                                         hasUpstream: true, stashCount: 4, isWorktree: true, submoduleParentName: "Parent",
                                         scannedAt: Date(timeIntervalSince1970: 1))
        let snapshot = GitRepositoryStatusMapping.snapshot(from: status, updatedAt: at)
        #expect(snapshot.repoName == "Batty")
        #expect(snapshot.repositoryToplevel == "/srv/Batty")
        #expect(snapshot.branch == "main")
        #expect(snapshot.detachedSHA == nil)
        #expect(snapshot.ahead == 2)
        #expect(snapshot.behind == 3)
        #expect(snapshot.hasUpstream)
        #expect(snapshot.stashCount == 4)
        #expect(snapshot.isWorktree)
        #expect(snapshot.submoduleParentName == "Parent")
        #expect(snapshot.operationState == .none)
        #expect(snapshot.updatedAt == at)
        #expect(snapshot.omitted == .none)
    }

    @Test func detachedSHAIsShortenedToSevenCharacters() {
        let status = GitRepositoryStatus(repoName: "r", toplevel: "/r", detachedSHA: "0123456789abcdef0123456789abcdef01234567",
                                         scannedAt: at)
        #expect(GitRepositoryStatusMapping.snapshot(from: status, updatedAt: at).detachedSHA == "0123456")
    }

    @Test func mergeConflictCountIsTheConflictedTotal() {
        let conflicted = GitStatusList(entries: [GitStatusEntry(path: "a", kind: .unmerged)], totalCount: 2_500)
        let status = GitRepositoryStatus(repoName: "r", toplevel: "/r", operation: .merge, conflicted: conflicted, scannedAt: at)
        let snapshot = GitRepositoryStatusMapping.snapshot(from: status, updatedAt: at)
        #expect(snapshot.operationState == .merge(conflictCount: 2_500))
        #expect(GitRepositoryStatusMapping.snapshot(from: GitRepositoryStatus(repoName: "r", toplevel: "/r", operation: .rebase, scannedAt: at),
                                                    updatedAt: at).operationState == .rebase)
        #expect(GitRepositoryStatusMapping.snapshot(from: GitRepositoryStatus(repoName: "r", toplevel: "/r", operation: .cherryPick, scannedAt: at),
                                                    updatedAt: at).operationState == .cherryPick)
    }

    @Test func unknownOperationIsNoneAndUnknownEntryKindIsModified() {
        let unstaged = GitStatusList(entries: [
            GitStatusEntry(path: "a", kind: GitEntryKind(rawValue: "typechanged")),
            GitStatusEntry(path: "b", kind: .deleted),
        ])
        let status = GitRepositoryStatus(repoName: "r", toplevel: "/r", operation: GitOperation(rawValue: "bisect"), unstaged: unstaged,
                                         scannedAt: at)
        let snapshot = GitRepositoryStatusMapping.snapshot(from: status, updatedAt: at)
        #expect(snapshot.operationState == .none)
        #expect(snapshot.unstaged.map(\.statusKind) == [.modified, .deleted])
    }

    @Test func cappedListsCarryOmittedCounts() {
        let entries = (0..<2_000).map { GitStatusEntry(path: "f\($0)", kind: .untracked) }
        let status = GitRepositoryStatus(repoName: "r", toplevel: "/r",
                                         staged: GitStatusList(entries: [GitStatusEntry(path: "s", kind: .added)]),
                                         untracked: GitStatusList(entries: entries, totalCount: 2_345), scannedAt: at)
        let snapshot = GitRepositoryStatusMapping.snapshot(from: status, updatedAt: at)
        #expect(snapshot.untracked.count == 2_000)
        #expect(snapshot.omitted == GitStatusOmittedCounts(untracked: 345))
    }

    @Test func replacementCharacterPathsAreKeptVerbatim() {
        let staged = GitStatusList(entries: [GitStatusEntry(path: "caf\u{FFFD}.txt", origPath: "old\u{FFFD}", kind: .renamed)])
        let snapshot = GitRepositoryStatusMapping.snapshot(from: GitRepositoryStatus(repoName: "r", toplevel: "/r", staged: staged, scannedAt: at),
                                                           updatedAt: at)
        #expect(snapshot.staged == [GitStatusFileEntry(path: "caf\u{FFFD}.txt", origPath: "old\u{FFFD}", statusKind: .renamed)])
    }

    @Test func linkedWorktreesAreSortedAfterTheMainOneAndTheServerMarksCurrent() {
        let worktrees = [
            GitWorktree(path: "/srv/nowhere-on-this-mac/main", branch: "main"),
            GitWorktree(path: "/srv/nowhere-on-this-mac/zeta", branch: "z", isCurrent: true),
            GitWorktree(path: "/srv/nowhere-on-this-mac/alpha", branch: "a", isLocked: true, lockReason: "why"),
        ]
        let status = GitRepositoryStatus(repoName: "zeta", toplevel: "/srv/nowhere-on-this-mac/zeta", worktrees: worktrees, scannedAt: at)
        let mapped = GitRepositoryStatusMapping.snapshot(from: status, updatedAt: at).worktrees
        #expect(mapped.map(\.path) == ["/srv/nowhere-on-this-mac/main", "/srv/nowhere-on-this-mac/alpha", "/srv/nowhere-on-this-mac/zeta"])
        #expect(mapped.map(\.isCurrent) == [false, false, true])
        #expect(mapped[1].isLocked && mapped[1].lockReason == "why")
    }
}

nonisolated struct GitStatusRemoteTextTests {
    @Test func folderMissingKeepsThePathAsTyped() {
        #expect(GitStatusRemoteText.folderMissing(path: "~/Developer/Batty", server: "cameron") == "~/Developer/Batty doesn't exist on cameron.")
    }

    @Test func protectedWarningNamesTheServer() {
        #expect(GitStatusRemoteText.protectedWarning(server: "cameron") == "macOS will ask for permission on cameron's screen.")
    }

    @Test func nilFailureIsGeneric() {
        #expect(GitStatusRemoteText.scanFailure(nil, server: "cameron") == "git failed on cameron.")
    }

    @Test func diffTexts() {
        #expect(GitStatusRemoteText.diffTimedOut(server: "cameron")
            == "git took longer than 10 seconds on cameron. If macOS is asking for permission on cameron's screen, answer it there.")
        #expect(GitStatusRemoteText.diffGone(server: "cameron") == "This file is no longer in the repository on cameron.")
        #expect(GitStatusRemoteText.serverTruncated(server: "cameron") == "cameron sent the first 256 KB of this diff.")
        #expect(!GitStatusRemoteText.diffUnreadableName.isEmpty)
        #expect(!GitStatusRemoteText.binaryDiff.isEmpty)
    }

    @Test func localDiffTextsNameNoServerAndMatchTheLimits() {
        #expect(GitService.scanTimeoutSeconds == 10)
        #expect(GitService.maxDiffBytes == 256 << 10)
        #expect(GitStatusRemoteText.localDiffTimedOut == "git took longer than 10 seconds to show this diff.")
        #expect(GitStatusRemoteText.localTruncated == "Showing the first 256 KB of this diff.")
    }
}

@MainActor
struct RemoteGitStatusPaneContentTests {
    private let server = RemoteDataFixtures.server
    private let bag = TestDefaultsBag()

    private func makeContent(path: String = "~/r", gateOpen: Bool = true, defaults: UserDefaults? = nil,
                             clock: TestClock = TestClock(),
                             capabilities: @escaping @MainActor (String) -> [String]? = { _ in nil })
        -> (GitStatusPaneContent, FakeRemoteData) {
        let data = FakeRemoteData(gateOpen: gateOpen)
        let content = GitStatusPaneContent(directoryPath: path, server: server, data: data, now: { RemoteDataFixtures.scannedAt },
                                           clock: clock, defaults: defaults ?? bag.make(), capabilities: capabilities)
        return (content, data)
    }

    private func recents(_ defaults: UserDefaults, pin: String? = nil) -> [String] {
        ServerFolderMemory.recentFolders(forPin: pin ?? server.pin, defaults: defaults)
    }

    /// The git subscription for the folder the content reads now.
    private func currentGit(_ data: FakeRemoteData) throws -> FakeRemoteSubscription {
        try #require(data.subscription(service: "git"))
    }

    @Test func offersRefreshFollowsTheServerCapability() {
        var offered: [String]? = nil
        let (content, _) = makeContent(capabilities: { _ in offered })
        defer { content.tearDown() }
        #expect(!content.offersRefresh)
        offered = ["git/1"]
        #expect(!content.offersRefresh)
        offered = ["git/1", ServerCapability.gitRescan]
        #expect(content.offersRefresh)
    }

    @Test func refreshNowOnAServerPaneSendsRescan() async throws {
        let (content, data) = makeContent(capabilities: { _ in [ServerCapability.gitRescan] })
        defer { content.tearDown() }
        content.setUp(visible: true)
        let git = try currentGit(data)
        git.send(opened)
        git.holdsRequests = true
        content.refreshNow()
        #expect(await git.waitForHeldRequests(1))
        #expect(git.requests.map(\.name) == [GitService.Request.rescan])
        #expect(!content.isRefreshing)
        git.answerHeld(at: 0, with: .success(.object([:])))
    }

    @Test func changeFollowedBySnapshotRecordsTheFolderForThatServer() throws {
        let defaults = bag.make()
        ServerFolderMemory.record(pin: "otherpin", folder: "/elsewhere", defaults: defaults)
        let (content, data) = makeContent(defaults: defaults)
        defer { content.tearDown() }
        content.setUp(visible: true)
        content.changeDirectory(to: "~/Developer/Batty")
        #expect(recents(defaults).isEmpty)
        try currentGit(data).send(try update(snapshotUpdate, seq: 1))
        #expect(recents(defaults) == ["~/Developer/Batty"])
        #expect(recents(defaults, pin: "otherpin") == ["/elsewhere"])
    }

    @Test func theFirstFolderIsNotRecordedWithoutAChange() throws {
        let defaults = bag.make()
        let (content, data) = makeContent(defaults: defaults)
        defer { content.tearDown() }
        content.setUp(visible: true)
        try currentGit(data).send(try update(snapshotUpdate, seq: 1))
        #expect(recents(defaults).isEmpty)
    }

    @Test(arguments: [
        GitStatusUpdate.notARepository,
        GitStatusUpdate(state: .scanFailed, failure: GitScanFailure(code: .failed, message: "fatal: bad object")),
    ])
    func changeToAFolderThatIsNotReadIsNotRecorded(first: GitStatusUpdate) throws {
        let defaults = bag.make()
        let (content, data) = makeContent(defaults: defaults)
        defer { content.tearDown() }
        content.setUp(visible: true)
        content.changeDirectory(to: "~/typo")
        let git = try currentGit(data)
        git.send(try update(first, seq: 1))
        git.send(try update(snapshotUpdate, seq: 2))
        #expect(recents(defaults).isEmpty)
    }

    @Test func adoptedFolderIsNotRecorded() throws {
        let defaults = bag.make()
        let (content, data) = makeContent(path: "", defaults: defaults)
        defer { content.tearDown() }
        content.setUp(visible: true)
        content.adoptReportedFolder("/home/me/x")
        #expect(content.directoryPath == "/home/me/x")
        try currentGit(data).send(try update(snapshotUpdate, seq: 1))
        #expect(recents(defaults).isEmpty)
    }

    @Test func protectedFolderContinuedThenSnapshotIsRecorded() throws {
        let defaults = bag.make()
        let (content, data) = makeContent(defaults: defaults)
        defer { content.tearDown() }
        content.setUp(visible: true)
        let before = data.subscribes(service: "git").count
        content.changeDirectory(to: "~/Documents/r")
        #expect(content.state == .protectedFolder(path: "~/Documents/r"))
        #expect(data.subscribes(service: "git").count == before)
        content.confirmProtectedFolder()
        try currentGit(data).send(try update(snapshotUpdate, seq: 1))
        #expect(recents(defaults) == ["~/Documents/r"])
    }

    @Test func beginEditingBuildsSuggestionsOnlyForAServer() {
        let defaults = bag.make()
        ServerFolderMemory.record(pin: server.pin, folder: "~/used", defaults: defaults)
        let local = GitStatusPaneContent(directoryPath: "/tmp")
        local.beginEditingServerFolder(initialText: "/tmp", terminalFolders: ["/x"])
        #expect(local.folderSuggestions == nil)

        let (content, data) = makeContent(defaults: defaults)
        defer { content.tearDown() }
        content.beginEditingServerFolder(initialText: "~/r", terminalFolders: ["/home/me/t"])
        let suggestions = content.folderSuggestions
        #expect(suggestions?.recentFolders == ["~/used"])
        #expect(suggestions?.terminalFolders == ["/home/me/t"])
        #expect(suggestions?.suggestions(for: "~/r").items.map(\.text) == ["/home/me/t", "~/used"])
        #expect(data.subscribes.isEmpty)
        content.endEditingServerFolder()
        #expect(content.folderSuggestions == nil)
    }

    @Test func tearDownClosesSuggestions() async throws {
        let clock = TestClock()
        let (content, data) = makeContent(path: "~/r", clock: clock)
        content.setUp(visible: true)
        content.beginEditingServerFolder(initialText: "~/r", terminalFolders: [])
        let suggestions = try #require(content.folderSuggestions)
        suggestions.textChanged("~/x")
        #expect(data.subscribes(service: "files").isEmpty)
        suggestions.setFieldFocused(true)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: ServerFolderSuggestions.debounce)
        await suggestions.debounceTaskForTesting?.value
        let files = try #require(data.subscription(service: "files"))
        files.send(.opened(DataOpened(service: "files", version: 1)))
        #expect(files.cancelCount == 0)

        content.tearDown()
        #expect(files.cancelCount == 1)
        #expect(content.folderSuggestions == nil)
        content.beginEditingServerFolder(initialText: "~/r", terminalFolders: [])
        #expect(content.folderSuggestions == nil)
    }

    @Test func remoteContentReportsItsServerAndStartsConnecting() {
        let (content, data) = makeContent()
        defer { content.tearDown() }
        #expect(content.server == server)
        #expect(content.remoteStatus == nil)
        content.setUp(visible: true)
        #expect(content.remoteStatus == .connecting)
        #expect(data.subscribes.count == 1)
        #expect(content.state == .loading)
    }

    @Test func remoteHidingPausesAndShowingResumesWithoutResubscribing() throws {
        let (content, data) = makeContent()
        defer { content.tearDown() }
        content.setUp(visible: true)
        let git = try #require(data.subscriptions.first)
        content.setVisible(false)
        content.setVisible(true)
        #expect(git.pausedValues == [true, false])
        #expect(data.subscribes.count == 1)
        content.tearDown()
        #expect(git.cancelCount == 1)
    }

    @Test func remoteSnapshotArrivingWhileHiddenIsNotPublished() throws {
        let (content, data) = makeContent()
        defer { content.tearDown() }
        content.setUp(visible: true)
        let git = try #require(data.subscriptions.first)
        content.setVisible(false)
        git.send(try update(snapshotUpdate, seq: 1))
        #expect(content.state == .loading)
    }

    @Test func remoteGateOffNeverScansThisMac() {
        let (content, data) = makeContent(gateOpen: false)
        defer { content.tearDown() }
        content.setUp(visible: true)
        #expect(content.source is RemoteGitStatusSource)
        #expect(data.subscribes.isEmpty)
        #expect(content.state == .loading)
        #expect(content.remoteStatus == .gateOff)
    }

    @Test func confirmProtectedFolderReachesTheSourceOnlyFromTheWarning() throws {
        let (content, data) = makeContent(path: "~/Documents/r")
        defer { content.tearDown() }
        content.setUp(visible: true)
        #expect(content.state == .protectedFolder(path: "~/Documents/r"))
        #expect(data.subscribes.isEmpty)

        content.setVisible(false)
        content.confirmProtectedFolder()
        #expect(data.subscribes.isEmpty)

        content.setVisible(true)
        #expect(content.state == .protectedFolder(path: "~/Documents/r"))
        content.confirmProtectedFolder()
        #expect(data.subscribes.count == 1)
        #expect(content.state == .loading)

        try #require(data.subscriptions.first).send(try update(snapshotUpdate, seq: 1))
        content.confirmProtectedFolder()
        #expect(data.subscribes.count == 1)
    }

    @Test func diffPeekPublishesBinaryAndServerTruncation() async throws {
        let (content, data) = makeContent()
        defer { content.tearDown() }
        content.setUp(visible: true)
        let git = try #require(data.subscriptions.first)
        git.send(try update(snapshotUpdate, seq: 1))
        guard case .snapshot(let snapshot) = content.state else {
            Issue.record("expected a snapshot")
            return
        }
        let entry = try #require(snapshot.staged.first)

        let binary = try JSONValue(encoding: GitDiff(text: nil, binary: true))
        git.respond = { _ in binary }
        content.selectEntry(entry, staged: true)
        await content.diffTaskForTesting?.value
        #expect(content.diffPeek == .binary)
        #expect(content.diffText == nil)
        #expect(!content.isDiffLoading)

        content.clearSelection()
        let truncated = try JSONValue(encoding: GitDiff(text: "+a", truncated: true))
        git.respond = { _ in truncated }
        content.selectEntry(entry, staged: true)
        await content.diffTaskForTesting?.value
        #expect(content.diffPeek == .text("+a", truncated: true))
        #expect(content.diffText == "+a")
    }

    @Test func aServersRowsAreToldApartByGroup() async throws {
        let (content, data) = makeContent()
        defer { content.tearDown() }
        content.setUp(visible: true)
        let git = try #require(data.subscriptions.first)
        let list = GitStatusList(entries: [GitStatusEntry(path: "a.txt", kind: .modified)])
        var status = RemoteDataFixtures.statusFixture(staged: list)
        status.unstaged = list
        git.send(try update(GitStatusUpdate(state: .snapshot, status: status), seq: 1))
        guard case .snapshot(let snapshot) = content.state else {
            Issue.record("expected a snapshot")
            return
        }
        let staged = try #require(snapshot.staged.first), unstaged = try #require(snapshot.unstaged.first)
        let answer = try JSONValue(encoding: GitDiff(text: "+a"))
        git.respond = { _ in answer }

        content.selectEntry(staged, staged: true)
        await content.diffTaskForTesting?.value
        #expect(content.isSelected(staged, staged: true))
        #expect(!content.isSelected(unstaged, staged: false))
        content.selectEntry(unstaged, staged: false)
        #expect(content.isSelected(unstaged, staged: false))
        #expect(!content.isSelected(staged, staged: true))
        await content.diffTaskForTesting?.value
        #expect(content.diffText == "+a")
    }

    /// A server's Pane with the unstaged `a.txt` open and showing `+old`.
    private func makeOpenDiff() async throws -> (content: GitStatusPaneContent, git: FakeRemoteSubscription, state: RemoteDataEvent) {
        let (content, data) = makeContent(capabilities: { _ in [ServerCapability.gitRescan] })
        content.setUp(visible: true)
        let git = try currentGit(data)
        git.send(opened)
        var status = RemoteDataFixtures.statusFixture()
        status.unstaged = GitStatusList(entries: [GitStatusEntry(path: "a.txt", kind: .modified)])
        let state = GitStatusUpdate(state: .snapshot, status: status)
        git.send(try update(state, seq: 1))
        try answerDiffs(of: git, with: "+old")
        content.selectEntry(GitStatusFileEntry(path: "a.txt", statusKind: .modified), staged: false)
        await content.diffTaskForTesting?.value
        #expect(content.diffText == "+old")
        return (content, git, try update(state, seq: 2))
    }

    private func answerDiffs(of git: FakeRemoteSubscription, with text: String) throws {
        let answer = try JSONValue(encoding: GitDiff(text: text))
        git.respond = { _ in answer }
    }

    @Test func aServersNewStateReadsTheDiffAgain() async throws {
        let (content, git, state) = try await makeOpenDiff()
        defer { content.tearDown() }
        try answerDiffs(of: git, with: "+new")
        git.send(state)
        #expect(content.diffText == "+old")
        await content.diffTaskForTesting?.value
        #expect(content.diffText == "+new")
    }

    /// The list is the same, so the server sends no state.
    @Test func refreshingAServersPaneReadsTheDiffAgain() async throws {
        let (content, git, _) = try await makeOpenDiff()
        defer { content.tearDown() }
        git.holdsRequests = true
        content.refreshNow()
        #expect(await git.waitForHeldRequests(1))
        git.answerHeld(at: 0, with: .success(.object([:])))
        #expect(await git.waitForHeldRequests(2))
        #expect(git.requests.last?.name == GitService.Request.diff)
        let read = content.diffTaskForTesting
        git.answerHeld(at: 1, with: .success(try JSONValue(encoding: GitDiff(text: "+new"))))
        await read?.value
        #expect(content.diffText == "+new")
    }

    @Test func showingAServersPaneAgainReadsTheDiffAgain() async throws {
        let (content, git, _) = try await makeOpenDiff()
        defer { content.tearDown() }
        content.setVisible(false)
        try answerDiffs(of: git, with: "+new")
        content.setVisible(true)
        #expect(content.diffText == "+old")
        await content.diffTaskForTesting?.value
        #expect(content.diffText == "+new")
    }

    /// The subscription ended under the request; its answer says nothing
    /// about the file.
    @Test func aCancelledReadKeepsTheDiff() async throws {
        let (content, git, state) = try await makeOpenDiff()
        defer { content.tearDown() }
        git.respond = { _ throws(RemoteTerminalError) in throw RemoteDataFixtures.error(.cancelled) }
        git.send(state)
        await content.diffTaskForTesting?.value
        #expect(content.diffText == "+old")
        #expect(!content.isDiffLoading)
    }

    /// Shown again while the server can't be reached: the list stays, so the
    /// diff does too.
    @Test func aLostConnectionKeepsTheDiff() async throws {
        let (content, git, state) = try await makeOpenDiff()
        defer { content.tearDown() }
        git.send(.interrupted(RemoteDataFixtures.error(.connectionFailed), attempt: 1, retrying: true))
        git.respond = { _ throws(RemoteTerminalError) in throw RemoteDataFixtures.error(.connectionFailed) }
        content.setVisible(false)
        content.setVisible(true)
        await content.diffTaskForTesting?.value
        #expect(content.diffText == "+old")
        try answerDiffs(of: git, with: "+new")
        git.send(opened)
        git.send(state)
        await content.diffTaskForTesting?.value
        #expect(content.diffText == "+new")
    }

    @Test func copyablePathJoinsWithoutTouchingTheFilesystem() throws {
        let (content, data) = makeContent()
        defer { content.tearDown() }
        content.setUp(visible: true)
        let entry = GitStatusFileEntry(path: "dir/a.txt", statusKind: .modified)
        #expect(content.copyablePath(for: entry) == "~/r/dir/a.txt")
        let status = RemoteDataFixtures.statusFixture(toplevel: "/nowhere-on-this-mac/r")
        try #require(data.subscriptions.first).send(try update(GitStatusUpdate(state: .snapshot, status: status), seq: 1))
        #expect(content.copyablePath(for: entry) == "/nowhere-on-this-mac/r/dir/a.txt")
    }

    @Test func equalStatusWriteDoesNotNotify() throws {
        let (content, data) = makeContent()
        defer { content.tearDown() }
        content.setUp(visible: true)
        let git = try #require(data.subscriptions.first)
        git.send(opened)
        #expect(content.remoteStatus == .live)
        let changed = GitStatusRemoteChangeFlag()
        withObservationTracking {
            _ = content.remoteStatus
        } onChange: {
            changed.fired = true
        }
        git.send(opened)
        #expect(!changed.fired)
        git.send(.interrupted(RemoteDataFixtures.error(.unreachable), attempt: 1, retrying: true))
        #expect(changed.fired)
    }
}

private nonisolated final class GitStatusRemoteChangeFlag: @unchecked Sendable {
    var fired = false
}
