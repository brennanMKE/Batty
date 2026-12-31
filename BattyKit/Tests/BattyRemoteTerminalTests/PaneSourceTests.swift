// PaneSourceTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import Observation
import Testing

private nonisolated final class Counter: @unchecked Sendable {
    var count = 0
}

@MainActor
struct PaneSourceTests {
    private let server = RemoteDataFixtures.server

    @Test func defaultPaneIsLocalWithTheLocalSource() throws {
        let pane = PaneRuntime(kind: .systemMetrics, isSessionSelected: false)
        defer { pane.content?.tearDown() }
        #expect(pane.source == .thisMac)
        #expect(pane.source.server == nil)
        let content = try #require(pane.content as? SystemMetricsPaneContent)
        #expect(content.server == nil)
        #expect(content.remoteStatus == nil)
    }

    @Test func thisMacSourceBuildsTheLocalContent() throws {
        let content = try #require(PaneRuntime.makeContent(for: .systemMetrics, source: .thisMac) as? SystemMetricsPaneContent)
        #expect(content.server == nil)
    }

    @Test func serverSourceBuildsRemoteSystemMetrics() throws {
        let data = FakeRemoteData()
        let source = PaneSource.server(server)
        let pane = PaneRuntime(kind: .systemMetrics, source: source, isSessionSelected: true) { kind in
            guard kind == .systemMetrics else { return PaneRuntime.makeContent(for: kind, source: source) }
            return SystemMetricsPaneContent(server: self.server, data: data)
        }
        defer { pane.content?.tearDown() }
        #expect(pane.source.server == server)
        let content = try #require(pane.content as? SystemMetricsPaneContent)
        #expect(content.server == server)
        #expect(content.remoteStatus == .connecting)
        #expect(data.subscribes.count == 2)
        let built = try #require(PaneRuntime.makeContent(for: .systemMetrics, source: source) as? SystemMetricsPaneContent)
        #expect(built.server == server)
    }

    @Test func serverSourceBuildsRemoteGitStatus() throws {
        let content = try #require(PaneRuntime.makeContent(for: .gitStatus, source: .server(server)) as? GitStatusPaneContent)
        #expect(content.server == server)
        #expect(content.directoryPath == "~")
        #expect(content.source is RemoteGitStatusSource)
    }

    @Test func serverSourceProcessStatusIsRemoteWithNoTarget() throws {
        let content = try #require(PaneRuntime.makeContent(for: .processStatus, source: .server(server)) as? ProcessStatusPaneContent)
        defer { content.tearDown() }
        #expect(content.server == server)
        #expect(content.target == nil)
        #expect(content.hasNoSelection)
        #expect(content.snapshot == nil)
    }

    // MARK: - Read from (#0874)

    private func localMetrics(_ recorder: ContentFactoryRecorder, isHidden: Bool = false) -> PaneRuntime {
        PaneRuntime(isHidden: isHidden, kind: .systemMetrics, isSessionSelected: true) { recorder.make($0, .thisMac) }
    }

    @Test func readFromRebuildsTheContentWithTheNewSource() throws {
        let recorder = ContentFactoryRecorder()
        let pane = localMetrics(recorder)
        defer { pane.content?.tearDown() }
        let id = pane.id
        let old = try #require(pane.content as? SourceRecordingContent)
        #expect(old.lifecyclePhase == .active)

        #expect(pane.readFrom(.server(server), contentFactory: recorder.make))

        #expect(old.lifecyclePhase == .tornDown)
        let new = try #require(pane.content as? SourceRecordingContent)
        #expect(new !== old)
        #expect(new.kind == .systemMetrics)
        #expect(new.source == .server(server))
        #expect(new.lifecyclePhase == .active)
        #expect(pane.source == .server(server))
        #expect(pane.id == id)
    }

    @Test func readFromAHiddenPaneSetsUpSuspended() throws {
        let recorder = ContentFactoryRecorder()
        let pane = localMetrics(recorder, isHidden: true)
        defer { pane.content?.tearDown() }
        #expect(pane.content?.lifecyclePhase == .suspended)

        #expect(pane.readFrom(.server(server), contentFactory: recorder.make))

        #expect(pane.content?.lifecyclePhase == .suspended)
    }

    @Test func readFromTheSameSourceDoesNothing() {
        let recorder = ContentFactoryRecorder()
        let pane = localMetrics(recorder)
        defer { pane.content?.tearDown() }
        let before = pane.content

        #expect(!pane.readFrom(.thisMac, contentFactory: recorder.make))

        #expect(pane.content === before)
        #expect(before?.lifecyclePhase == .active)
        #expect(recorder.built.count == 1)
    }

    @Test(arguments: [PaneContentKind.gitStatus, .lmStudioDashboard])
    func readFromIsRefusedForKindsThatCannotSwitch(kind: PaneContentKind) {
        let recorder = ContentFactoryRecorder()
        let pane = PaneRuntime(kind: kind, isSessionSelected: true) { recorder.make($0, .thisMac) }
        defer { pane.content?.tearDown() }
        let before = pane.content

        #expect(!pane.readFrom(.server(server), contentFactory: recorder.make))

        #expect(pane.source == .thisMac)
        #expect(pane.content === before)
        #expect(before?.lifecyclePhase == .active)
    }

    // MARK: - Read from a Process Status (#0899)

    private func localProcessStatus(_ target: ProcessStatusPaneContent.Target?) -> PaneRuntime {
        PaneRuntime(kind: .processStatus, isSessionSelected: false) { _ in
            ProcessStatusPaneContent(target: target, tabLookup: { _ in nil })
        }
    }

    private func expectProcessStatusSwitches(_ target: ProcessStatusPaneContent.Target) throws {
        let recorder = ContentFactoryRecorder()
        let pane = localProcessStatus(target)
        defer { pane.content?.tearDown() }
        let old = try #require(pane.content as? ProcessStatusPaneContent)

        #expect(pane.readFrom(.server(server), contentFactory: recorder.make))

        #expect(old.lifecyclePhase == .tornDown)
        #expect(pane.source == .server(server))
        #expect((pane.content as? SourceRecordingContent)?.source == .server(server))
    }

    @Test func readFromAProcessStatusFollowingATabSwitches() throws {
        try expectProcessStatusSwitches(.followingTab(UUID()))
    }

    @Test func readFromAProcessStatusFollowingANameSwitches() throws {
        try expectProcessStatusSwitches(.followingName("node"))
    }

    @Test func readFromAPinnedProcessStatusIsRefused() throws {
        let recorder = ContentFactoryRecorder()
        let pane = localProcessStatus(.pinned(42))
        defer { pane.content?.tearDown() }
        let old = try #require(pane.content as? ProcessStatusPaneContent)
        let phase = old.lifecyclePhase

        #expect(!pane.readFrom(.server(server), contentFactory: recorder.make))

        #expect(pane.source == .thisMac)
        #expect(pane.content === old)
        #expect(old.lifecyclePhase == phase)
        #expect(old.lifecyclePhase != .tornDown)
        #expect(recorder.built.isEmpty)
    }

    @Test func readFromBackToThisMacBuildsLocalContent() throws {
        let data = FakeRemoteData()
        let source = PaneSource.server(server)
        let pane = PaneRuntime(kind: .systemMetrics, source: source, isSessionSelected: false) { _ in
            SystemMetricsPaneContent(server: self.server, data: data)
        }
        defer { pane.content?.tearDown() }
        let remote = try #require(pane.content as? SystemMetricsPaneContent)

        #expect(pane.readFrom(.thisMac))

        #expect(remote.lifecyclePhase == .tornDown)
        let local = try #require(pane.content as? SystemMetricsPaneContent)
        #expect(local.server == nil)
        #expect(local.lifecyclePhase == .suspended)
        #expect(pane.source == .thisMac)
    }

    @Test func switchingNotifiesContentAndSourceReadersOnce() {
        let recorder = ContentFactoryRecorder()
        let pane = localMetrics(recorder)
        defer { pane.content?.tearDown() }
        let contentReads = Counter(), sourceReads = Counter()
        withObservationTracking { _ = pane.content } onChange: { contentReads.count += 1 }
        withObservationTracking { _ = pane.source } onChange: { sourceReads.count += 1 }

        #expect(pane.readFrom(.server(server), contentFactory: recorder.make))

        #expect(contentReads.count == 1)
        #expect(sourceReads.count == 1)
    }
}

nonisolated struct RemoteViewStatusTextTests {
    private static let style: Date.FormatStyle = {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.locale = Locale(identifier: "en_US_POSIX")
        style.timeZone = TimeZone(identifier: "UTC")!
        return style
    }()

    private let error = RemoteTerminalError(kind: .unreachable, category: .retryable, message: "Can't connect to cameron.")

    @Test func headerNamesServer() {
        #expect(RemoteViewStatusText.header(server: "cameron") == "on cameron")
    }

    @Test func interruptedNamesTheServerAndTheTime() {
        let tenFortyTwo = Date(timeIntervalSince1970: 10 * 3600 + 42 * 60)
        // The space before AM is locale data (sometimes U+202F), so only the parts around it are pinned.
        let text = RemoteViewStatusText.strip(.interrupted(error, lastUpdated: tenFortyTwo), server: "cameron", timeStyle: Self.style) ?? ""
        #expect(text.hasPrefix("Can't reach cameron. Updated 10:42"))
        #expect(text.hasSuffix("AM."))
    }

    @Test func interruptedWithoutASnapshotOmitsTheTime() {
        #expect(RemoteViewStatusText.strip(.interrupted(error, lastUpdated: nil), server: "cameron") == "Can't reach cameron.")
    }

    @Test func aBusyServerSaysReconnectingAndKeepsTheTime() {
        let busy = RemoteTerminalError(kind: .serverBusy, category: .retryable, message: "m")
        let status = RemoteViewStatus.interrupted(busy, lastUpdated: Date(timeIntervalSince1970: 10 * 3600 + 42 * 60))
        let text = RemoteViewStatusText.strip(status, server: "cameron", timeStyle: Self.style) ?? ""
        #expect(text.hasPrefix("Reconnecting to cameron\u{2026} Updated 10:42"))
        #expect(text.hasSuffix("AM."))
        #expect(RemoteViewStatusText.strip(.interrupted(busy, lastUpdated: nil), server: "cameron") == "Reconnecting to cameron\u{2026}")
        #expect(status.isWaitingForServer)
        #expect(!RemoteViewStatus.interrupted(error, lastUpdated: nil).isWaitingForServer)
        #expect(!RemoteViewStatus.stopped(busy).isWaitingForServer)
    }

    @Test func aViewWaitingForItsTurnSaysSo() {
        let limited = RemoteTerminalError(kind: .rateLimited, category: .limitReached, message: "m")
        let status = RemoteViewStatus.interrupted(limited, lastUpdated: Date(timeIntervalSince1970: 10 * 3600 + 42 * 60))
        let text = RemoteViewStatusText.strip(status, server: "cameron", timeStyle: Self.style) ?? ""
        #expect(text.hasPrefix("This view is waiting for cameron. Updated 10:42"))
        #expect(text.hasSuffix("AM."))
        #expect(RemoteViewStatusText.strip(.interrupted(limited, lastUpdated: nil), server: "cameron") == "This view is waiting for cameron.")
        #expect(status.isWaitingForServer)
    }

    @Test func stoppedUsesTheErrorMessage() {
        #expect(RemoteViewStatusText.strip(.stopped(error), server: "cameron") == "Can't connect to cameron.")
    }

    @Test func gateOffText() {
        #expect(RemoteViewStatusText.gateOff(server: "cameron") == "This view reads cameron. Remote Terminals is off.")
        #expect(RemoteViewStatusText.connecting(server: "cameron") == "Connecting to cameron…")
    }

    @Test func needsPermissionNamesTheServer() {
        let text = RemoteViewStatusText.needsPermission(server: "cameron")
        #expect(text.hasPrefix("macOS on cameron needs to allow Belfry to read this folder."))
        #expect(text.contains("on cameron's screen"))
        #expect(text.hasSuffix("Privacy & Security on cameron."))
    }

    @Test func liveConnectingAndGateOffHaveNoStrip() {
        for status in [RemoteViewStatus.live, .connecting, .gateOff] {
            #expect(RemoteViewStatusText.strip(status, server: "cameron") == nil)
        }
    }
}
