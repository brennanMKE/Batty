// RemoteFileDropTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Files of this Mac dropped or pasted into a remote Tab (#1055).
@MainActor
struct RemoteFileDropTests {
    private static let server = RemoteServerRef(pin: "aa11bb22", name: "gordon")
    private static let home = NSHomeDirectory()

    /// A drag over the middle of the terminal, on a pasteboard of its own.
    private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard = NSPasteboard(name: .init("batty-test-\(UUID().uuidString)"))

        init(files: [String] = [], promises: Int = 0, promisedText: String? = nil, source: Any? = nil) {
            draggingSource = source
            draggingPasteboard.clearContents()
            let fileItems = files.map { path in
                let item = NSPasteboardItem()
                item.setString(URL(filePath: path, directoryHint: .notDirectory).absoluteString, forType: .fileURL)
                return item
            }
            let promiseItems = (0..<promises).map { _ in
                let item = NSPasteboardItem()
                item.setString("public.png", forType: TerminalHostView.promiseTypes[0])
                if let promisedText { item.setString(promisedText, forType: .string) }
                return item
            }
            draggingPasteboard.writeObjects(fileItems + promiseItems)
        }

        isolated deinit { draggingPasteboard.releaseGlobally() }

        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .copy }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        let draggingSource: Any?
        var draggingSequenceNumber: Int { 1 }
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(
            options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any],
            using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
    }

    @MainActor
    private final class Fixture {
        let testDefaults = TestDefaults()
        let store: AppStateStore
        let data = FakeRemoteData()
        let clock = TestClock()
        let clipboard = FakeClipboard()
        let tab: TabRuntime
        let host: TerminalHostView
        private(set) var sent: [String] = []

        /// The Tab under the pointer: on a server, or on this Mac.
        init(remote: Bool = true, connection: RemoteConnectionState = .live(.controller), folder: String? = nil, ownServer: Bool = false) async throws {
            let defaults = testDefaults.defaults
            defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            defaults.set(PasteStrictness.never.rawValue, forKey: SettingsPreference.pasteStrictnessKey)
            store = AppStateStore(preferences: defaults, featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true), remoteViewData: data)
            store.isBattyActiveProvider = { false }
            let own: Set<String> = ownServer ? [RemoteFileDropTests.server.pin] : []
            store.remoteServerDirectory = RemoteServerDirectory(
                calls: FakeGatewayCalls(), awaitConnected: { .unavailable("test") }, gateOn: { true }, localHostName: "x",
                defaults: defaults, clock: TestClock(), localKeyHashes: { own })
            await store.remoteServerDirectory.refreshLocalServerKeys()
            store.remoteServerHomes = RemoteServerHomes(data: data, clock: TestClock())
            data.onSubscribe = { $0.holdsRequests = true }
            let pane = store.sessions[0].tree.allPanes[0]
            if remote {
                let spec = RemoteTabSpec(server: RemoteFileDropTests.server, request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: clock)
                tab = try #require(store.openRemoteTerminal(spec, inPaneID: pane.id))
                tab.remote?.announceNotice = { _ in }
                tab.remote?.announceReadOnly = {}
                var snapshot = RemoteTerminalSnapshot(terminalID: "t1", connection: connection)
                snapshot.metadata = folder.map { TerminalMetadata(workingDirectory: $0) }
                tab.remote?.apply(snapshot)
            } else {
                tab = try #require(pane.activeTab)
            }
            let windowID = store.windows[0].id
            host = TerminalHostStore.shared.hostView(forWindowID: windowID)
            let store = store
            host.appStore = { store }
            let view = try #require(TerminalHostStore.shared.terminalView(for: tab, windowID: windowID))
            view.frame = CGRect(x: -500, y: -500, width: 1000, height: 1000)
            view.isHidden = false
            store.pasteRequests = PasteRequests(clipboard: clipboard, clock: TestClock())
            store.pasteRequests.announce = { _ in }
            store.pasteRequests.sendText = { [weak self] _, text in self?.sent.append(text) }
        }

        var notice: String? { tab.remote?.notice }

        /// The whole drag; whether the drop was taken.
        func drop(_ drag: Drag) -> Bool {
            guard host.draggingEntered(drag) != [], host.prepareForDragOperation(drag) else { return false }
            return host.performDragOperation(drag)
        }

        func paste(_ files: [String]) async {
            let task = PasteDispatcher.handlePasteRequest(store: store)
            clipboard.deliver(content: .files(files.map { URL(filePath: $0, directoryHint: .notDirectory) }, name: "name"))
            await awaitTaskBounded(task)
        }

        func answerHome(_ home: String) async throws {
            let subscription = try #require(data.subscriptions.last)
            subscription.send(.opened(DataOpened(service: "files", version: 1)))
            let answer = store.remoteServerHomes.answerForTesting(pin: RemoteFileDropTests.server.pin)
            try #require(await subscription.waitForHeldRequests(1))
            subscription.answerHeld(at: 0, with: .success(try RemoteServerHomesFixtures.answer(home: home)))
            await awaitTaskBounded(answer)
        }

        func tearDown() {
            TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id)
            tab.remoteBridge?.close()
            testDefaults.tearDown()
        }
    }

    private static let notice = "This file is only on this Mac. Save it in a folder that syncs with gordon, then drop or paste it from there."

    @Test func theServersAnswerIsUsed() async throws {
        let f = try await Fixture(folder: "/Users/guess/x")
        defer { f.tearDown() }
        let drag = Drag(files: ["\(Self.home)/Desktop/a b.png", "/opt/c"])
        #expect(f.host.draggingEntered(drag) == .copy)
        #expect(f.tab.isDragHovering)
        #expect(f.host.draggingUpdated(drag) == .copy)
        #expect(f.data.subscribes.count == 1)
        try await f.answerHome("/home/other")
        #expect(f.drop(drag))
        #expect(f.sent == ["'/home/other/Desktop/a b.png' '/opt/c' "])
        #expect(!f.tab.isDragHovering)
        #expect(f.notice == nil)
        #expect(f.data.subscribes.count == 1)
    }

    @Test func aDropNeverWaitsForTheHome() async throws {
        let f = try await Fixture(folder: "/srv/app")
        defer { f.tearDown() }
        #expect(f.drop(Drag(files: ["\(Self.home)/Desktop/a.png"])))
        #expect(f.sent == ["~/'Desktop/a.png' "])
    }

    @Test func theFolderGuessIsUsedMeanwhileAndALateHomeChangesNothingInserted() async throws {
        let f = try await Fixture(folder: "/home/guess/app")
        defer { f.tearDown() }
        #expect(f.drop(Drag(files: ["\(Self.home)/a"])))
        try await f.answerHome("/home/other")
        #expect(f.sent == ["'/home/guess/a' "])
        #expect(f.drop(Drag(files: ["\(Self.home)/a"])))
        #expect(f.sent.last == "'/home/other/a' ")
    }

    @Test func theProjectsFolderCountsOnlyOnItsServer() async throws {
        let f = try await Fixture(folder: "/home/other")
        defer { f.tearDown() }
        let file = Drag(files: ["\(Self.home)/app/a"])
        f.store.sessions[0].remoteHome = SessionRemoteHome(server: Self.server, folder: "/srv/app", localRoot: "\(Self.home)/app")
        #expect(f.drop(file))
        f.store.sessions[0].remoteHome = SessionRemoteHome(server: RemoteServerRef(pin: "cc33", name: "joe"), folder: "/srv/app", localRoot: "\(Self.home)/app")
        #expect(f.drop(file))
        f.store.sessions[0].remoteHome = SessionRemoteHome(server: Self.server, folder: "/srv/app", localRoot: nil)
        #expect(f.drop(file))
        #expect(f.sent == ["'/srv/app/a' ", "'/home/other/app/a' ", "'/home/other/app/a' "])
    }

    @Test func aServerThatIsThisMacKeepsThePath() async throws {
        let f = try await Fixture(folder: "/Users/other", ownServer: true)
        defer { f.tearDown() }
        #expect(f.drop(Drag(files: ["\(Self.home)/a", "/tmp/b"])))
        #expect(f.sent == ["'\(Self.home)/a' '/tmp/b' "])
        #expect(!f.drop(Drag(promises: 1)))
        #expect(f.notice == nil)
        #expect(f.data.subscribes.isEmpty)
    }

    @Test func aTemporaryFileShowsTheNoticeForTenSeconds() async throws {
        let f = try await Fixture()
        defer { f.tearDown() }
        #expect(!f.drop(Drag(files: ["\(Self.home)/a", "/private/tmp/b"])))
        #expect(f.sent.isEmpty)
        #expect(f.notice == Self.notice)
        try #require(await f.clock.waitForSleepers(1))
        let hide = f.tab.remote?.noticeTask
        await f.clock.advance(by: .seconds(10))
        await awaitTaskBounded(hide)
        #expect(f.notice == nil)
    }

    @Test func aPromiseOnARemoteTabShowsTheNotice() async throws {
        let f = try await Fixture()
        defer { f.tearDown() }
        let drag = Drag(promises: 1)
        #expect(f.host.registeredDraggedTypes.contains(TerminalHostView.promiseTypes[0]))
        #expect(f.host.draggingEntered(drag) == .copy)
        #expect(f.tab.isDragHovering)
        #expect(!f.drop(drag))
        #expect(!f.tab.isDragHovering)
        #expect(f.sent.isEmpty)
        #expect(f.notice == Self.notice)
    }

    /// A Pane's handle dragged over a terminal, and text that comes with a promise.
    @Test func aPromiseFromBattyItselfOrWithTextIsRefused() async throws {
        let f = try await Fixture()
        defer { f.tearDown() }
        for drag in [Drag(promises: 1, source: NSObject()), Drag(promises: 1, promisedText: "ls")] {
            #expect(f.host.draggingEntered(drag) == [])
            #expect(!f.tab.isDragHovering)
            #expect(!f.host.prepareForDragOperation(drag))
            #expect(!f.host.performDragOperation(drag))
        }
        #expect(f.notice == nil)
        #expect(f.sent.isEmpty)
    }

    @Test func aPromiseBesideAFileInsertsNothing() async throws {
        let f = try await Fixture()
        defer { f.tearDown() }
        #expect(!f.drop(Drag(files: ["\(Self.home)/a"], promises: 1)))
        #expect(f.sent.isEmpty)
        #expect(f.notice == Self.notice)
    }

    @Test func aPromiseOnALocalTabIsRefused() async throws {
        let f = try await Fixture(remote: false)
        defer { f.tearDown() }
        let drag = Drag(promises: 1)
        #expect(f.host.draggingEntered(drag) == [])
        #expect(f.host.draggingUpdated(drag) == [])
        #expect(!f.tab.isDragHovering)
        #expect(!f.host.prepareForDragOperation(drag))
        #expect(!f.host.performDragOperation(drag))
        #expect(f.sent.isEmpty)
    }

    @Test func textIsRefused() async throws {
        let f = try await Fixture()
        defer { f.tearDown() }
        let drag = Drag()
        drag.draggingPasteboard.setString("ls", forType: .string)
        #expect(f.host.draggingEntered(drag) == [])
        #expect(!f.host.performDragOperation(drag))
        #expect(!f.tab.isDragHovering)
        #expect(f.notice == nil)
    }

    @Test func aWatchingTabGetsTheReadOnlyCue() async throws {
        let f = try await Fixture(connection: .live(.observer))
        defer { f.tearDown() }
        #expect(!f.drop(Drag(files: ["/tmp/a"])))
        #expect(f.tab.remote?.glyphPulse == 1)
        #expect(f.notice == nil)
        #expect(f.sent.isEmpty)
    }

    @Test func aLocalTabStillGetsThisMacsPath() async throws {
        let f = try await Fixture(remote: false)
        defer { f.tearDown() }
        #expect(f.drop(Drag(files: ["\(Self.home)/a b", "/tmp/c"], promises: 1)))
        await f.paste(["\(Self.home)/a b", "/tmp/c"])
        #expect(f.sent == Array(repeating: "'\(Self.home)/a b' '/tmp/c' ", count: 2))
        #expect(f.data.subscribes.isEmpty)
    }

    @Test func aPasteFollowsTheSameRules() async throws {
        let f = try await Fixture(folder: "/home/guess")
        defer { f.tearDown() }
        await f.paste(["\(Self.home)/q3 plan.pdf"])
        #expect(f.sent == ["'/home/guess/q3 plan.pdf' "])
        try await f.answerHome("/home/other")
        f.clipboard.copy()
        await f.paste(["\(Self.home)/q3 plan.pdf"])
        #expect(f.sent.last == "'/home/other/q3 plan.pdf' ")
        f.clipboard.copy()
        await f.paste(["/tmp/a"])
        #expect(f.sent.count == 2)
        #expect(f.notice == Self.notice)
    }

    /// Without the path, a Return typed behind it would run another command.
    @Test func aRefusedPasteThrowsHeldKeysAway() async throws {
        let f = try await Fixture()
        defer { f.tearDown() }
        let id = f.tab.id
        f.store.pasteRequests.keyTarget = { _ in .init(tabID: id, isComposing: false) }
        var replayed = 0
        f.store.pasteRequests.replay = { _, _ in replayed += 1 }
        let task = PasteDispatcher.handlePasteRequest(store: f.store)
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        #expect(f.store.pasteRequests.hold(key))
        f.clipboard.deliver(content: .files([URL(filePath: "/tmp/a", directoryHint: .notDirectory)], name: "a"))
        await awaitTaskBounded(task)
        #expect(replayed == 0)
        #expect(f.sent.isEmpty)
        #expect(f.tab.clipboardNotice?.text == PasteRequests.keysIgnored)
        #expect(f.notice == Self.notice)
    }

    @Test func unpairingForgetsTheHome() async throws {
        let f = try await Fixture()
        defer { f.tearDown() }
        f.store.startRemoteTerminalRegistry()
        defer { f.store.remoteTerminalRegistry.stop() }
        f.store.prepareServerHome(for: f.tab)
        try await f.answerHome("/home/other")
        #expect(f.store.remoteServerHomes.home(pin: Self.server.pin) == "/home/other")
        f.store.remoteServerDirectory.replace(with: [])
        #expect(f.store.remoteServerHomes.home(pin: Self.server.pin) == nil)
    }
}
