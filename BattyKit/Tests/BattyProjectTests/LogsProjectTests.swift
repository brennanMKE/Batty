// LogsProjectTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// A Logs Pane in Projects, the CLI layout document and the relaunch snapshot: its predicate and
/// level are kept, and with the `remoteViews` flag off nothing runs and the stored Pane survives.
@MainActor
struct LogsProjectTests {
    private static let off = FeatureFlags(sharedProjectImages: false)
    private static let on = FeatureFlags(sharedProjectImages: false, remoteViews: true)
    private static let predicate = #"subsystem == "com.example.app""#

    private let base: URL = FileManager.default.temporaryDirectory.appendingPathComponent("batty-0885-\(UUID().uuidString)")

    private func makeRoot() throws -> URL {
        let root = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func cleanUp() {
        try? FileManager.default.removeItem(at: base)
    }

    private func logsPane() -> ProjectPane {
        ProjectPane(kind: .logs, logPredicate: Self.predicate, logLevel: "debug")
    }

    private func project(root: String, panes: [ProjectPane]) -> Project {
        var layout = ProjectLayout.preset(.horizontalSplit, kinds: panes.map(\.kind))
        layout.root = layout.root.withPanes(panes)
        return Project(name: "Logs", rootPath: root, color: .violet, layout: layout, runStartupCommandsOnOpen: false)
    }

    // MARK: - ProjectPane

    @Test func logsPaneRoundTripsThroughProjectStore() throws {
        defer { cleanUp() }
        let url = base.appendingPathComponent("projects.json")
        let stored = project(root: "/tmp/logs", panes: [.terminal(), logsPane()])
        try ProjectStore(fileURL: url).upsert(stored)
        let reread = try #require(ProjectStore(fileURL: url).project(id: stored.id))
        let pane = try #require(reread.layout.panes.last)
        #expect(pane.kind == .logs)
        #expect(pane.logPredicate == Self.predicate)
        #expect(pane.logLevel == "debug")
    }

    @Test func logsPaneWithoutPredicateEncodesOnlyItsKind() throws {
        let data = try ProjectsFile.encoder.encode(ProjectPane(kind: .logs))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["kind", "tabs"])
        #expect(object["kind"] as? String == "logs")
    }

    @Test func predicateOnANonLogsPaneIsIgnored() throws {
        let decoded = try ProjectsFile.decoder().decode(ProjectPane.self, from: Data(#"{"kind":"process-status","predicate":"x","level":"debug"}"#.utf8))
        #expect(decoded.logPredicate == nil)
        #expect(decoded.logLevel == nil)
        #expect(ProjectPane(kind: .gitStatus, logPredicate: "x", logLevel: "info").logPredicate == nil)
        let encoded = String(decoding: try ProjectsFile.encoder.encode(decoded), as: UTF8.self)
        #expect(!encoded.contains("predicate"))
    }

    @Test func anUnreadableLevelCostsOnlyThatField() throws {
        let decoded = try ProjectsFile.decoder().decode(ProjectPane.self, from: Data(#"{"kind":"logs","predicate":"process == \"x\"","level":3}"#.utf8))
        #expect(decoded.kind == .logs)
        #expect(decoded.logPredicate == #"process == "x""#)
        #expect(decoded.logLevel == nil)
    }

    // MARK: - Opening a Project

    @Test func logsSlotBuildsLogsContentWithItsSettings() throws {
        defer { cleanUp() }
        let root = try makeRoot()
        var built: [LogsStreamSettings] = []
        let tree = try ProjectTreeBuilder.build(
            project: project(root: root.path, panes: [.terminal(), logsPane()]),
            logsContent: { settings in
                built.append(settings)
                return LogsPaneContent(settings: settings, source: FakeLogsSource())
            },
            isSessionSelected: false,
            flags: Self.on
        )
        defer { tree.allPanes.forEach { $0.content?.tearDown() } }
        #expect(built == [LogsStreamSettings(predicate: Self.predicate, level: .debug)])
        let logs = try #require(tree.allPanes.first { $0.kind == .logs })
        #expect((logs.content as? LogsPaneContent)?.settings == LogsStreamSettings(predicate: Self.predicate, level: .debug))
    }

    @Test func anUnknownLevelOpensAsDefault() throws {
        defer { cleanUp() }
        let root = try makeRoot()
        var built: [LogsStreamSettings] = []
        let tree = try ProjectTreeBuilder.build(
            project: project(root: root.path, panes: [.terminal(), ProjectPane(kind: .logs, logPredicate: Self.predicate, logLevel: "verbose")]),
            logsContent: { settings in
                built.append(settings)
                return LogsPaneContent(settings: settings, source: FakeLogsSource())
            },
            isSessionSelected: false,
            flags: Self.on
        )
        defer { tree.allPanes.forEach { $0.content?.tearDown() } }
        #expect(built == [LogsStreamSettings(predicate: Self.predicate, level: .default)])
    }

    @Test func logsSlotWithTheFlagOffIsUnavailableAndSavesBackUnchanged() throws {
        defer { cleanUp() }
        let root = try makeRoot()
        let stored = logsPane()
        var built = 0
        let tree = try ProjectTreeBuilder.build(
            project: project(root: root.path, panes: [.terminal(), stored]),
            logsContent: { _ in
                built += 1
                return nil
            },
            isSessionSelected: false,
            flags: Self.off
        )
        defer { tree.allPanes.forEach { $0.content?.tearDown() } }
        #expect(built == 0)
        #expect(!tree.allPanes.contains { $0.kind == .logs })
        let slot = try #require(tree.allPanes.first { $0.kind == .unavailable })
        let content = try #require(slot.content as? UnavailableViewPaneContent)
        #expect(content.kindName == "logs")

        let capture = SessionProjectCapture.capture(session: SessionRuntime(tree: tree), root: root.path)
        #expect(capture.layout.panes.last == stored)
    }

    // MARK: - Save as Project

    @Test func capturesALogsPanesPredicateAndLevel() throws {
        defer { cleanUp() }
        let root = try makeRoot()
        let settings = LogsStreamSettings(predicate: Self.predicate, level: .info)
        let terminal = PaneRuntime(tabs: [TabRuntime(workingDirectory: root.path, hostBridgeFactory: .disabled)])
        let logs = PaneRuntime(kind: .logs, isSessionSelected: false) { _ in LogsPaneContent(settings: settings, source: FakeLogsSource()) }
        let tree = SplitTree(root: .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: .leaf(terminal), right: .leaf(logs)))
        defer { tree.allPanes.forEach { $0.content?.tearDown() } }
        let capture = SessionProjectCapture.capture(session: SessionRuntime(tree: tree), root: root.path)
        let pane = try #require(capture.layout.panes.last)
        #expect(pane.kind == .logs)
        #expect(pane.logPredicate == Self.predicate)
        #expect(pane.logLevel == "info")

        let idle = PaneRuntime(kind: .logs, isSessionSelected: false) { _ in LogsPaneContent(source: FakeLogsSource()) }
        defer { idle.content?.tearDown() }
        let idleCapture = SessionProjectCapture.capture(session: SessionRuntime(tree: SplitTree(root: .leaf(idle))), root: root.path)
        #expect(idleCapture.layout.panes.first == ProjectPane(kind: .logs))
    }

    /// A local Logs Pane and a server Logs Pane, both with a non-default predicate.
    private func treeWithLocalAndServerLogs(root: String) -> (SplitTree, local: PaneRuntime, server: PaneRuntime) {
        let settings = LogsStreamSettings(predicate: Self.predicate, level: .info)
        let server = RemoteDataFixtures.server
        let local = PaneRuntime(kind: .logs, isSessionSelected: false) { _ in LogsPaneContent(settings: settings, source: FakeLogsSource()) }
        let remote = PaneRuntime(kind: .logs, source: .server(server), isSessionSelected: false) { _ in
            LogsPaneContent(settings: settings, server: server, data: FakeRemoteData(), capabilities: { _ in nil })
        }
        let terminal = PaneRuntime(tabs: [TabRuntime(workingDirectory: root, hostBridgeFactory: .disabled)])
        let tree = SplitTree(root: .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: .leaf(terminal),
                                          right: .split(id: UUID(), direction: .vertical, ratio: SplitRatio(0.5), left: .leaf(local), right: .leaf(remote))))
        return (tree, local, remote)
    }

    @Test func serverLogsPaneIsLeftOutOfAProject() throws {
        defer { cleanUp() }
        let root = try makeRoot()
        let (tree, local, remote) = treeWithLocalAndServerLogs(root: root.path)
        defer { tree.allPanes.forEach { $0.content?.tearDown() } }
        let capture = SessionProjectCapture.capture(session: SessionRuntime(tree: tree), root: root.path)
        #expect(capture.layout.panes.map(\.kind) == [.terminal, .logs])
        #expect(capture.layout.panes.last?.logPredicate == Self.predicate)
        #expect(capture.paneIDs.values.contains(local.id))
        #expect(!capture.paneIDs.values.contains(remote.id))
    }

    @Test func serverLogsPaneIsLeftOutOfTheHostLayoutSnapshot() throws {
        let (tree, _, _) = treeWithLocalAndServerLogs(root: NSHomeDirectory())
        defer { tree.allPanes.forEach { $0.content?.tearDown() } }
        let window = WindowRuntime(sessions: [SessionRuntime(tree: tree)], bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))
        let snapshot = try #require(HostLayoutSnapshot.decode(try HostLayoutSnapshot.capture(windows: [window]) { _ in nil }.encoded()))
        var specs: [HostLayoutRestorer.ViewSpec] = []
        let windows = restore(snapshot, flags: Self.on) { specs.append($0) }
        #expect(specs == [.logs(LogsStreamSettings(predicate: Self.predicate, level: .info))])
        #expect(windows.first?.sessions.first?.tree.allPanes.map(\.kind) == [.terminal, .logs])
    }

    // MARK: - CLI layout document

    private func layout(_ json: String, flags: FeatureFlags) throws -> ProjectLayout {
        try ProjectLayoutDocument.parse(Data(json.utf8)).makeLayout(images: nil, flags: flags)
    }

    private func mappingError(_ json: String, flags: FeatureFlags) -> ProjectLayoutMappingError? {
        do {
            _ = try layout(json, flags: flags)
            return nil
        } catch let error as ProjectLayoutMappingError {
            return error
        } catch {
            Issue.record("unexpected error \(error)")
            return nil
        }
    }

    @Test func logsPaneMapsPredicateAndLevel() throws {
        let mapped = try layout(#"{"root":{"kind":"logs","predicate":"process == \"x\"","level":"info"}}"#, flags: Self.on)
        let pane = try #require(mapped.panes.first)
        #expect(pane.kind == .logs)
        #expect(pane.logPredicate == #"process == "x""#)
        #expect(pane.logLevel == "info")
        let defaultLevel = try layout(#"{"root":{"kind":"logs","predicate":"process == \"x\"","level":"default"}}"#, flags: Self.on)
        #expect(defaultLevel.panes.first?.logLevel == nil)
        #expect(mappingError(#"{"root":{"kind":"logs","level":"verbose"}}"#, flags: Self.on)?.path == "root.level")
    }

    @Test func predicateOnAGitStatusPaneIsRefused() {
        let error = mappingError(#"{"root":{"kind":"git-status","predicate":"x"}}"#, flags: Self.on)
        #expect(error == ProjectLayoutMappingError(path: "root.predicate", problem: "only a logs Pane has a predicate"))
        #expect(mappingError(#"{"root":{"kind":"terminal","level":"info"}}"#, flags: Self.on)?.path == "root.level")
    }

    @Test func logsKindIsRefusedWithTheFlagOff() {
        let error = mappingError(#"{"root":{"kind":"logs"}}"#, flags: Self.off)
        #expect(error?.path == "root.kind")
        #expect(error?.problem.hasPrefix(#"unknown kind "logs""#) == true)
    }

    // MARK: - Relaunch snapshot

    private func snapshotWithLogsPane() throws -> HostLayoutSnapshot {
        let settings = LogsStreamSettings(predicate: Self.predicate, level: .debug)
        let terminal = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let logs = PaneRuntime(kind: .logs, isSessionSelected: false) { _ in LogsPaneContent(settings: settings, source: FakeLogsSource()) }
        let tree = SplitTree(root: .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: .leaf(terminal), right: .leaf(logs)))
        defer { tree.allPanes.forEach { $0.content?.tearDown() } }
        let window = WindowRuntime(sessions: [SessionRuntime(tree: tree)], bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))
        let snapshot = HostLayoutSnapshot.capture(windows: [window]) { _ in nil }
        return try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
    }

    private func restore(_ snapshot: HostLayoutSnapshot, flags: FeatureFlags, specs: @escaping (HostLayoutRestorer.ViewSpec) -> Void) -> [WindowRuntime] {
        HostLayoutRestorer.makeWindows(
            snapshot, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(),
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero),
            makeViewContent: { spec, _ in
                specs(spec)
                return nil
            },
            flags: flags
        ) { stored, _ in TabRuntime(id: stored.id, hostBridgeFactory: .disabled) }
    }

    @Test func logsPaneRestoresWithItsPredicateAndLevel() throws {
        let snapshot = try snapshotWithLogsPane()
        var specs: [HostLayoutRestorer.ViewSpec] = []
        let windows = restore(snapshot, flags: Self.on) { specs.append($0) }
        #expect(specs == [.logs(LogsStreamSettings(predicate: Self.predicate, level: .debug))])
        #expect(windows.first?.sessions.first?.tree.allPanes.map(\.kind) == [.terminal, .logs])
    }

    @Test func logsPaneIsSkippedWithTheRemoteViewsFlagOff() throws {
        let snapshot = try snapshotWithLogsPane()
        var specs: [HostLayoutRestorer.ViewSpec] = []
        let windows = restore(snapshot, flags: Self.off) { specs.append($0) }
        #expect(specs.isEmpty)
        #expect(windows.first?.sessions.first?.tree.allPanes.map(\.kind) == [.terminal])
    }

    @Test func liveViewContentBuildsALogsPaneWithItsSettings() throws {
        let settings = LogsStreamSettings(predicate: Self.predicate, level: .info)
        let content = try #require(HostLayoutRestorer.liveViewContent(.logs(settings)) { _ in nil } as? LogsPaneContent)
        #expect(content.settings == settings)
    }

    // MARK: - Project Editor validation

    @Test func anInvalidPredicateWarnsButDoesNotBlock() throws {
        defer { cleanUp() }
        let root = try makeRoot()
        let candidate = project(root: root.path, panes: [.terminal(), ProjectPane(kind: .logs, logPredicate: "eventMessage CONTAINS \"x\"", logLevel: "debug")])
        let result = ProjectValidator.validate(candidate, others: [], presence: { _ in .folder }, imageState: { _ in .usable }, flags: Self.on)
        #expect(result.warnings[.logPredicate(slot: 1)] == "The Logs Pane opens waiting for a valid predicate.")
        #expect(result.errors.isEmpty)
        let valid = project(root: root.path, panes: [.terminal(), logsPane()])
        #expect(ProjectValidator.validate(valid, others: [], presence: { _ in .folder }, imageState: { _ in .usable }, flags: Self.on).warnings[.logPredicate(slot: 1)] == nil)
    }

    @Test func anInvalidPredicateDoesNotWarnWithTheFlagOff() throws {
        defer { cleanUp() }
        let root = try makeRoot()
        let candidate = project(root: root.path, panes: [.terminal(), ProjectPane(kind: .logs, logPredicate: "eventMessage CONTAINS \"x\"", logLevel: "debug")])
        let result = ProjectValidator.validate(candidate, others: [], presence: { _ in .folder }, imageState: { _ in .usable }, flags: Self.off)
        #expect(result.warnings[.logPredicate(slot: 1)] == nil)
        #expect(result.errors.isEmpty)
    }

    @Test func flagOffEditorShowsAStoredLogsSlotAsUnavailableAndSavesItBackUnchanged() throws {
        defer { cleanUp() }
        let root = try makeRoot()
        let stored = ProjectPane(kind: .logs, logPredicate: "eventMessage CONTAINS \"x\"", logLevel: "debug")
        let original = project(root: root.path, panes: [.terminal(), stored])
        let store = ProjectStore(fileURL: base.appendingPathComponent("projects.json"))
        try store.upsert(original)

        let model = ProjectEditorViewModel(store: store, initialSelection: original.id, defaultRoot: { nil }, suggestName: { _ in nil }, featureFlags: Self.off)
        model.selectSlot(1)
        let pane = try #require(model.selectedPane)
        #expect(pane.kind == .logs)
        #expect(model.editorKind(of: pane) == .unavailable)
        #expect(!PaneContentKind.projectSlotKinds(flags: model.featureFlags).contains(.logs))
        #expect(model.validate().warnings[.logPredicate(slot: 1)] == nil)

        model.setName("Logs Renamed")
        _ = try #require(model.save())
        let saved = try #require(ProjectStore(fileURL: base.appendingPathComponent("projects.json")).project(id: original.id))
        #expect(saved.name == "Logs Renamed")
        #expect(saved.layout.panes.last == stored)

        let onModel = ProjectEditorViewModel(store: store, initialSelection: original.id, defaultRoot: { nil }, suggestName: { _ in nil }, featureFlags: Self.on)
        onModel.selectSlot(1)
        #expect(onModel.editorKind(of: try #require(onModel.selectedPane)) == .logs)
        #expect(onModel.validate().warnings[.logPredicate(slot: 1)] != nil)
    }

    @Test func pickerThumbnailDrawsAStoredLogsSlotAsUnavailableWithTheFlagOff() throws {
        let stored = project(root: "/tmp/logs", panes: [.terminal(), logsPane()])
        let off = ProjectPickerModel(projects: [stored], openProjectIDs: [], homeDirectory: "/Users/test", flags: Self.off)
        #expect(try #require(off.cards.first).slots.map(\.kind) == [.terminal, .unavailable])
        let on = ProjectPickerModel(projects: [stored], openProjectIDs: [], homeDirectory: "/Users/test", flags: Self.on)
        #expect(try #require(on.cards.first).slots.map(\.kind) == [.terminal, .logs])
    }
}
