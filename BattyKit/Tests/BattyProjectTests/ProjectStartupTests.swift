// ProjectStartupTests.swift

@testable import BattyHostTestSupport
import BattyXPCCore
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
private final class RecordingSink: TerminalInputSink {
    var events: [String] = [] { didSet { resumeWaiters() } }
    var accepts = true
    private var waiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func paste(text: String) -> Bool {
        guard accepts else { return false }
        events.append("paste:\(text)")
        return true
    }

    func pressReturn() -> Bool {
        guard accepts else { return false }
        events.append("return")
        return true
    }

    func waitForEvents(_ count: Int) async -> Bool {
        await awaitBounded { await self.waitForEventsUnbounded(count) }
    }

    private func waitForEventsUnbounded(_ count: Int) async {
        if events.count >= count { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }

    private func resumeWaiters() {
        let ready = waiters.filter { events.count >= $0.count }
        waiters.removeAll { events.count >= $0.count }
        for waiter in ready { waiter.continuation.resume() }
    }
}

/// The main queue is FIFO, so once this returns every block queued before it
/// has run: a stand-in for "no deferred delivery is still pending". Returns
/// whether the bounded wait completed.
@MainActor
private func drainMainQueue() async -> Bool {
    await awaitBounded {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

@MainActor
private func finished(_ delivery: StartupCommandDelivery) async -> Bool {
    await awaitBounded { await delivery.waitUntilFinished() }
}

@MainActor
private final class Fixture {
    let root: URL
    let projectsFile: URL
    let sinks = SinkBox()
    let clock = TestClock()

    init() throws {
        let base = TestTemporaryDirectory.runRoot
            .appendingPathComponent("batty-startup-\(UUID().uuidString)")
        root = base.appendingPathComponent("root")
        projectsFile = base.appendingPathComponent("projects.json")
        for sub in ["", "src"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    func store(folders: LocalFolders = .unhurried()) -> AppStateStore {
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: root.deletingLastPathComponent().appendingPathComponent("cache.json")),
            localFolders: folders,
            projectsFileURL: projectsFile
        )
        let box = sinks
        store.startupInputSinkFactory = { tab in box.sink(for: tab.id) }
        store.startupReadinessClock = clock
        return store
    }

    func project(
        runOnOpen: Bool = true,
        approved: String? = nil,
        tabs: [ProjectTab] = [ProjectTab(title: "build", workingDirectory: ".", startupCommand: "./build.sh")]
    ) -> Project {
        Project(
            name: "Demo", rootPath: root.path, color: .violet,
            layout: ProjectLayout(root: .pane(.terminal(tabs: tabs))),
            runStartupCommandsOnOpen: runOnOpen, approvedCommandsHash: approved)
    }
}

@MainActor
private final class SinkBox {
    private var sinks: [UUID: RecordingSink] = [:]

    var isEmpty: Bool { sinks.values.allSatisfy { $0.events.isEmpty } }

    func sink(for id: UUID) -> RecordingSink {
        if let existing = sinks[id] { return existing }
        let created = RecordingSink()
        sinks[id] = created
        return created
    }
}

@MainActor
private func report(_ path: String, on tab: TabRuntime) {
    tab.terminalDelegate.terminalDidChangeWorkingDirectory(path)
}

/// The first prompt of a shell that started where its Tab was opened.
@MainActor
private func reportOwnFolder(_ tab: TabRuntime) {
    guard let folder = tab.workingDirectory else {
        Issue.record("the Tab has no folder")
        return
    }
    report(folder, on: tab)
}

@MainActor
struct ProjectStartupDeliveryTests {
    @Test func firstPwdReportDeliversTextThenReturnExactlyOnce() async {
        let tab = TabRuntime()
        let sink = RecordingSink()
        let delivery = tab.armStartupCommand("./build.sh", sink: sink)
        #expect(sink.events.isEmpty)

        report("/work", on: tab)
        #expect(sink.events.isEmpty)
        #expect(await finished(delivery))
        #expect(sink.events == ["paste:./build.sh", "return"])

        report("/work/src", on: tab)
        #expect(await drainMainQueue())
        #expect(sink.events == ["paste:./build.sh", "return"])
    }

    @Test func deliveryIsDeferredOutOfTheCallback() async {
        let tab = TabRuntime()
        let sink = RecordingSink()
        let delivery = tab.armStartupCommand("x", sink: sink)
        report("/work", on: tab)
        #expect(!delivery.isFinished)
        #expect(sink.events.isEmpty)
        #expect(await finished(delivery))
        #expect(delivery.isFinished)
    }

    @Test func reportThatArrivedBeforeArmingStillDeliversOnce() async {
        let tab = TabRuntime()
        let sink = RecordingSink()
        report("/work", on: tab)

        let delivery = tab.armStartupCommand("claude", sink: sink)
        #expect(await finished(delivery))
        #expect(sink.events == ["paste:claude", "return"])

        report("/elsewhere", on: tab)
        #expect(await drainMainQueue())
        #expect(sink.events == ["paste:claude", "return"])
    }

    @Test func composesWithAutoNamingWhicheverIsInstalledFirst() async {
        let store = AppStateStore()

        let armedFirst = TabRuntime()
        let firstSink = RecordingSink()
        let first = armedFirst.armStartupCommand("a", sink: firstSink)
        store.wireWorkingDirectoryReporting(for: armedFirst)
        report("/one", on: armedFirst)
        #expect(await finished(first))
        #expect(firstSink.events == ["paste:a", "return"])
        #expect(armedFirst.workingDirectory == "/one")

        let wiredFirst = TabRuntime()
        let secondSink = RecordingSink()
        store.wireWorkingDirectoryReporting(for: wiredFirst)
        let second = wiredFirst.armStartupCommand("b", sink: secondSink)
        report("/two", on: wiredFirst)
        #expect(await finished(second))
        #expect(secondSink.events == ["paste:b", "return"])
        #expect(wiredFirst.workingDirectory == "/two")

        store.wireWorkingDirectoryReporting(for: wiredFirst)
        report("/three", on: wiredFirst)
        #expect(await drainMainQueue())
        #expect(secondSink.events == ["paste:b", "return"])
        #expect(wiredFirst.workingDirectory == "/three")
    }

    @Test func multiLineCommandSendsEachLineWithItsOwnReturn() async {
        let tab = TabRuntime()
        let sink = RecordingSink()
        let delivery = tab.armStartupCommand("cd src\n\n  \nmake\r\nls", sink: sink)
        report("/work", on: tab)
        #expect(await finished(delivery))
        #expect(sink.events == ["paste:cd src", "return", "paste:make", "return", "paste:ls", "return"])
    }

    @Test func controlAndFormatCharactersAreDroppedFromTheText() {
        #expect(StartupCommandDelivery.lines(from: "echo\u{1B}[201~ hi\tthere\u{7}") == ["echo[201~ hi\tthere"])
        #expect(StartupCommandDelivery.lines(from: "ls \u{202E}gnp.txt\u{200B}\u{2066}") == ["ls gnp.txt"])
    }

    @Test func refusedInputStopsAndDoesNotRetry() async {
        let tab = TabRuntime()
        let sink = RecordingSink()
        sink.accepts = false
        let delivery = tab.armStartupCommand("a\nb", sink: sink)
        report("/work", on: tab)
        #expect(await finished(delivery))
        sink.accepts = true
        report("/work/src", on: tab)
        #expect(await drainMainQueue())
        #expect(sink.events.isEmpty)
    }
}

@MainActor
struct ProjectStartupHashTests {
    private func project(_ tabs: [ProjectTab]) -> Project {
        Project(name: "P", rootPath: "/tmp/p", layout: ProjectLayout(root: .pane(.terminal(tabs: tabs))))
    }

    @Test func digestIsStableAcrossLaunches() {
        let p = project([
            ProjectTab(title: "build", workingDirectory: ".", startupCommand: "./build.sh"),
            ProjectTab(title: nil, workingDirectory: "src", startupCommand: "claude"),
        ])
        #expect(p.startupCommandsHash == "c7328cdec1f2d03bd616c62de28795e8346937d970bb97cc617c2be5122b30cc")
    }

    @Test func commandDirectoryAndOrderChangeTheHash() {
        let a = ProjectTab(title: "a", workingDirectory: ".", startupCommand: "make")
        let b = ProjectTab(title: "b", workingDirectory: "src", startupCommand: "claude")
        let base = project([a, b]).startupCommandsHash

        var editedCommand = a
        editedCommand.startupCommand = "make all"
        #expect(project([editedCommand, b]).startupCommandsHash != base)

        var editedDirectory = a
        editedDirectory.workingDirectory = "src"
        #expect(project([editedDirectory, b]).startupCommandsHash != base)

        #expect(project([b, a]).startupCommandsHash != base)
    }

    @Test func titleChangeAndBlankCommandsDoNotChangeTheHash() {
        let a = ProjectTab(title: "a", workingDirectory: ".", startupCommand: "make")
        let base = project([a]).startupCommandsHash

        var retitled = a
        retitled.title = "renamed"
        #expect(project([retitled]).startupCommandsHash == base)

        let blank = ProjectTab(title: "x", workingDirectory: "src", startupCommand: "  ")
        #expect(project([a, blank]).startupCommandsHash == base)
    }

    @Test func changingTheRootChangesTheHash() {
        let tabs = [ProjectTab(workingDirectory: ".", startupCommand: "./build.sh")]
        let layout = ProjectLayout(root: .pane(.terminal(tabs: tabs)))
        let here = Project(name: "P", rootPath: "/tmp/p", layout: layout)
        let there = Project(name: "P", rootPath: "/tmp/q", layout: layout)
        #expect(here.startupCommandsHash != there.startupCommandsHash)
    }

    @Test func fieldBoundariesAreUnambiguous() {
        let one = project([ProjectTab(workingDirectory: "a", startupCommand: "bc")])
        let two = project([ProjectTab(workingDirectory: "ab", startupCommand: "c")])
        #expect(one.startupCommandsHash != two.startupCommandsHash)
    }
}

@MainActor
struct ProjectStartupTrustLogicTests {
    private func project(run: Bool, approved: String?, command: String? = "make") -> Project {
        Project(
            name: "P", rootPath: "/tmp/p",
            layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(startupCommand: command)]))),
            runStartupCommandsOnOpen: run, approvedCommandsHash: approved)
    }

    @Test func toggleOffRunsNothingAndNeverPrompts() {
        let p = project(run: false, approved: nil)
        #expect(ProjectStartupTrust.decide(p) == .skip)
    }

    @Test func noCommandsNeverPrompts() {
        #expect(ProjectStartupTrust.decide(project(run: true, approved: nil, command: " ")) == .skip)
    }

    @Test func matchingHashRunsWithoutPrompt() {
        var p = project(run: true, approved: nil)
        p.approvedCommandsHash = p.startupCommandsHash
        #expect(ProjectStartupTrust.decide(p) == .runWithoutPrompt)
    }

    @Test func missingOrDifferentHashPrompts() {
        #expect(ProjectStartupTrust.decide(project(run: true, approved: nil)) == .prompt)
        #expect(ProjectStartupTrust.decide(project(run: true, approved: "stale")) == .prompt)
    }

    @Test func startMyOwnRunsWithARememberedApproval() {
        var p = onServer(project(run: true, approved: nil))
        p.hosts["aa11"] = ProjectHostUse(approvedHash: p.startupCommandsHash)
        #expect(ProjectStartupTrust.runsOnStartMyOwn(p, onServer: "aa11", hashRunThisOpen: nil))
    }

    @Test func startMyOwnRunsWhenThisOpenRanTheSameCommands() {
        let p = onServer(project(run: true, approved: nil))
        #expect(ProjectStartupTrust.runsOnStartMyOwn(p, onServer: "aa11", hashRunThisOpen: p.startupCommandsHash))
        #expect(!ProjectStartupTrust.runsOnStartMyOwn(p, onServer: "aa11", hashRunThisOpen: nil))
    }

    @Test func startMyOwnDoesNotRunChangedCommands() {
        let ran = onServer(project(run: true, approved: nil, command: "make"))
        let changed = onServer(project(run: true, approved: nil, command: "make test"))
        #expect(!ProjectStartupTrust.runsOnStartMyOwn(changed, onServer: "aa11", hashRunThisOpen: ran.startupCommandsHash))
    }

    @Test func startMyOwnDoesNotRunWithTheToggleOff() {
        var p = onServer(project(run: false, approved: nil))
        p.hosts["aa11"] = ProjectHostUse(approvedHash: p.startupCommandsHash)
        #expect(!ProjectStartupTrust.runsOnStartMyOwn(p, onServer: "aa11", hashRunThisOpen: p.startupCommandsHash))
    }

    // MARK: - The place (#1208)

    private func onServer(_ project: Project, root: String = "~/Developer/app") -> Project {
        project.opening(on: ProjectRemote(serverKeyHash: "aa11", serverName: "gordon.local", rootPath: root))
    }

    @Test func startMyOwnNeedsTheServersApproval() {
        var p = onServer(project(run: true, approved: nil))
        p.approvedCommandsHash = p.withoutRemote.startupCommandsHash
        #expect(!ProjectStartupTrust.runsOnStartMyOwn(p, onServer: "aa11", hashRunThisOpen: nil), "allowed on this Mac only")
        p.hosts["aa11"] = ProjectHostUse(approvedHash: p.startupCommandsHash)
        #expect(ProjectStartupTrust.runsOnStartMyOwn(p, onServer: "aa11", hashRunThisOpen: nil))
        #expect(!ProjectStartupTrust.runsOnStartMyOwn(p, onServer: "bb22", hashRunThisOpen: p.startupCommandsHash))
        let here = p.withoutRemote
        #expect(!ProjectStartupTrust.runsOnStartMyOwn(here, onServer: "aa11", hashRunThisOpen: here.startupCommandsHash))
    }

    /// Worked out outside Batty with the encoding of 1.6.5.
    @Test func existingApprovalsStillFit() {
        let here = project(run: true, approved: "0d32e6c12908c93c9a4477281a7970c99d0b188448189d713f25482bf94c379d")
        #expect(ProjectStartupTrust.decide(here) == .runWithoutPrompt)
        var there = onServer(project(run: true, approved: nil))
        there.hosts["aa11"] = ProjectHostUse(approvedHash: "6698b6bcf5faa8421a28bdf65c123543fbe3875acdb9cb931ce859463a9b59ab")
        #expect(ProjectStartupTrust.decide(there) == .runWithoutPrompt)
    }

    @Test func theHereHashIsPinned() {
        #expect(onServer(project(run: true, approved: nil)).startupCommandsHash(here: "/tmp/p")
            == "cc4816d5ec2107172aafb397632f1d8a7ef4d91104157592edaacc69a3d6d7c8")
    }

    @Test func theHereHashCoversTheFolder() {
        let p = onServer(project(run: true, approved: nil))
        #expect(p.startupCommandsHash(here: "/tmp/p") != p.startupCommandsHash(here: "/tmp/q"))
        let changed = onServer(project(run: true, approved: nil, command: "make test"))
        #expect(p.startupCommandsHash(here: "/tmp/p") != changed.startupCommandsHash(here: "/tmp/p"))
    }

    /// This Mac × a host, which may land in a folder here.
    @Test func eachPlaceHasItsOwnApproval() {
        var p = project(run: true, approved: nil)
        let there = onServer(p), landed = ProjectStartupPlace.here(root: "/tmp/p")
        #expect(ProjectStartupTrust.outcome(for: .run(rememberApproval: true), project: p).approval == .thisMac(p.startupCommandsHash))
        #expect(ProjectStartupTrust.outcome(for: .run(rememberApproval: true), project: there).approval == .host(pin: "aa11", there.startupCommandsHash))
        #expect(ProjectStartupTrust.outcome(for: .run(rememberApproval: true), project: there, place: landed).approval == nil)

        p.approvedCommandsHash = p.startupCommandsHash
        #expect(ProjectStartupTrust.decide(p) == .runWithoutPrompt)
        #expect(ProjectStartupTrust.decide(onServer(p)) == .prompt)
        p.approvedCommandsHash = nil
        p.hosts["aa11"] = ProjectHostUse(approvedHash: there.startupCommandsHash)
        #expect(ProjectStartupTrust.decide(p) == .prompt)
        #expect(ProjectStartupTrust.decide(onServer(p)) == .runWithoutPrompt)
        #expect(ProjectStartupTrust.decide(onServer(p), place: landed) == .prompt)
        #expect(ProjectStartupTrust.decide(onServer(p, root: "~/other")) == .prompt)
        #expect(ProjectStartupTrust.decide(p.opening(on: ProjectRemote(serverKeyHash: "bb22", serverName: "gordon.local", rootPath: "~/Developer/app"))) == .prompt)
    }

    /// `~sam` can't be read as a path here, so rule 3 takes the Project's own
    /// folder on the server's Mac.
    @Test func aFallbackFolderOnTheServersMacIsNotAsNamed() throws {
        func place(root: String) throws -> ProjectStartupPlace {
            let p = onServer(project(run: true, approved: nil), root: root)
            let target = try ProjectOpenTarget.resolve(
                project: p, remoteFlag: true, gateOpen: true, pairedServers: [], serversLoaded: true, presence: { _ in .folder },
                home: Self.home, localServerKeyHashes: ["aa11"])
            return target.startupPlace(of: p, home: Self.home, ownServerKeyHashes: ["aa11"])
        }
        #expect(try place(root: "~sam/app") == .here(root: "/tmp/p"))
        #expect(try place(root: "~/app") == .asNamed)
    }

    @Test func choicesMapToOutcomes() {
        let p = project(run: true, approved: nil)
        #expect(ProjectStartupTrust.outcome(for: .openWithoutRunning, project: p)
            == ProjectStartupOutcome(runCommands: false, approval: nil))
        #expect(ProjectStartupTrust.outcome(for: .run(rememberApproval: true), project: p)
            == ProjectStartupOutcome(runCommands: true, approval: .thisMac(p.startupCommandsHash)))
        #expect(ProjectStartupTrust.outcome(for: .run(rememberApproval: false), project: p)
            == ProjectStartupOutcome(runCommands: true, approval: nil))
    }

    @Test func rowsNameThePaneAndTab() {
        let p = Project(
            name: "P", rootPath: "/tmp/p",
            layout: .preset(.horizontalSplit))
        var edited = p
        edited.layout = ProjectLayout(root: .split(direction: .horizontal, children: [
            .pane(.terminal(tabs: [ProjectTab(title: "build", startupCommand: "./build.sh")])),
            .pane(.terminal(tabs: [ProjectTab(), ProjectTab(title: " ", startupCommand: "claude")])),
        ]))
        let rows = ProjectStartupTrust.rows(for: edited)
        #expect(rows.map(\.label) == ["Pane 1 \u{00B7} build", "Pane 2 \u{00B7} Tab 2"])
        #expect(rows.map(\.command) == ["./build.sh", "claude"])
    }

    @Test func rowsShowTheTextThatWillRun() {
        let p = Project(
            name: "P", rootPath: "/tmp/p",
            layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(startupCommand: "ls \u{202E}gnp\nmake")]))))
        #expect(ProjectStartupTrust.rows(for: p).map(\.command) == ["ls gnp\nmake"])
    }

    // MARK: - The folder (#1206)

    private static let home = "/Users/sam"
    private static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")

    private func inFolder(_ folder: String, title: String? = nil, root: String = "/Users/sam/Developer/app", remoteRoot: String? = nil) -> Project {
        Project(
            name: "P", rootPath: root,
            layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(title: title, workingDirectory: folder, startupCommand: "rm -rf dist")]))),
            remote: remoteRoot.map { ProjectRemote(serverKeyHash: "aa11", serverName: "gordon.local", rootPath: $0) },
            opensOn: remoteRoot == nil ? .thisMac : .remote)
    }

    private func folder(_ project: Project, target: ProjectOpenTarget? = nil) -> String? {
        ProjectStartupTrust.rows(for: project, target: target, homeDirectory: Self.home).first?.folder
    }

    @Test func aRowShowsTheWholeFolder() {
        #expect(folder(inFolder("web/dist", root: "/srv/app")) == "/srv/app/web/dist")
        #expect(folder(inFolder("web/../api", root: "/srv/app")) == "/srv/app/api")
        #expect(folder(inFolder("web"), target: .thisMac(root: "/srv/other")) == "/srv/other/web", "where it opens, not where it is saved")
    }

    @Test func aFolderInHomeIsShownWithATilde() {
        #expect(folder(inFolder("web")) == "~/Developer/app/web")
    }

    @Test func aTabInTheRootShowsTheRoot() {
        #expect(folder(inFolder(".")) == "~/Developer/app")
    }

    @Test func aServersFolderKeepsItsTildeAndNamesTheServer() {
        let target = ProjectOpenTarget.remote(server: Self.gordon, root: "~/Developer/app", localRoot: nil)
        #expect(folder(inFolder("web", remoteRoot: "~/Developer/app"), target: target) == "gordon:~/Developer/app/web")
        let absolute = ProjectOpenTarget.remote(server: Self.gordon, root: "/Users/sam/app", localRoot: nil)
        #expect(folder(inFolder("web", remoteRoot: "/Users/sam/app"), target: absolute) == "gordon:/Users/sam/app/web", "this Mac's home means nothing there")
    }

    @Test(arguments: [".", "web", "../web", "web/../../api", "/usr/local"])
    func theFolderShownOnAServerIsTheOneSentToIt(relative: String) throws {
        let project = inFolder(relative, remoteRoot: "~/Developer/app")
        let target = ProjectOpenTarget.remote(server: Self.gordon, root: "~/Developer/app", localRoot: nil)
        var sent: [String?] = []
        _ = try ProjectTreeBuilder.build(project: project, isSessionSelected: false, target: target, remoteTab: { server, request in
            if case .projectSlot(let slot) = request { sent.append(slot.workingDirectory) }
            return RemoteTabSpec(server: server, request: request, channel: FakeRemoteChannel(), clock: TestClock())
        })
        #expect(sent.count == 1)
        let folderSent = try #require(sent.first ?? nil)
        #expect(folder(project, target: target) == "gordon:\(folderSent)")
    }

    @Test func invisibleCharactersInAFolderAreShown() {
        #expect(folder(inFolder("we\u{200B}b", root: "/srv")) == "/srv/we\\u{200B}b")
        #expect(folder(inFolder("a\u{202E}b", root: "/srv")) == "/srv/a\\u{202E}b")
        #expect(folder(inFolder("a\nb\u{2028}c\u{A0}d", root: "/srv")) == "/srv/a\\u{A}b\\u{2028}c\\u{A0}d")
        #expect(folder(inFolder("web /my app/ x", root: "/srv")) == "/srv/web\\u{20}/my app/\\u{20}x")
        #expect(folder(inFolder("web\u{FE00}\u{3164}\u{2800}", root: "/srv")) == "/srv/web\\u{FE00}\\u{3164}\\u{2800}", "unseen, though no format characters")
        #expect(folder(inFolder("caf\u{E9}/\u{2764}\u{FE0F}", root: "/srv")) == "/srv/caf\u{E9}/\u{2764}\u{FE0F}")
        #expect(folder(inFolder("  ", root: "/srv")) == "/srv/\\u{20}\\u{20}")
    }

    @Test func aTitleCanNotAddALineToTheSheet() {
        let rows = ProjectStartupTrust.rows(for: inFolder(".", title: "build\n$ echo\u{202E} safe\u{2028}x"))
        #expect(rows.map(\.label) == ["Pane 1 \u{00B7} build $ echo safe x"])
    }

    @Test func aFolderThatLeavesTheRootIsShownAsSaved() {
        #expect(folder(inFolder("../other")) == "../other")
        #expect(folder(inFolder("/usr/local")) == "/usr/local")
    }

    @Test func aChangedFolderChangesTheRowAndTheHash() {
        func target(_ project: Project) -> ProjectOpenTarget? {
            project.opensRemotely ? .remote(server: Self.gordon, root: project.remote!.rootPath, localRoot: nil) : nil
        }
        func expectBothDiffer(_ a: Project, _ b: Project, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(folder(a, target: target(a)) != folder(b, target: target(b)), sourceLocation: sourceLocation)
            #expect(a.startupCommandsHash != b.startupCommandsHash, sourceLocation: sourceLocation)
        }
        expectBothDiffer(inFolder("web"), inFolder("api"))
        expectBothDiffer(inFolder("web"), inFolder("web", root: "/srv/app"))
        let remote = inFolder("web", remoteRoot: "~/app")
        expectBothDiffer(remote, inFolder("web", remoteRoot: "~/other"))
        var here = remote
        here.opensOn = .thisMac
        expectBothDiffer(remote, here)
    }
}

@MainActor
struct ProjectStartupOpenTests {
    private func firstTab(of session: SessionRuntime) -> TabRuntime {
        session.tree.allPanes[0].tabs[0]
    }

    @Test func toggleOffOpensWithoutSheetOrCommands() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project(runOnOpen: false)
        try store.projectStore.upsert(project)

        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)

        let session = try #require(try result?.get().session)
        #expect(store.windows.allSatisfy { $0.pendingStartupTrusts.isEmpty })
        let tab = firstTab(of: session)
        reportOwnFolder(tab)
        #expect(await drainMainQueue())
        #expect(fixture.sinks.sink(for: tab.id).events.isEmpty)
    }

    @Test func matchingHashRunsWithoutSheet() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        var project = fixture.project()
        project.approvedCommandsHash = project.startupCommandsHash
        try store.projectStore.upsert(project)

        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)

        let session = try #require(try result?.get().session)
        #expect(store.windows.allSatisfy { $0.pendingStartupTrusts.isEmpty })
        let tab = firstTab(of: session)
        reportOwnFolder(tab)
        #expect(await fixture.sinks.sink(for: tab.id).waitForEvents(2))
        #expect(fixture.sinks.sink(for: tab.id).events == ["paste:./build.sh", "return"])
    }

    @Test func newCommandsAskFirstAndCreateNothingUntilAnswered() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project()
        try store.projectStore.upsert(project)
        let sessionsBefore = store.windows.flatMap(\.sessions).count

        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)

        #expect(result == nil)
        #expect(store.windows.flatMap(\.sessions).count == sessionsBefore)
        let window = try #require(store.defaultTargetWindow())
        let request = try #require(window.pendingStartupTrusts.first)
        #expect(request.projectName == "Demo")
        #expect(request.rows.map(\.command) == ["./build.sh"])
    }

    @Test func theRequestsRowsShowWhereItOpens() throws {
        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { _ in })
        let request = try #require(f.store.defaultTargetWindow()?.pendingStartupTrusts.first)
        #expect(request.serverName == "gordon.local")
        #expect(request.rows.map(\.folder) == ["gordon:\(RemoteProjectFixture.remoteRoot)"])
    }

    /// Not paired, no key of this Mac known, and the server's folder is here:
    /// the Project opens on this Mac, so the row must not name the server.
    @Test func aServersProjectThatOpensHereShowsThisMacsFolder() async throws {
        let f = try RemoteProjectFixture(localRootExists: true, startupCommand: "make", remoteRootIsTheLocalRoot: true, servers: [])
        defer { f.tearDown() }
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { result = $0 })
        await awaitTaskBounded(f.store.projectOpenTask)
        let request = try #require(f.store.defaultTargetWindow()?.pendingStartupTrusts.first)
        #expect(request.rows.map(\.folder) == [ProjectPickerModel.abbreviate(path: f.localRoot.path, homeDirectory: NSHomeDirectory())])

        f.store.resolveStartupTrust(requestID: request.id, choice: .run(rememberApproval: false))
        await awaitTaskBounded(f.store.projectOpenTask)
        let tab = try #require(try result?.get().session.tree.allPanes.first?.tabs.first)
        #expect(!tab.isRemote)
        #expect(tab.workingDirectory == f.localRoot.path)
    }

    /// The folder with the server's path decides which computer is named, so
    /// the sheet waits for it, and can be withdrawn meanwhile.
    @Test func theSheetWaitsForTheFolderThatDecidesThePlace() async throws {
        let held = HeldFolders()
        defer { held.disk.releaseAll() }
        let f = try RemoteProjectFixture(startupCommand: "make", remoteRootIsTheLocalRoot: true, servers: [], localFolders: held.folders)
        defer { f.tearDown() }
        held.disk.hold(f.localRoot.path)
        let window = try #require(f.store.defaultTargetWindow())
        var results: [Result<AppStateStore.ProjectOpenResult, Error>] = []
        let withdrawn = try #require(f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { results.append($0) }))
        let first = f.store.projectOpenTask
        #expect(await held.disk.started.next() == f.localRoot.path)
        #expect(window.pendingStartupTrusts.isEmpty)
        f.store.cancelProjectOpen(id: withdrawn)
        #expect(throws: ProjectOpenError.cancelled) { _ = try #require(results.first).get() }

        let asked = f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { results.append($0) })
        held.disk.makeEveryFolderExist()
        held.disk.releaseAll()
        await awaitTaskBounded(first)
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(window.pendingStartupTrusts.map(\.openID) == [asked])
        #expect(window.pendingStartupTrusts.first?.rows.map(\.folder) == [ProjectPickerModel.abbreviate(path: f.localRoot.path, homeDirectory: NSHomeDirectory())])
        #expect(!held.disk.touchedTheMainThread)
    }

    @Test func aSecondClickJoinsTheRequestThatWaitsForItsSheet() async throws {
        let held = HeldFolders()
        defer { held.disk.releaseAll() }
        let f = try RemoteProjectFixture(startupCommand: "make", remoteRootIsTheLocalRoot: true, servers: [], localFolders: held.folders)
        defer { f.tearDown() }
        held.disk.makeEveryFolderExist()
        held.disk.hold(f.localRoot.path)
        let window = try #require(f.store.defaultTargetWindow())
        var results: [Result<AppStateStore.ProjectOpenResult, Error>] = []
        let first = f.store.requestOpenProject(id: f.project.id, mode: .openNew, onServer: f.remote, completion: { results.append($0) })
        let waiting = f.store.projectOpenTask
        #expect(await held.disk.started.next() == f.localRoot.path)
        #expect(f.store.requestOpenProject(id: f.project.id, mode: .openNew, onServer: f.remote, completion: { results.append($0) }) == first)
        let other = f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { _ in })
        #expect(other != first, "another mode is another request")
        let cli = f.store.requestOpenProject(id: f.project.id, mode: .openNew, onServer: f.remote, fromCli: true, completion: { _ in })
        #expect(cli != first, "the CLI withdraws its own")
        for id in [other, cli].compactMap({ $0 }) { f.store.cancelProjectOpen(id: id) }

        held.disk.releaseAll()
        await awaitTaskBounded(waiting)
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(window.pendingStartupTrusts.map(\.openID) == [first].compactMap { $0 })
        f.store.resolveStartupTrust(requestID: try #require(window.pendingStartupTrusts.first).id, choice: .run(rememberApproval: false))
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(try results.map { try $0.get().session.id }.count == 2, "both callers get the answer")
        #expect(Set(try results.map { try $0.get().session.id }).count == 1)
        #expect(f.store.windows.flatMap(\.sessions).filter { $0.projectID == f.project.id }.count == 1)
    }

    @Test func commandsChangedBeforeTheSheetIsUpAreTheOnesItShows() async throws {
        let held = HeldFolders()
        defer { held.disk.releaseAll() }
        let f = try RemoteProjectFixture(startupCommand: "make", remoteRootIsTheLocalRoot: true, servers: [], localFolders: held.folders)
        defer { f.tearDown() }
        held.disk.makeEveryFolderExist()
        held.disk.hold(f.localRoot.path)
        let window = try #require(f.store.defaultTargetWindow())
        var results: [Result<AppStateStore.ProjectOpenResult, Error>] = []
        let asked = f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { results.append($0) })
        let waiting = f.store.projectOpenTask
        #expect(await held.disk.started.next() == f.localRoot.path)
        var edited = try #require(f.store.projectStore.project(id: f.project.id))
        var panes = edited.layout.panes
        panes[0].tabs[0].startupCommand = "make install"
        edited.layout.root = edited.layout.root.withPanes(panes)
        try f.store.projectStore.upsert(edited)

        held.disk.releaseAll()
        await awaitTaskBounded(waiting)
        // The question asked again for the changed Project.
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(window.pendingStartupTrusts.map(\.openID) == [asked].compactMap { $0 }, "one sheet, of the open the caller has")
        #expect(window.pendingStartupTrusts.first?.rows.map(\.command) == ["make install"])
        #expect(window.pendingStartupTrusts.first?.commandsHash == edited.opening(on: f.remote).startupCommandsHash)
        #expect(results.isEmpty)
    }

    @Test func aProjectDeletedBeforeTheSheetIsUpFailsOnce() async throws {
        let held = HeldFolders()
        defer { held.disk.releaseAll() }
        let f = try RemoteProjectFixture(startupCommand: "make", remoteRootIsTheLocalRoot: true, servers: [], localFolders: held.folders)
        defer { f.tearDown() }
        held.disk.hold(f.localRoot.path)
        var results: [Result<AppStateStore.ProjectOpenResult, Error>] = []
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { results.append($0) })
        let waiting = f.store.projectOpenTask
        #expect(await held.disk.started.next() == f.localRoot.path)
        try f.store.projectStore.delete(id: f.project.id)
        held.disk.releaseAll()
        await awaitTaskBounded(waiting)
        #expect(results.count == 1)
        #expect(throws: ProjectOpenError.unknownProject(f.project.id)) { _ = try #require(results.first).get() }
        #expect(f.store.defaultTargetWindow()?.pendingStartupTrusts.isEmpty == true)
    }

    /// It didn't answer for the sheet, which then names the server, but does
    /// when the Project opens.
    @Test func aPlaceThatChangesAfterTheSheetAsksAgain() async throws {
        let held = HeldFolders()
        defer { held.disk.releaseAll() }
        let f = try RemoteProjectFixture(startupCommand: "make", remoteRootIsTheLocalRoot: true, servers: [], localFolders: held.folders)
        defer { f.tearDown() }
        let window = try #require(f.store.defaultTargetWindow())
        var results: [Result<AppStateStore.ProjectOpenResult, Error>] = []
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { results.append($0) })
        await awaitTaskBounded(f.store.projectOpenTask)
        let first = try #require(window.pendingStartupTrusts.first)
        #expect(first.rows.first?.folder.hasPrefix("gordon") == true)

        held.disk.makeEveryFolderExist()
        f.store.resolveStartupTrust(requestID: first.id, choice: .run(rememberApproval: true))
        // The open, and then the question it asked again.
        let opening = f.store.projectOpenTask
        await awaitTaskBounded(opening)
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(results.isEmpty && f.store.openProjectIDs.isEmpty)
        #expect(f.store.projectStore.project(id: f.project.id)?.approvedCommandsHash == nil)
        let second = try #require(window.pendingStartupTrusts.first)
        #expect(second.rows.map(\.folder) == [ProjectPickerModel.abbreviate(path: f.localRoot.path, homeDirectory: NSHomeDirectory())])

        f.store.resolveStartupTrust(requestID: second.id, choice: .run(rememberApproval: false))
        await awaitTaskBounded(f.store.projectOpenTask)
        let session = try #require(results.first).get().session
        #expect(session.tree.allPanes.flatMap(\.tabs).allSatisfy { !$0.isRemote })
    }

    /// A paired server's sheet depends on no folder here.
    @Test func aPairedServersSheetWaitsForNothing() throws {
        let held = HeldFolders()
        let f = try RemoteProjectFixture(startupCommand: "make", remoteRootIsTheLocalRoot: true, localFolders: held.folders)
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { _ in })
        #expect(f.store.defaultTargetWindow()?.pendingStartupTrusts.count == 1)
        #expect(held.disk.calls.isEmpty)
    }

    @Test func aOneTimeOpenOnAServerShowsThatServersFolder() throws {
        let f = try RemoteProjectFixture(localRootExists: true, startupCommand: "make")
        defer { f.tearDown() }
        let other = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "~/elsewhere")
        f.store.requestOpenProject(id: f.project.id, onServer: other, completion: { _ in })
        let request = try #require(f.store.defaultTargetWindow()?.pendingStartupTrusts.first)
        #expect(request.canRemember)
        #expect(request.rows.map(\.folder) == ["gordon:~/elsewhere"])
    }

    @Test func withRemoteTerminalsOffTheRowShowsThisMacsFolder() async throws {
        let f = try RemoteProjectFixture(optIn: false, localRootExists: true, startupCommand: "make")
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { _ in })
        await awaitTaskBounded(f.store.projectOpenTask)
        let request = try #require(f.store.defaultTargetWindow()?.pendingStartupTrusts.first)
        #expect(request.rows.map(\.folder) == [ProjectPickerModel.abbreviate(path: f.localRoot.path, homeDirectory: NSHomeDirectory())])
    }

    // MARK: - The sheet of an open that lands elsewhere (#1208)

    @Test func theSheetSaysWhyItOpensHere() async throws {
        let off = try RemoteProjectFixture(optIn: false, localRootExists: true, startupCommand: "make")
        defer { off.tearDown() }
        off.store.requestOpenProject(id: off.project.id, onServer: off.remote)
        await awaitTaskBounded(off.store.projectOpenTask)
        let first = try #require(off.store.defaultTargetWindow()?.pendingStartupTrusts.first)
        #expect(first.instead?.explanation == "Opens on this Mac instead of gordon.local, because Remote Terminals is off.")

        let unpaired = try RemoteProjectFixture(localRootExists: true, startupCommand: "make", remoteRootIsTheLocalRoot: true, servers: [])
        defer { unpaired.tearDown() }
        unpaired.store.requestOpenProject(id: unpaired.project.id, onServer: unpaired.remote)
        await awaitTaskBounded(unpaired.store.projectOpenTask)
        let second = try #require(unpaired.store.defaultTargetWindow()?.pendingStartupTrusts.first)
        #expect(second.instead?.explanation
            == "Opens on this Mac instead of gordon.local, because this Mac isn\u{2019}t paired with gordon.local.")
        #expect(ProjectOpensHereInstead.remoteOff(server: "a\u{202E}b").explanation?.contains("a\\u{202E}b") == true)
        #expect(ProjectOpensHereInstead.otherFolder.explanation == nil)
    }

    /// The answer for the host is kept beside the one for this Mac, and each is asked for once.
    @Test func anApprovalOnAHostIsKeptBesideThisMacs() async throws {
        let f = try RemoteProjectFixture(localRootExists: true, startupCommand: "make")
        defer { f.tearDown() }
        var project = f.project
        project.approvedCommandsHash = project.startupCommandsHash
        try f.store.projectStore.upsert(project)
        func open(_ remote: ProjectRemote?) async -> [ProjectStartupTrustRequest] {
            f.store.requestOpenProject(id: project.id, mode: .openNew, onServer: remote)
            await awaitTaskBounded(f.store.projectOpenTask)
            return f.store.windows.flatMap(\.pendingStartupTrusts)
        }
        let request = try #require(await open(f.remote).first)
        #expect(request.canRemember)
        f.store.resolveStartupTrust(requestID: request.id, choice: .run(rememberApproval: true))
        await awaitTaskBounded(f.store.projectOpenTask)
        let stored = try #require(f.store.projectStore.project(id: project.id))
        #expect(stored.hosts["aa11"]?.approvedHash == project.opening(on: f.remote).startupCommandsHash && stored.approvedCommandsHash == project.startupCommandsHash)
        #expect(await open(f.remote).isEmpty)
        #expect(await open(nil).isEmpty)
        #expect(f.store.windows.flatMap(\.sessions).count { $0.projectID == project.id && $0.startupCommandsHashRun != nil } == 3)
    }

    /// Settings lists the server as paired, so "isn't paired" would be wrong.
    @Test(arguments: ["gordon.local", "GORDON"])
    func aServerPairedAgainWithANewKeyIsNotCalledUnpaired(savedName: String) async throws {
        let again = GatewayPairedServer(
            pin: "bb22", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil,
            addresses: [GatewayServerAddress(kind: .manual, host: "gordon.local", port: 7622)], lastWorkingAddress: nil, shortName: "gordon")
        let f = try RemoteProjectFixture(localRootExists: true, startupCommand: "make", remoteRootIsTheLocalRoot: true, servers: [again])
        defer { f.tearDown() }
        let remote = ProjectRemote(serverKeyHash: f.remote.serverKeyHash, serverName: savedName, rootPath: f.remote.rootPath)
        f.store.requestOpenProject(id: f.project.id, onServer: remote)
        await awaitTaskBounded(f.store.projectOpenTask)
        let request = try #require(f.store.defaultTargetWindow()?.pendingStartupTrusts.first)
        #expect(request.instead?.explanation == "Opens on this Mac instead of \(savedName), because \(savedName) has a new key.")
    }

    @Test func anOrdinarySheetHasNoReason() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project()
        try store.projectStore.upsert(project)
        store.requestOpenProject(id: project.id)
        await awaitTaskBounded(store.projectOpenTask)
        let here = try #require(store.defaultTargetWindow()?.pendingStartupTrusts.first)
        #expect(here.instead == nil)

        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        let there = try #require(f.store.defaultTargetWindow()?.pendingStartupTrusts.first)
        #expect(there.instead == nil)
    }

    @Test func aDoubleClickNeverAnswersTheNextSheet() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        var project = fixture.project()
        try store.projectStore.upsert(project)
        var results: [Result<AppStateStore.ProjectOpenResult, Error>] = []
        let opening = store.requestOpenProject(id: project.id, completion: { results.append($0) })
        let window = try #require(store.defaultTargetWindow())
        let first = try #require(window.pendingStartupTrusts.first)
        project.layout = ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(workingDirectory: ".", startupCommand: "rm -rf build")])))
        try store.projectStore.upsert(project)

        for _ in 0..<2 { store.resolveStartupTrust(requestID: first.id, choice: .run(rememberApproval: true)) }
        await awaitTaskBounded(store.projectOpenTask)
        #expect(window.pendingStartupTrusts.map(\.openID) == [opening].compactMap { $0 })
        #expect(window.pendingStartupTrusts.first?.rows.map(\.command) == ["rm -rf build"])
        #expect(results.isEmpty && store.openProjectIDs.isEmpty)
        #expect(store.projectStore.project(id: project.id)?.approvedCommandsHash == nil)
    }

    @Test func cancellingTheOpenBetweenTwoSheetsOpensNothing() async throws {
        let held = HeldFolders()
        defer { held.disk.releaseAll() }
        let f = try RemoteProjectFixture(startupCommand: "make", remoteRootIsTheLocalRoot: true, servers: [], localFolders: held.folders)
        defer { f.tearDown() }
        let window = try #require(f.store.defaultTargetWindow())
        var results: [Result<AppStateStore.ProjectOpenResult, Error>] = []
        let opening = try #require(f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { results.append($0) }))
        await awaitTaskBounded(f.store.projectOpenTask)
        held.disk.makeEveryFolderExist()
        held.disk.hold(f.localRoot.path)
        f.store.resolveStartupTrust(requestID: try #require(window.pendingStartupTrusts.first).id, choice: .run(rememberApproval: true))
        #expect(await held.disk.started.next() != nil)
        #expect(window.pendingStartupTrusts.isEmpty && results.isEmpty)

        f.store.cancelProjectOpen(id: opening)
        #expect(throws: ProjectOpenError.cancelled) { _ = try #require(results.first).get() }
        held.disk.releaseAll()
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(results.count == 1)
        #expect(window.pendingStartupTrusts.isEmpty && f.store.openProjectIDs.isEmpty && f.store.pendingStartupOpens.isEmpty)
    }

    @Test func runCommandsWithRememberStoresTheHashAndRuns() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project()
        try store.projectStore.upsert(project)
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        let window = try #require(store.defaultTargetWindow())
        let request = try #require(window.pendingStartupTrusts.first)

        store.resolveStartupTrust(requestID: request.id, choice: .run(rememberApproval: true))
        await awaitTaskBounded(store.projectOpenTask)

        let session = try #require(try result?.get().session)
        #expect(window.pendingStartupTrusts.isEmpty)
        #expect(store.projectStore.project(id: project.id)?.approvedCommandsHash == project.startupCommandsHash)
        let tab = firstTab(of: session)
        reportOwnFolder(tab)
        #expect(await fixture.sinks.sink(for: tab.id).waitForEvents(2))
        #expect(fixture.sinks.sink(for: tab.id).events == ["paste:./build.sh", "return"])

        var again: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, mode: .openNew, completion: { again = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        _ = try #require(try again?.get())
        #expect(window.pendingStartupTrusts.isEmpty)
    }

    @Test func rememberingTheApprovalKeepsProjectFieldsWrittenWhileTheSheetWasUp() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project()
        try store.projectStore.upsert(project)
        let opened = Date(timeIntervalSince1970: 1_900_000_000)
        store.projectUsageClock = { opened }
        store.requestOpenProject(id: project.id, completion: { _ in })
        await awaitTaskBounded(store.projectOpenTask)
        let window = try #require(store.defaultTargetWindow())
        let request = try #require(window.pendingStartupTrusts.first)
        var edited = project
        edited.color = .cyan
        try store.projectStore.upsert(edited)

        store.resolveStartupTrust(requestID: request.id, choice: .run(rememberApproval: true))
        await awaitTaskBounded(store.projectOpenTask)

        let stored = try #require(store.projectStore.project(id: project.id))
        #expect(stored.color == .cyan)
        #expect(stored.approvedCommandsHash == project.startupCommandsHash)
        #expect(stored.lastOpenedAt == opened)
    }

    @Test func runCommandsWithoutRememberLeavesTheHashAlone() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project()
        try store.projectStore.upsert(project)
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        let window = try #require(store.defaultTargetWindow())

        store.resolveStartupTrust(
            requestID: try #require(window.pendingStartupTrusts.first).id,
            choice: .run(rememberApproval: false))
        await awaitTaskBounded(store.projectOpenTask)

        let session = try #require(try result?.get().session)
        #expect(store.projectStore.project(id: project.id)?.approvedCommandsHash == nil)
        let tab = firstTab(of: session)
        reportOwnFolder(tab)
        #expect(await fixture.sinks.sink(for: tab.id).waitForEvents(2))
        #expect(fixture.sinks.sink(for: tab.id).events == ["paste:./build.sh", "return"])
    }

    @Test func openWithoutRunningOpensButRunsNothingAndKeepsTheHash() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project(approved: "stale")
        try store.projectStore.upsert(project)
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        let window = try #require(store.defaultTargetWindow())

        store.resolveStartupTrust(
            requestID: try #require(window.pendingStartupTrusts.first).id,
            choice: .openWithoutRunning)
        await awaitTaskBounded(store.projectOpenTask)

        let session = try #require(try result?.get().session)
        #expect(store.projectStore.project(id: project.id)?.approvedCommandsHash == "stale")
        let tab = firstTab(of: session)
        reportOwnFolder(tab)
        #expect(await drainMainQueue())
        #expect(fixture.sinks.sink(for: tab.id).events.isEmpty)
    }

    @Test func dismissingTheSheetCancelsTheOpen() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project()
        try store.projectStore.upsert(project)
        let sessionsBefore = store.windows.flatMap(\.sessions).count
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        let window = try #require(store.defaultTargetWindow())

        store.cancelStartupTrust(requestID: try #require(window.pendingStartupTrusts.first).id)

        #expect(throws: ProjectOpenError.cancelled) { try result?.get() }
        #expect(window.pendingStartupTrusts.isEmpty)
        #expect(store.windows.flatMap(\.sessions).count == sessionsBefore)
    }

    @Test func focusingAnOpenProjectNeverPromptsOrRuns() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project(runOnOpen: false)
        try store.projectStore.upsert(project)
        _ = try store.openProject(id: project.id)

        var edited = project
        edited.runStartupCommandsOnOpen = true
        try store.projectStore.upsert(edited)
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)

        #expect(try result?.get().wasCreated == false)
        #expect(store.windows.allSatisfy { $0.pendingStartupTrusts.isEmpty })
    }

    @Test func commandsLandOnTheirOwnPaneAndTab() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        var project = Project(
            name: "Two", rootPath: fixture.root.path,
            layout: ProjectLayout(root: .split(direction: .horizontal, children: [
                .pane(.terminal(tabs: [ProjectTab(startupCommand: "one")])),
                .pane(.terminal(tabs: [ProjectTab(), ProjectTab(workingDirectory: "src", startupCommand: "two")])),
            ])),
            runStartupCommandsOnOpen: true)
        project.approvedCommandsHash = project.startupCommandsHash
        try store.projectStore.upsert(project)

        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        let panes = try #require(try result?.get().session).tree.allPanes
        for pane in panes { for tab in pane.tabs { reportOwnFolder(tab) } }

        #expect(await fixture.sinks.sink(for: panes[0].tabs[0].id).waitForEvents(2))

        #expect(fixture.sinks.sink(for: panes[0].tabs[0].id).events == ["paste:one", "return"])
        #expect(await drainMainQueue())
        #expect(fixture.sinks.sink(for: panes[1].tabs[0].id).events.isEmpty)
        #expect(await fixture.sinks.sink(for: panes[1].tabs[1].id).waitForEvents(2))
        #expect(fixture.sinks.sink(for: panes[1].tabs[1].id).events == ["paste:two", "return"])
    }

    @Test func removingTheWindowCancelsItsPendingRequest() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project()
        try store.projectStore.upsert(project)
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        let window = try #require(store.defaultTargetWindow())
        #expect(window.pendingStartupTrusts.count == 1)

        store.removeWindow(id: window.id)

        #expect(throws: ProjectOpenError.cancelled) { try result?.get() }
        #expect(window.pendingStartupTrusts.isEmpty)
        #expect(store.pendingStartupOpens.isEmpty)
        #expect(store.openProjectIDs.isEmpty)
    }

    @Test func editingTheCommandsWhileTheSheetIsOpenAsksAgain() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project()
        try store.projectStore.upsert(project)
        var results: [Result<AppStateStore.ProjectOpenResult, Error>] = []
        store.requestOpenProject(id: project.id, completion: { results.append($0) })
        await awaitTaskBounded(store.projectOpenTask)
        let window = try #require(store.defaultTargetWindow())
        let original = try #require(window.pendingStartupTrusts.first)

        var edited = project
        edited.layout = ProjectLayout(root: .pane(.terminal(tabs: [
            ProjectTab(title: "build", workingDirectory: ".", startupCommand: "rm -rf build"),
        ])))
        try store.projectStore.upsert(edited)
        store.resolveStartupTrust(requestID: original.id, choice: .run(rememberApproval: true))
        await awaitTaskBounded(store.projectOpenTask)

        #expect(results.isEmpty)
        let renewed = try #require(window.pendingStartupTrusts.first)
        #expect(window.pendingStartupTrusts.count == 1)
        #expect(renewed.id != original.id)
        #expect(renewed.commandsHash == edited.startupCommandsHash)
        #expect(renewed.commandsHash != original.commandsHash)
        #expect(renewed.rows.map(\.command) == ["rm -rf build"])
        #expect(store.projectStore.project(id: project.id)?.approvedCommandsHash == nil)
        #expect(store.openProjectIDs.isEmpty)
        for pane in window.sessions.flatMap({ $0.tree.allPanes }) {
            for tab in pane.tabs { report(fixture.root.path, on: tab) }
        }
        #expect(await drainMainQueue())
        #expect(fixture.sinks.isEmpty)
    }

    @Test func turningTheRunToggleOffWhileTheSheetIsOpenRunsNothing() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project()
        try store.projectStore.upsert(project)
        var results: [Result<AppStateStore.ProjectOpenResult, Error>] = []
        store.requestOpenProject(id: project.id, completion: { results.append($0) })
        await awaitTaskBounded(store.projectOpenTask)
        let window = try #require(store.defaultTargetWindow())
        let original = try #require(window.pendingStartupTrusts.first)

        var edited = project
        edited.runStartupCommandsOnOpen = false
        try store.projectStore.upsert(edited)
        store.resolveStartupTrust(requestID: original.id, choice: .run(rememberApproval: true))
        await awaitTaskBounded(store.projectOpenTask)

        let session = try #require(try results.first?.get().session)
        #expect(window.pendingStartupTrusts.isEmpty)
        reportOwnFolder(session.tree.allPanes[0].tabs[0])
        #expect(await drainMainQueue())
        #expect(fixture.sinks.isEmpty)
    }

    @Test func answeringTheSameRequestTwiceCompletesOnce() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project()
        try store.projectStore.upsert(project)
        var results: [Result<AppStateStore.ProjectOpenResult, Error>] = []
        store.requestOpenProject(id: project.id, completion: { results.append($0) })
        await awaitTaskBounded(store.projectOpenTask)
        let window = try #require(store.defaultTargetWindow())
        let request = try #require(window.pendingStartupTrusts.first)

        store.resolveStartupTrust(requestID: request.id, choice: .run(rememberApproval: false))
        await awaitTaskBounded(store.projectOpenTask)
        let sessionsAfterFirst = store.windows.flatMap(\.sessions).count
        store.resolveStartupTrust(requestID: request.id, choice: .run(rememberApproval: false))
        await awaitTaskBounded(store.projectOpenTask)
        store.cancelStartupTrust(requestID: request.id)

        #expect(results.count == 1)
        #expect(store.windows.flatMap(\.sessions).count == sessionsAfterFirst)
    }

    @Test func armedCommandsComeFromTheTabsOwnCommand() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        var project = fixture.project(tabs: [
            ProjectTab(title: "build", workingDirectory: ".", startupCommand: "./build.sh"),
            ProjectTab(title: "plain", workingDirectory: "."),
            ProjectTab(title: "tail", workingDirectory: "src", startupCommand: "tail -f log"),
        ])
        project.approvedCommandsHash = project.startupCommandsHash
        try store.projectStore.upsert(project)

        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)

        let session = try #require(try result?.get().session)
        let tabs = session.tree.allPanes[0].tabs
        #expect(tabs.map(\.projectStartupCommand) == ["./build.sh", nil, "tail -f log"])
        reportOwnFolder(tabs[2])
        #expect(await fixture.sinks.sink(for: tabs[2].id).waitForEvents(2))
        #expect(fixture.sinks.sink(for: tabs[2].id).events == ["paste:tail -f log", "return"])
    }
}

@MainActor
private func attach(_ tab: TabRuntime) {
    tab.terminalDelegate.surfaceDidAttach()
}

/// Advances `clock` past the readiness deadline and returns once the
/// deadline Task has finished running, reporting whether the bounded wait
/// completed.
@MainActor
private func passDeadline(of tab: TabRuntime, on clock: TestClock) async -> Bool {
    let task = tab.terminalDelegate.readinessDeadlineTask
    await clock.advance(by: StartupCommandReadiness.deadline)
    return await awaitBounded { await task?.value }
}

@MainActor
struct ProjectStartupReadinessTests {
    @Test func reportBeforeTheDeadlineDeliversOnceAndLeavesNothingScheduled() async {
        let clock = TestClock()
        let tab = TabRuntime()
        let sink = RecordingSink()
        let delivery = tab.armStartupCommand("./build.sh", sink: sink, clock: clock)
        attach(tab)
        #expect(await clock.waitForSleepers(1))

        report("/work", on: tab)
        #expect(clock.pendingCount == 0)
        #expect(await finished(delivery))
        #expect(sink.events == ["paste:./build.sh", "return"])
        #expect(tab.startupCommandWaiting == nil)

        report("/work/src", on: tab)
        #expect(await drainMainQueue())
        #expect(sink.events == ["paste:./build.sh", "return"])
    }

    @Test func deadlineWithoutAReportTypesNothingAndEntersTheWaitingState() async {
        let clock = TestClock()
        let tab = TabRuntime()
        let sink = RecordingSink()
        let delivery = tab.armStartupCommand("cd src\nmake", sink: sink, clock: clock)
        attach(tab)
        #expect(await clock.waitForSleepers(1))
        #expect(tab.startupCommandWaiting == nil)

        #expect(await passDeadline(of: tab, on: clock))

        #expect(tab.startupCommandWaiting == StartupCommandWaiting(command: "cd src\nmake"))
        #expect(sink.events.isEmpty)
        #expect(!delivery.isFinished)
        #expect(clock.pendingCount == 0)
    }

    @Test func lateReportDeliversOnceAndClearsTheWaitingState() async {
        let clock = TestClock()
        let tab = TabRuntime()
        let sink = RecordingSink()
        let delivery = tab.armStartupCommand("claude", sink: sink, clock: clock)
        attach(tab)
        #expect(await clock.waitForSleepers(1))
        #expect(await passDeadline(of: tab, on: clock))
        #expect(tab.startupCommandWaiting != nil)

        report("/work", on: tab)
        #expect(tab.startupCommandWaiting == nil)
        #expect(await finished(delivery))
        #expect(sink.events == ["paste:claude", "return"])

        report("/work/src", on: tab)
        #expect(await drainMainQueue())
        #expect(sink.events == ["paste:claude", "return"])
    }

    @Test func runNowDeliversOnceAndALaterReportDeliversNothing() async throws {
        let clock = TestClock()
        let tab = TabRuntime()
        let sink = RecordingSink()
        let delivery = tab.armStartupCommand("claude", sink: sink, clock: clock)
        attach(tab)
        #expect(await clock.waitForSleepers(1))
        #expect(await passDeadline(of: tab, on: clock))

        tab.runWaitingStartupCommand()
        #expect(tab.startupCommandWaiting == nil)
        #expect(await finished(delivery))
        #expect(sink.events == ["paste:claude", "return"])

        report("/work", on: tab)
        tab.runWaitingStartupCommand()
        #expect(await drainMainQueue())
        #expect(sink.events == ["paste:claude", "return"])
    }

    @Test func dismissTypesNothingClearsTheStateAndALaterReportDeliversNothing() async {
        let clock = TestClock()
        let tab = TabRuntime()
        let sink = RecordingSink()
        tab.armStartupCommand("claude", sink: sink, clock: clock)
        attach(tab)
        #expect(await clock.waitForSleepers(1))
        #expect(await passDeadline(of: tab, on: clock))

        tab.dismissWaitingStartupCommand()
        #expect(tab.startupCommandWaiting == nil)

        report("/work", on: tab)
        tab.runWaitingStartupCommand()
        #expect(await drainMainQueue())
        #expect(sink.events.isEmpty)
        #expect(clock.pendingCount == 0)
    }

    @Test func shellClosingBeforeAnyReportDisarmsWithoutAWaitingState() async {
        let clock = TestClock()
        let tab = TabRuntime()
        let sink = RecordingSink()
        tab.armStartupCommand("claude", sink: sink, clock: clock)
        attach(tab)
        #expect(await clock.waitForSleepers(1))

        tab.terminalDelegate.terminalDidClose(processAlive: false)

        #expect(clock.pendingCount == 0)
        #expect(tab.startupCommandWaiting == nil)
        report("/work", on: tab)
        #expect(await drainMainQueue())
        #expect(sink.events.isEmpty)
    }

    @Test func shellClosingWhileWaitingClearsTheState() async {
        let clock = TestClock()
        let tab = TabRuntime()
        let sink = RecordingSink()
        tab.armStartupCommand("claude", sink: sink, clock: clock)
        attach(tab)
        #expect(await clock.waitForSleepers(1))
        #expect(await passDeadline(of: tab, on: clock))
        #expect(tab.startupCommandWaiting != nil)

        tab.terminalDelegate.terminalDidClose(processAlive: false)

        #expect(tab.startupCommandWaiting == nil)
        #expect(sink.events.isEmpty)
    }

    @Test func awaitingADismissedOrClosedDeliveryReturns() async {
        let clock = TestClock()
        let dismissedTab = TabRuntime()
        let dismissedSink = RecordingSink()
        let dismissed = dismissedTab.armStartupCommand("a", sink: dismissedSink, clock: clock)
        attach(dismissedTab)
        #expect(await clock.waitForSleepers(1))
        #expect(await passDeadline(of: dismissedTab, on: clock))
        dismissedTab.dismissWaitingStartupCommand()
        #expect(await finished(dismissed))

        let closedTab = TabRuntime()
        let closed = closedTab.armStartupCommand("b", sink: RecordingSink(), clock: clock)
        closedTab.terminalDelegate.terminalDidClose(processAlive: false)
        #expect(await finished(closed))
        #expect(dismissedSink.events.isEmpty)
    }

    @Test func tabTeardownCancelsTheDeadline() async {
        let clock = TestClock()
        var tab: TabRuntime? = TabRuntime()
        tab?.armStartupCommand("a", sink: RecordingSink(), clock: clock)
        tab.map(attach)
        #expect(await clock.waitForSleepers(1))
        tab = nil
        #expect(clock.pendingCount == 0)
    }

    @Test func rearmingReplacesTheRunningDeadlineAndAbandonsTheOldDelivery() async {
        let clock = TestClock()
        let tab = TabRuntime()
        let firstSink = RecordingSink()
        let secondSink = RecordingSink()
        let first = tab.armStartupCommand("first", sink: firstSink, clock: clock)
        attach(tab)
        #expect(await clock.waitForSleepers(1))

        let second = tab.armStartupCommand("second", sink: secondSink, clock: clock)
        #expect(await finished(first))
        #expect(await clock.waitForSleepers(1))
        #expect(clock.pendingCount == 1)

        #expect(await passDeadline(of: tab, on: clock))
        #expect(tab.startupCommandWaiting == StartupCommandWaiting(command: "second"))
        report("/work", on: tab)
        #expect(await finished(second))
        #expect(firstSink.events.isEmpty)
        #expect(secondSink.events == ["paste:second", "return"])
    }

    @Test func deadlineStartsAtSurfaceAttachNotAtArming() async {
        let clock = TestClock()
        let tab = TabRuntime()
        let sink = RecordingSink()
        tab.armStartupCommand("claude", sink: sink, clock: clock)
        #expect(clock.pendingCount == 0)

        #expect(await clock.advance(by: StartupCommandReadiness.deadline * 3) == 0)
        #expect(tab.startupCommandWaiting == nil)

        attach(tab)
        #expect(await clock.waitForSleepers(1))
        #expect(tab.startupCommandWaiting == nil)
        #expect(await passDeadline(of: tab, on: clock))
        #expect(tab.startupCommandWaiting != nil)
    }

    @Test func armingAfterTheSurfaceAttachedStartsTheDeadline() async {
        let clock = TestClock()
        let tab = TabRuntime()
        attach(tab)
        tab.armStartupCommand("claude", sink: RecordingSink(), clock: clock)
        #expect(await clock.waitForSleepers(1))
        #expect(await passDeadline(of: tab, on: clock))
        #expect(tab.startupCommandWaiting != nil)
    }

    @Test func attachingAgainDoesNotRestartARunningDeadline() async {
        let clock = TestClock()
        let tab = TabRuntime()
        tab.armStartupCommand("claude", sink: RecordingSink(), clock: clock)
        attach(tab)
        #expect(await clock.waitForSleepers(1))
        attach(tab)
        #expect(clock.pendingCount == 1)
    }

    @Test func aTabArmedWithNoCommandNeverSchedulesADeadline() async {
        let clock = TestClock()
        let tab = TabRuntime()
        let sink = RecordingSink()
        let delivery = tab.armStartupCommand("  \n\t", sink: sink, clock: clock)
        attach(tab)
        #expect(await finished(delivery))
        #expect(clock.pendingCount == 0)
        #expect(sink.events.isEmpty)
        #expect(tab.startupCommandWaiting == nil)
    }

    @Test func reportThatArrivedBeforeArmingNeverSchedulesADeadline() async {
        let clock = TestClock()
        let tab = TabRuntime()
        let sink = RecordingSink()
        report("/work", on: tab)
        attach(tab)
        let delivery = tab.armStartupCommand("claude", sink: sink, clock: clock)
        #expect(await finished(delivery))
        #expect(clock.pendingCount == 0)
        #expect(sink.events == ["paste:claude", "return"])
    }

    @Test func autoNamingStillReceivesEveryReportAcrossTheWaitingState() async {
        let clock = TestClock()
        let tab = TabRuntime()
        var reported: [String] = []
        tab.terminalDelegate.onWorkingDirectoryChange = { reported.append($0) }
        let delivery = tab.armStartupCommand("claude", sink: RecordingSink(), clock: clock)
        attach(tab)
        #expect(await clock.waitForSleepers(1))
        #expect(await passDeadline(of: tab, on: clock))
        report("/a", on: tab)
        report("/b", on: tab)
        #expect(await finished(delivery))
        #expect(reported == ["/a", "/b"])
    }
}

@MainActor
struct ProjectStartupReadinessOpenTests {
    @Test func openingWithCommandsSchedulesTheDeadlineOnTheStoresClock() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        var project = fixture.project()
        project.approvedCommandsHash = project.startupCommandsHash
        try store.projectStore.upsert(project)
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        let session = try #require(try result?.get().session)
        let tab = session.tree.allPanes[0].tabs[0]
        #expect(fixture.clock.pendingCount == 0)

        attach(tab)
        #expect(await fixture.clock.waitForSleepers(1))
        #expect(await passDeadline(of: tab, on: fixture.clock))

        #expect(tab.startupCommandWaiting == StartupCommandWaiting(command: "./build.sh"))
        #expect(fixture.sinks.isEmpty)
    }

    @Test func openingWithoutRunningCommandsNeverSchedulesADeadline() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project(runOnOpen: false)
        try store.projectStore.upsert(project)
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        let session = try #require(try result?.get().session)
        let tab = session.tree.allPanes[0].tabs[0]

        attach(tab)
        #expect(await drainMainQueue())
        #expect(fixture.clock.pendingCount == 0)
        #expect(tab.startupCommandWaiting == nil)
    }

    @Test func openWithoutRunningChoiceNeverSchedulesADeadline() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project()
        try store.projectStore.upsert(project)
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        let window = try #require(store.defaultTargetWindow())
        let request = try #require(window.pendingStartupTrusts.first)
        store.resolveStartupTrust(requestID: request.id, choice: .openWithoutRunning)
        await awaitTaskBounded(store.projectOpenTask)
        let session = try #require(try result?.get().session)
        let tab = session.tree.allPanes[0].tabs[0]

        attach(tab)
        #expect(await drainMainQueue())
        #expect(fixture.clock.pendingCount == 0)
        #expect(tab.startupCommandWaiting == nil)
    }
}

/// Open on Remote (#0930): the commands are checked against the Project as it
/// opens on the host, and an approval is remembered for that host.
@MainActor
struct ProjectStartupOneOffServerTests {
    private let server = ProjectRemote(serverKeyHash: "bb22", serverName: "rimu", rootPath: "~/work/Demo")

    @Test func oneOffServerHashesTheEffectiveProject() throws {
        let fixture = try Fixture()
        let project = fixture.project()
        let effective = project.opening(on: server)
        #expect(effective.startupCommandsHash != project.startupCommandsHash)
        var elsewhere = project.opening(on: server)
        elsewhere.remote?.serverKeyHash = "cc33"
        #expect(elsewhere.startupCommandsHash != effective.startupCommandsHash, "the server is part of the hash")
    }

    @Test func oneOffServerPromptsEvenWhenThisMacIsApproved() throws {
        let fixture = try Fixture()
        var project = fixture.project()
        project.approvedCommandsHash = project.startupCommandsHash
        #expect(ProjectStartupTrust.decide(project) == .runWithoutPrompt)
        #expect(ProjectStartupTrust.decide(project.opening(on: server)) == .prompt)
    }

    @Test func oneOffRunNeverStoresTheApproval() throws {
        let fixture = try Fixture()
        let effective = fixture.project().opening(on: server)
        #expect(ProjectStartupTrust.outcome(for: .run(rememberApproval: true), project: effective, canRemember: false)
            == ProjectStartupOutcome(runCommands: true, approval: nil))
        #expect(ProjectStartupTrust.outcome(for: .run(rememberApproval: true), project: effective)
            == ProjectStartupOutcome(runCommands: true, approval: .host(pin: "bb22", effective.startupCommandsHash)))
    }

    @Test func anApprovalForTheHostIsUsedThere() async throws {
        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.tearDown() }
        let store = f.store
        var project = f.project
        let hash = project.opening(on: f.remote).startupCommandsHash
        project.hosts["aa11"] = ProjectHostUse(approvedHash: hash)
        try store.projectStore.upsert(project)

        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, onServer: f.remote, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        #expect(store.windows.allSatisfy { $0.pendingStartupTrusts.isEmpty })
        let session = try #require(try result?.get().session)
        #expect(session.remoteOverride == f.remote)
        #expect(session.remoteHome?.server.pin == "aa11")
        #expect(session.startupCommandsHashRun == hash)
    }

    @Test func aHostsSheetNamesItAndCanRemember() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        var project = fixture.project()
        project.approvedCommandsHash = project.startupCommandsHash
        try store.projectStore.upsert(project)

        store.requestOpenProject(id: project.id, onServer: server, completion: { _ in })
        await awaitTaskBounded(store.projectOpenTask)
        let request = try #require(store.defaultTargetWindow()?.pendingStartupTrusts.first)
        #expect(request.serverName == "rimu")
        #expect(request.commandsHash == project.opening(on: server).startupCommandsHash)

        store.requestOpenProject(id: project.id, mode: .openNew, completion: { _ in })
        await awaitTaskBounded(store.projectOpenTask)
        #expect(store.defaultTargetWindow()?.pendingStartupTrusts.count == 1, "the plain open is approved and asks nothing")
    }

    @Test func resolvingAOneOffTrustLeavesApprovedHashUnchanged() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        var project = fixture.project()
        project.approvedCommandsHash = project.startupCommandsHash
        try store.projectStore.upsert(project)
        let approved = try #require(store.projectStore.project(id: project.id)?.approvedCommandsHash)

        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, onServer: server, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        let window = try #require(store.defaultTargetWindow())
        let request = try #require(window.pendingStartupTrusts.first)
        store.resolveStartupTrust(requestID: request.id, choice: .run(rememberApproval: true))
        await awaitTaskBounded(store.projectOpenTask)

        let session = try #require(try result?.get().session)
        #expect(store.projectStore.project(id: project.id)?.approvedCommandsHash == approved)
        #expect(session.startupCommandsHashRun == project.opening(on: server).startupCommandsHash)
        #expect(session.remoteOverride == nil, "the open landed on this Mac, so no one-off server is recorded")
    }
}

/// A startup command runs only in the folder it was approved for.
@MainActor
struct ProjectStartupFolderTests {
    enum Approval: CaseIterable { case remembered, answered }

    private static let command = ProjectTab(title: "web", workingDirectory: "web", startupCommand: "rm -rf dist")

    /// Opens `project` approved, or answers its sheet.
    private func open(_ project: Project, on remote: ProjectRemote? = nil, in store: AppStateStore, approval: Approval = .remembered) async throws -> [TabRuntime] {
        var project = project
        if approval == .remembered {
            if let remote {
                project.hosts[remote.serverKeyHash] = ProjectHostUse(approvedHash: project.opening(on: remote).startupCommandsHash)
            } else {
                project.approvedCommandsHash = project.startupCommandsHash
            }
        }
        try store.projectStore.upsert(project)
        return try await reopen(project, on: remote, in: store, approval: approval)
    }

    private func reopen(_ project: Project, on remote: ProjectRemote? = nil, in store: AppStateStore, approval: Approval = .remembered) async throws -> [TabRuntime] {
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, mode: .openNew, onServer: remote, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        let requests = store.windows.flatMap(\.pendingStartupTrusts)
        #expect(requests.count == (approval == .answered ? 1 : 0))
        if let request = requests.first {
            store.resolveStartupTrust(requestID: request.id, choice: .run(rememberApproval: true))
            await awaitTaskBounded(store.projectOpenTask)
        }
        return try #require(try result?.get().session).tree.allPanes.flatMap(\.tabs)
    }

    private func typed(in tab: TabRuntime, _ fixture: Fixture) -> [String] {
        fixture.sinks.sink(for: tab.id).events
    }

    @Test(arguments: Approval.allCases)
    func aCommandDoesNotRunWhenItsFolderIsMissing(approval: Approval) async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project(tabs: [Self.command])
        let tab = try #require(try await open(project, in: store, approval: approval).first)

        report(fixture.root.path, on: tab)
        #expect(await drainMainQueue())
        #expect(typed(in: tab, fixture).isEmpty)
        #expect(tab.workingDirectory == fixture.root.path)
        #expect(tab.startupCommandNotRun?.folder?.problem == .missing)
        #expect(store.projectStore.project(id: project.id)?.approvedCommandsHash == project.startupCommandsHash, "the approval is for the saved folder and stays")
    }

    @Test func aCommandDoesNotRunWhenItsFolderIsAFile() async throws {
        let fixture = try Fixture()
        try Data().write(to: fixture.root.appendingPathComponent("web"))
        let tab = try #require(try await open(fixture.project(tabs: [Self.command]), in: fixture.store()).first)

        report(fixture.root.path, on: tab)
        #expect(await drainMainQueue())
        #expect(typed(in: tab, fixture).isEmpty)
        #expect(tab.startupCommandNotRun?.folder?.problem == .notAFolder)
    }

    @Test(arguments: ["../other", "/usr"])
    func aFolderThatLeavesTheRootRunsNothing(folder: String) async throws {
        let fixture = try Fixture()
        try FileManager.default.createDirectory(
            at: fixture.root.deletingLastPathComponent().appendingPathComponent("other"), withIntermediateDirectories: true)
        let project = fixture.project(tabs: [ProjectTab(workingDirectory: folder, startupCommand: "rm -rf dist")])
        let tab = try #require(try await open(project, in: fixture.store()).first)

        report(fixture.root.path, on: tab)
        #expect(await drainMainQueue())
        #expect(typed(in: tab, fixture).isEmpty)
        #expect(tab.startupCommandNotRun?.folder?.problem == .outsideRoot)
    }

    @Test func aCommandDoesNotRunInTheServersOwnFolderOnThatMac() async throws {
        let f = try RemoteProjectFixture(
            localRootExists: true, startupCommand: "unused", remoteRootIsTheLocalRoot: true,
            panes: [.terminal(tabs: [Self.command, ProjectTab(workingDirectory: "repo", startupCommand: "make")])],
            localKeyHashes: { ["aa11"] })
        defer { f.tearDown() }
        await f.directory.refreshLocalServerKeys()
        let sinks = SinkBox()
        f.store.startupInputSinkFactory = { sinks.sink(for: $0.id) }
        let tabs = try await open(f.project, on: f.remote, in: f.store)
        try #require(tabs.count == 2)
        #expect(tabs.allSatisfy { !$0.isRemote })

        report(f.localRoot.path, on: tabs[0])
        report(f.localRoot.path + "/repo", on: tabs[1])
        #expect(await sinks.sink(for: tabs[1].id).waitForEvents(2))
        #expect(await drainMainQueue())
        #expect(sinks.sink(for: tabs[0].id).events.isEmpty)
        #expect(tabs[0].startupCommandNotRun?.folder?.problem == .missing)
    }

    /// Reports `path` as the first folder, and waits until the disk has said
    /// whether it is the Tab's.
    private func firstReport(_ path: String, on tab: TabRuntime) async {
        report(path, on: tab)
        await awaitTaskBounded(tab.terminalDelegate.startupFolderCheck)
        #expect(await drainMainQueue())
    }

    private func openInSrc(_ fixture: Fixture, in store: AppStateStore? = nil) async throws -> TabRuntime {
        let project = fixture.project(tabs: [ProjectTab(workingDirectory: "src", startupCommand: "rm -rf dist")])
        return try #require(try await open(project, in: store ?? fixture.store()).first)
    }

    /// `/` and the home folder are where a refused shell lands; the third is
    /// where a shell's own configuration may go from there.
    @Test(arguments: ["/", NSHomeDirectory(), "/work/last"], [false, true])
    func aShellThatCouldNotEnterItsFolderRunsNothing(reported: String, afterTheDeadline: Bool) async throws {
        let fixture = try Fixture()
        let tab = try await openInSrc(fixture)
        #expect(tab.startupCommandNotRun == nil)
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("src"))
        if afterTheDeadline {
            attach(tab)
            #expect(await fixture.clock.waitForSleepers(1))
            #expect(await passDeadline(of: tab, on: fixture.clock))
            #expect(tab.startupCommandWaiting != nil)
        }

        await firstReport(reported, on: tab)
        #expect(typed(in: tab, fixture).isEmpty)
        #expect(tab.startupCommandWaiting == nil)
        #expect(tab.startupCommandNotRun?.folder?.problem == .shellElsewhere(reported))
        #expect(tab.startupCommandNotRun?.command == "rm -rf dist")

        await firstReport(fixture.root.path + "/src", on: tab)
        #expect(typed(in: tab, fixture).isEmpty, "a later cd doesn't run it")
        #expect(tab.startupCommandNotRun != nil)
    }

    @Test func aShellThatChangedFolderItselfRunsNothing() async throws {
        let fixture = try Fixture()
        let tab = try await openInSrc(fixture)
        await firstReport(fixture.root.path, on: tab)
        #expect(typed(in: tab, fixture).isEmpty)
        #expect(tab.startupCommandNotRun?.folder?.problem == .shellElsewhere(fixture.root.path))
    }

    @Test func anotherSpellingOfTheFolderStillRunsItsCommand() async throws {
        let fixture = try Fixture()
        let src = fixture.root.appendingPathComponent("src")
        let link = fixture.root.deletingLastPathComponent().appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: src)
        let pointer = try #require(realpath(src.path, nil))
        defer { free(pointer) }
        let real = String(cString: pointer)
        #expect(real != src.path, "the fixture's folder has two spellings, /var and /private/var")
        let store = fixture.store()
        let project = fixture.project(tabs: [ProjectTab(workingDirectory: "src", startupCommand: "rm -rf dist")])
        _ = try await open(project, in: store)
        for spelling in [src.path + "/", link.path, real] {
            let tab = try #require(try await reopen(project, in: store).first)
            await firstReport(spelling, on: tab)
            #expect(typed(in: tab, fixture) == ["paste:rm -rf dist", "return"], "\(spelling)")
            #expect(tab.startupCommandNotRun == nil)
        }
    }

    @Test func theHomeFolderAsTheTabsOwnStillRunsItsCommand() async {
        let tab = TabRuntime(hostBridgeFactory: .disabled)
        let sink = RecordingSink()
        let home = NSHomeDirectory()
        tab.armStartupCommand("make", sink: sink, requirement: StartupFolderRequirement(folder: ProjectStartFolder(root: home, relative: ".", path: home)))
        await firstReport(home, on: tab)
        #expect(sink.events == ["paste:make", "return"])
    }

    /// `/link` leads to the fixture's `src`, on a disk that is held as a dead
    /// share would be.
    private struct HeldLink {
        let disk = HeldFolderDisk()
        let folders: LocalFolders
        let returned = AsyncMailbox<String>()

        init(_ fixture: Fixture) {
            let root = fixture.root.path
            disk.addFolder(root)
            disk.addFolder(root + "/src")
            disk.addLink("/link", to: root + "/src")
            disk.hold("/link")
            let reads = FolderReads(clock: fixture.clock)
            reads.onReturn = { [returned] in returned.put($0) }
            folders = LocalFolders(disk: disk.disk, reads: reads)
        }

        /// Reports `/link`, and returns once its look is held and the Tab's
        /// own folder has answered.
        func reportLink(on tab: TabRuntime, _ fixture: Fixture) async {
            while returned.buffered.count > 0 { _ = await returned.next() }
            report("/link", on: tab)
            #expect(await disk.started.next() == "/link")
            #expect(await returned.next() == fixture.root.path + "/src")
        }
    }

    @Test func nothingIsTypedUntilTheDiskAnswers() async throws {
        let fixture = try Fixture()
        let held = HeldLink(fixture)
        defer { held.disk.releaseAll() }
        let store = fixture.store(folders: held.folders)
        let tab = try await openInSrc(fixture, in: store)
        await held.reportLink(on: tab, fixture)
        #expect(!held.disk.touchedTheMainThread)
        #expect(await drainMainQueue())
        #expect(typed(in: tab, fixture).isEmpty)
        #expect(tab.startupCommandNotRun == nil)

        report("/link", on: tab)
        let check = tab.terminalDelegate.startupFolderCheck
        held.disk.releaseAll()
        await awaitTaskBounded(check)
        #expect(await drainMainQueue())
        #expect(typed(in: tab, fixture) == ["paste:rm -rf dist", "return"])
    }

    @Test func aDiskThatDoesNotAnswerRunsNothing() async throws {
        let fixture = try Fixture()
        let held = HeldLink(fixture)
        defer { held.disk.releaseAll() }
        let store = fixture.store(folders: held.folders)
        let tab = try await openInSrc(fixture, in: store)
        await held.reportLink(on: tab, fixture)
        let check = tab.terminalDelegate.startupFolderCheck
        // The caller, and the read's own limit.
        #expect(await fixture.clock.waitForSleepers(2))
        await fixture.clock.advance(by: LocalFolders.sameFolderWait)
        await awaitTaskBounded(check)
        #expect(await drainMainQueue())
        #expect(typed(in: tab, fixture).isEmpty)
        #expect(tab.startupCommandNotRun?.folder?.problem == .unconfirmed("/link"))
    }

    @Test func closingTheTabOrDismissDropsTheQuestion() async throws {
        let fixture = try Fixture()
        let held = HeldLink(fixture)
        defer { held.disk.releaseAll() }
        let tab = try await openInSrc(fixture, in: fixture.store(folders: held.folders))
        await held.reportLink(on: tab, fixture)
        let check = tab.terminalDelegate.startupFolderCheck
        tab.terminalDelegate.dismissStartupCommand()
        held.disk.releaseAll()
        await awaitTaskBounded(check)
        #expect(await drainMainQueue())
        #expect(typed(in: tab, fixture).isEmpty)
        #expect(tab.startupCommandNotRun == nil)
    }

    /// Not the root instead, and nothing typed anywhere (#1109, #1207).
    @Test func aFolderThatDoesNotAnswerOpensNothingAndTypesNothing() async throws {
        let fixture = try Fixture()
        let held = HeldFolders()
        let root = fixture.root.path
        held.disk.addFolder(root)
        held.disk.fail(root + "/web", with: ETIMEDOUT)
        let store = fixture.store(folders: held.folders)
        var project = fixture.project(tabs: [ProjectTab(workingDirectory: ".", startupCommand: "make"), Self.command])
        project.approvedCommandsHash = project.startupCommandsHash
        try store.projectStore.upsert(project)
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        store.requestOpenProject(id: project.id, mode: .openNew, completion: { result = $0 })
        await awaitTaskBounded(store.projectOpenTask)
        #expect(throws: ProjectOpenError.folderNotAnswering(root + "/web")) { _ = try #require(result).get() }
        #expect(store.openProjectIDs.isEmpty)
        #expect(await drainMainQueue())
        #expect(fixture.sinks.isEmpty)
    }

    @Test func aShellThatMovesOnDuringTheLookRunsNothing() async throws {
        let fixture = try Fixture()
        let held = HeldLink(fixture)
        defer { held.disk.releaseAll() }
        let store = fixture.store(folders: held.folders)
        let tab = try await openInSrc(fixture, in: store)
        await held.reportLink(on: tab, fixture)
        let check = tab.terminalDelegate.startupFolderCheck
        report("/elsewhere", on: tab)
        held.disk.releaseAll()
        await awaitTaskBounded(check)
        #expect(await drainMainQueue())
        #expect(typed(in: tab, fixture).isEmpty)
        #expect(tab.startupCommandNotRun?.folder?.problem == .shellElsewhere("/elsewhere"))
    }

    @Test func aReportThatCameBeforeTheCommandIsCheckedToo() async throws {
        let folder = ProjectStartFolder(root: "/work", relative: "src", path: "/work/src")
        for (reports, runs) in [(["/", "/work/src"], false), (["/work/src", "/"], false), (["/work/src"], true)] {
            let tab = TabRuntime(hostBridgeFactory: .disabled)
            let sink = RecordingSink()
            for path in reports { report(path, on: tab) }
            tab.armStartupCommand("make", sink: sink, requirement: StartupFolderRequirement(folder: folder))
            #expect(await drainMainQueue())
            #expect(sink.events == (runs ? ["paste:make", "return"] : []))
            #expect((tab.startupCommandNotRun == nil) == runs)
        }
    }

    @Test func theTabSaysWhyItsCommandDidNotRun() async throws {
        let fixture = try Fixture()
        let tab = try #require(try await open(fixture.project(tabs: [Self.command]), in: fixture.store()).first)
        let mark = StartupCommandNotRun(command: "rm -rf dist", reason: .folder(UnopenedProjectFolder(root: fixture.root.path, relative: "web", problem: .missing, openedAt: fixture.root.path)))
        #expect(tab.startupCommandNotRun == mark)
        report(fixture.root.path, on: tab)
        #expect(await drainMainQueue())
        #expect(tab.startupCommandNotRun == mark, "the first folder report doesn't clear it")

        func help(_ problem: UnopenedProjectFolder.Problem, _ relative: String = "web") -> String {
            StartupCommandNotRun(command: "x", reason: .folder(UnopenedProjectFolder(root: "/work/app", relative: relative, problem: problem))).help
        }
        #expect(help(.missing) == "Startup command not run \u{2014} this Tab\u{2019}s folder, web, doesn\u{2019}t exist")
        #expect(help(.notAFolder) == "Startup command not run \u{2014} this Tab\u{2019}s folder, web, isn\u{2019}t a folder")
        #expect(help(.noAnswer) == "Startup command not run \u{2014} this Tab\u{2019}s folder, web, didn\u{2019}t answer")
        #expect(help(.outsideRoot, "..") == "Startup command not run \u{2014} this Tab\u{2019}s folder, .., is outside the Project\u{2019}s folder")
        #expect(help(.shellElsewhere("/srv/x")) == "Startup command not run \u{2014} the shell wasn\u{2019}t in this Tab\u{2019}s folder, web, but in /srv/x")
        #expect(help(.shellElsewhere(NSHomeDirectory()), ".") == "Startup command not run \u{2014} the shell wasn\u{2019}t in this Tab\u{2019}s folder, app, but in ~")
        #expect(help(.unconfirmed("/srv/x")) == "Startup command not run \u{2014} Batty couldn\u{2019}t tell whether the shell was in this Tab\u{2019}s folder, web. It was in /srv/x")
        #expect(help(.missing, "we\u{200B}b").contains("we\\u{200B}b"))
    }

    @Test func theMarkSaysWhy() {
        let tab = TabRuntime(hostBridgeFactory: .disabled)
        tab.startupCommandDidNotRun("make\n", reason: .uncertainTerminal)
        #expect(tab.startupCommandNotRun == StartupCommandNotRun(command: "make", reason: .uncertainTerminal))
        #expect(tab.startupCommandNotRun?.folder == nil)
        #expect(tab.startupCommandNotRun?.help == "Startup command not run \u{2014} Batty couldn\u{2019}t tell whether this terminal is new. Check it, then run the command yourself.")
    }

    @Test func dismissRemovesTheMark() async throws {
        let fixture = try Fixture()
        let tab = try #require(try await open(fixture.project(tabs: [Self.command]), in: fixture.store()).first)
        #expect(tab.startupCommandNotRun != nil)
        tab.dismissStartupCommandNotRun()
        #expect(tab.startupCommandNotRun == nil)
        report(fixture.root.path, on: tab)
        #expect(await drainMainQueue())
        #expect(typed(in: tab, fixture).isEmpty)
    }

    @Test func theOtherTabsStillRunTheirs() async throws {
        let fixture = try Fixture()
        let tabs = try await open(fixture.project(tabs: [
            Self.command, ProjectTab(workingDirectory: "src", startupCommand: "make"), ProjectTab(workingDirectory: "gone"),
        ]), in: fixture.store())
        try #require(tabs.count == 3)
        report(fixture.root.path, on: tabs[0])
        report(fixture.root.path + "/src", on: tabs[1])
        report(fixture.root.path, on: tabs[2])
        #expect(await fixture.sinks.sink(for: tabs[1].id).waitForEvents(2))
        #expect(await drainMainQueue())
        #expect(tabs.map { typed(in: $0, fixture) } == [[], ["paste:make", "return"], []])
        #expect(tabs.map { $0.startupCommandNotRun == nil } == [false, true, true], "a Tab without a command has nothing to say")
    }

    @Test func aTabSavedInTheRootStillRunsItsCommand() async throws {
        let fixture = try Fixture()
        let tab = try #require(try await open(fixture.project(), in: fixture.store()).first)
        report(fixture.root.path, on: tab)
        #expect(await fixture.sinks.sink(for: tab.id).waitForEvents(2))
        #expect(tab.startupCommandNotRun == nil)
    }

    @Test func aProjectWhoseRootIsSlashStillRunsItsCommand() async throws {
        let fixture = try Fixture()
        var project = fixture.project()
        project.rootPath = "/"
        let tab = try #require(try await open(project, in: fixture.store()).first)
        report("/", on: tab)
        #expect(await fixture.sinks.sink(for: tab.id).waitForEvents(2))
        #expect(tab.startupCommandNotRun == nil)
    }

    @Test func theCommandRunsAgainOnceTheFolderIsBack() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project(tabs: [Self.command])
        let marked = try await open(project, in: store).first
        #expect(marked?.startupCommandNotRun != nil)

        let web = fixture.root.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        let tab = try #require(try await reopen(project, in: store).first)
        report(web.path, on: tab)
        #expect(await fixture.sinks.sink(for: tab.id).waitForEvents(2))
        #expect(typed(in: tab, fixture) == ["paste:rm -rf dist", "return"])
        #expect(tab.startupCommandNotRun == nil)
    }

    @Test func updateKeepsACommandThatDidNotRun() async throws {
        let fixture = try Fixture()
        let store = fixture.store()
        let project = fixture.project(tabs: [Self.command])
        let tab = try #require(try await open(project, in: store).first)
        #expect(tab.startupCommandNotRun != nil)
        let session = try #require(store.windows.flatMap(\.sessions).first { $0.projectID == project.id })
        let captured = SessionProjectCapture.capture(session: session)
        #expect(captured.layout.panes.first?.tabs.map(\.startupCommand) == ["rm -rf dist"])
    }
}
