// PaneSourceTests.swift

@testable import BattyKit
import Foundation
import Testing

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
        #expect(data.subscribes.count == 1)
        let built = try #require(PaneRuntime.makeContent(for: .systemMetrics, source: source) as? SystemMetricsPaneContent)
        #expect(built.server == server)
    }

    @Test func serverSourceBuildsRemoteGitStatus() throws {
        let content = try #require(PaneRuntime.makeContent(for: .gitStatus, source: .server(server)) as? GitStatusPaneContent)
        #expect(content.server == server)
        #expect(content.directoryPath == "~")
        #expect(content.source is RemoteGitStatusSource)
    }

    @Test func serverSourceProcessStatusIsUnavailable() throws {
        let content = try #require(PaneRuntime.makeContent(for: .processStatus, source: .server(server)) as? RemoteViewUnavailablePaneContent)
        #expect(content.kind == .processStatus)
        #expect(content.server == server)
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
