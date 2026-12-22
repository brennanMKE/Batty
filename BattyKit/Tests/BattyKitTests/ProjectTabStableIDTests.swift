// ProjectTabStableIDTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

extension Project {
    /// For comparing a stored Project with the one it was made from: a save
    /// and a load give every Tab an id.
    var withoutTabIDs: Project {
        var copy = self
        copy.layout = layout.removingTabIDs
        return copy
    }
}

/// `ProjectTab.stableID` (#1023): where ids come from, and that nothing else
/// in a stored Project changes because of them.
@MainActor
struct ProjectTabStableIDTests {
    private static let stamp = Date(timeIntervalSince1970: 1_750_000_000.123)
    private static let home = "/Users/test"

    private func temporaryFile() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("batty-tab-ids-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("projects.json")
    }

    private func layout(_ panes: [[ProjectTab]]) -> ProjectLayout {
        ProjectLayout(root: .split(direction: .horizontal, children: panes.map { .pane(.terminal(tabs: $0)) }))
    }

    /// "A" and "B" are named; the last two Tabs can't be told apart.
    private var ambiguous: ProjectLayout {
        layout([[ProjectTab(title: "A", startupCommand: "make"), ProjectTab(title: "B", workingDirectory: "src")], [ProjectTab(), ProjectTab()]])
    }

    private func project(_ layout: ProjectLayout, id: UUID = UUID(), shared: Bool = false, modifiedAt: Date? = stamp) -> Project {
        Project(id: id, name: "Site", rootPath: "/Users/test/Site", layout: layout, isShared: shared, modifiedAt: modifiedAt)
    }

    private func ids(_ layout: ProjectLayout) -> [UUID?] { layout.panes.flatMap(\.tabs).map(\.stableID) }

    // MARK: - Coding

    @Test func idRoundTripsAndIsAbsentWhenNil() throws {
        let id = UUID()
        let data = try JSONEncoder().encode(ProjectTab(title: "A", stableID: id))
        #expect(UnknownPaneKindFixture.object(data)["id"] as? String == id.uuidString)
        #expect(try JSONDecoder().decode(ProjectTab.self, from: data).stableID == id)
        let plain = try JSONEncoder().encode(ProjectTab(title: "A"))
        #expect(UnknownPaneKindFixture.object(plain) == ["title": "A", "workingDirectory": "."])
    }

    @Test(arguments: [#""nope""#, "7", "null", "{}"]) func unreadableIDCostsOnlyTheID(value: String) throws {
        let json = #"{"title":"A","workingDirectory":"src","startupCommand":"make","id":\#(value)}"#
        let tab = try JSONDecoder().decode(ProjectTab.self, from: Data(json.utf8))
        #expect(tab == ProjectTab(title: "A", workingDirectory: "src", startupCommand: "make"))
    }

    @Test func startupHashIgnoresIDs() {
        let plain = project(ambiguous)
        var filled = plain
        filled.layout = plain.layout.fillingTabIDs()
        #expect(filled.layout != plain.layout)
        #expect(filled.startupCommandsHash == plain.startupCommandsHash)
    }

    // MARK: - Saving

    @Test func upsertFillsMissingAndRepeatedIDs() throws {
        let url = try temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ProjectStore(fileURL: url)
        let kept = UUID()
        let given = project(layout([[ProjectTab(title: "A", stableID: kept), ProjectTab(title: "B", stableID: kept)], [ProjectTab(title: "C")]]))
        try store.upsert(given)
        let saved = try #require(store.project(id: given.id))
        #expect(saved.layout.tabIDs.count == 3 && Set(saved.layout.tabIDs).count == 3)
        #expect(saved.layout.tabIDs[0] == kept)
        try store.upsert(saved)
        #expect(store.project(id: given.id)?.layout == saved.layout, "a second save keeps them")
        #expect(ProjectStore(fileURL: url).project(id: given.id)?.layout == saved.layout)
    }

    // MARK: - Files and records without ids

    /// Every field an older version could have written, with no Tab ids.
    private static let oldFile = #"""
    {"projects":[{"approvedCommandsHash":"abc","background":{"fit":"cover","imageOpacity":0.3,"opacityAffectsCells":false,"position":"center","terminalOpacity":0.8},"color":2,"customColor":"#123456","id":"6F1C0A52-0C1B-4B4E-9C55-0A2C5D4E1F01","lastOpenedAt":"2026-01-02T03:04:05.678Z","layout":{"focusedSlot":1,"root":{"children":[{"pane":{"activeTab":1,"kind":"terminal","tabs":[{"startupCommand":"make","title":"A","workingDirectory":"src"},{"background":{"fit":"cover","imageOpacity":0.3,"opacityAffectsCells":false,"position":"center","terminalOpacity":0.5},"workingDirectory":"."}]},"type":"pane"},{"pane":{"isHidden":true,"kind":"terminal","tabs":[{"workingDirectory":"docs"}]},"type":"pane"},{"pane":{"kind":"future-view","tabs":[{"workingDirectory":"web"}],"x":[1,null]},"type":"pane"}],"direction":"horizontal","type":"split"},"splitFractions":[[0.5,0.3,0.2]]},"modifiedAt":"2026-01-01T00:00:00.250Z","name":"Old","notificationsMuted":true,"opensOn":"remote","remote":{"rootPath":"~/Old","serverKeyHash":"aa11","serverName":"gordon"},"rootPath":"/Users/test/Old","runStartupCommandsOnOpen":true,"symbol":"folder"},{"color":1,"id":"6F1C0A52-0C1B-4B4E-9C55-0A2C5D4E1F02","layout":{"root":{"pane":{"kind":"terminal","tabs":[{"workingDirectory":"."}]},"type":"pane"}},"name":"Older","rootPath":"/Users/test/Older","runStartupCommandsOnOpen":false,"symbol":"folder"}],"version":1}
    """#

    /// `data` with each terminal Pane's Tab ids removed, and how many there were.
    private func strippingIDs(_ data: Data) throws -> (object: NSDictionary, removed: Int) {
        var removed = 0
        func strip(_ value: Any) -> Any {
            if let array = value as? [Any] { return array.map(strip) }
            guard var object = value as? [String: Any] else { return value }
            if object["workingDirectory"] != nil, object.removeValue(forKey: "id") != nil { removed += 1 }
            return object.mapValues(strip)
        }
        let object = strip(try JSONSerialization.jsonObject(with: data))
        return (try #require(object as? NSDictionary), removed)
    }

    @Test func oldFileLoadsAndSavesWithOnlyIDsAdded() throws {
        let url = try temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = Data(Self.oldFile.utf8)
        try original.write(to: url)
        let store = ProjectStore(fileURL: url)
        #expect(store.projects.map(\.name) == ["Old", "Older"])
        #expect(try Data(contentsOf: url) == original, "loading writes nothing")
        let loaded = store.projects.map(\.withoutTabIDs)
        try store.save()
        let (saved, added) = try strippingIDs(Data(contentsOf: url))
        #expect(added == 4)
        let was = try #require(UnknownPaneKindFixture.object(original)["projects"] as? [NSDictionary])
        let now = try #require(saved["projects"] as? [NSDictionary])
        #expect(now.count == was.count)
        for (now, was) in zip(now, was) {
            for key in Set((now.allKeys + was.allKeys).compactMap { $0 as? String }).sorted() {
                #expect(now[key] as? NSObject == was[key] as? NSObject, "\(key) is as it was")
            }
        }
        let reloaded = ProjectStore(fileURL: url)
        #expect(reloaded.projects == store.projects)
        #expect(reloaded.projects.map(\.withoutTabIDs) == loaded)
        let backup = url.deletingLastPathComponent().appendingPathComponent(ProjectStore.backupFileName)
        #expect(!FileManager.default.fileExists(atPath: backup.path))
    }

    @Test func loadingWithoutIDsDoesNotWriteOrPublish() throws {
        let url = try temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let shared = project(ambiguous, shared: true)
        try ProjectsFile.encoder.encode(ProjectsFile(projects: [shared])).write(to: url)
        let before = try Data(contentsOf: url)
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        backend.receive([shared.id: .record(try decoded(shared.syncRecord(home: Self.home)))])
        let store = ProjectStore(fileURL: url, backend: backend, home: Self.home)
        let loaded = try #require(store.project(id: shared.id))
        #expect(loaded.layout.tabIDs.count == 4)
        store.mergeRemote()
        #expect(store.project(id: shared.id) == loaded)
        #expect(loaded.modifiedAt.map { abs($0.timeIntervalSince(Self.stamp)) < 0.001 } == true)
        #expect(try Data(contentsOf: url) == before)
        #expect(backend.calls.isEmpty)
        // The next ordinary write stores them, still unpublished and unstamped.
        try store.recordOpen(id: shared.id, at: Self.stamp)
        #expect(ProjectStore(fileURL: url).project(id: shared.id)?.layout == loaded.layout)
        #expect(ProjectStore(fileURL: url).project(id: shared.id)?.modifiedAt == loaded.modifiedAt)
        #expect(backend.calls.isEmpty)
    }

    /// Through the record's stored form, as iCloud delivers it.
    private func decoded(_ record: ProjectSyncRecord) throws -> ProjectSyncRecord {
        let data = try ICloudKeyValueProjectSyncBackend.encoder.encode(record)
        guard case .record(let decoded)? = ICloudKeyValueProjectSyncBackend.decode(data, id: record.id) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return decoded
    }

    @Test func twoMacsDeriveTheSameIDsFromARecord() throws {
        let url = try temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let shared = project(ambiguous, shared: true, modifiedAt: Date(timeIntervalSince1970: 1_750_000_000.98765))
        // One Mac has the Project in its file, the other only gets the record.
        try ProjectsFile.encoder.encode(ProjectsFile(projects: [shared])).write(to: url)
        let fromFile = try #require(ProjectStore(fileURL: url).project(id: shared.id))
        let fromRecord = Project(syncRecord: try decoded(shared.syncRecord(home: Self.home)), home: Self.home)
        #expect(fromFile.layout.tabIDs.count == 4 && Set(fromFile.layout.tabIDs).count == 4)
        #expect(fromFile.layout.tabIDs == fromRecord.layout.tabIDs)
    }

    @Test func derivedIDsChangeWithModifiedAt() {
        let id = UUID()
        let first = ambiguous.derivingTabIDs(projectID: id, modifiedAt: Self.stamp).tabIDs
        #expect(first == ambiguous.derivingTabIDs(projectID: id, modifiedAt: Self.stamp).tabIDs)
        for other in [
            ambiguous.derivingTabIDs(projectID: id, modifiedAt: Self.stamp.addingTimeInterval(0.001)),
            ambiguous.derivingTabIDs(projectID: id, modifiedAt: nil),
            ambiguous.derivingTabIDs(projectID: UUID(), modifiedAt: Self.stamp),
        ] {
            #expect(Set(other.tabIDs).isDisjoint(with: first))
        }
    }

    /// This Mac's Project after a newer save by a version without ids.
    private func merged(_ local: Project, with layout: ProjectLayout) throws -> Project {
        var older = local
        older.layout = layout.removingTabIDs
        older.modifiedAt = Self.stamp.addingTimeInterval(100)
        let record = try decoded(older.syncRecord(home: Self.home))
        return try #require(ProjectSyncMerge.apply(remote: [local.id: .record(record)], to: [local], home: Self.home, now: Self.stamp).first)
    }

    @Test func recordWithoutIDsKeepsUnchangedTabs() throws {
        let local = project(ambiguous.fillingTabIDs(), shared: true)
        let same = try merged(local, with: local.layout.mappingTabBackgrounds { _ in nil })
        #expect(same.layout.tabIDs == local.layout.tabIDs, "an unchanged layout keeps every id, told apart or not")

        // Sizes, focus and what a Pane shows first say nothing about its Tabs.
        var resized = local.layout
        resized.splitFractions = [[0.3, 0.7]]
        resized.focusedSlot = 1
        resized.root = resized.root.mappingPanes { slot, pane in
            var pane = pane
            pane.activeTab = 1
            pane.isHidden = slot == 1
            return pane
        }
        #expect(resized.removingTabIDs != local.layout.removingTabIDs)
        #expect(try merged(local, with: resized).layout.tabIDs == local.layout.tabIDs)

        var moved = local.layout
        moved.root = moved.root.mappingPanes { slot, pane in
            var pane = pane
            if slot == 0 { pane.tabs.reverse() }
            return pane
        }
        let after = try merged(local, with: moved)
        #expect(Array(after.layout.tabIDs.prefix(2)) == [local.layout.tabIDs[1], local.layout.tabIDs[0]])
    }

    @Test func recordWithoutIDsGivesAmbiguousTabsNewIDs() throws {
        let local = project(ambiguous.fillingTabIDs(), shared: true)
        let old = local.layout.tabIDs
        var changed = local.layout
        changed.root = changed.root.mappingPanes { slot, pane in
            var pane = pane
            if slot == 0 { pane.tabs[1].startupCommand = "npm start" }
            return pane
        }
        let after = try merged(local, with: changed).layout.tabIDs
        #expect(after[0] == old[0], "A is unchanged")
        #expect(Set(after.dropFirst()).isDisjoint(with: old), "a changed Tab, and two that can't be told apart")
        #expect(Set(after).count == 4)
    }

    // MARK: - Writers

    @Test func draftKeepsIDs() {
        let stored = project(ambiguous.fillingTabIDs())
        #expect(ProjectDraft(project: stored).makeProject().layout == stored.layout)
    }

    private func remoteSession(_ f: RemoteProjectFixture) throws -> (SessionRuntime, [UUID]) {
        let session = try f.open()
        let ids = try #require(f.store.projectStore.project(id: f.project.id)).layout.tabIDs
        #expect(session.tree.allPanes.flatMap(\.tabs).compactMap(\.projectTab?.tabID) == ids)
        return (session, ids)
    }

    @Test func updateKeepsIDsAndSaveAsProjectGetsNewIDs() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let (session, ids) = try remoteSession(f)
        #expect(SaveSessionAsProject.draft(for: session, destination: .update(f.project.id), store: f.store).layout.tabIDs == ids)
        let copy = SaveSessionAsProject.draft(for: session, destination: .newProject, store: f.store)
        #expect(copy.layout.tabIDs.count == ids.count && Set(copy.layout.tabIDs).isDisjoint(with: ids))
        #expect(Set(copy.sessionSource?.liveTabs.keys.map { $0 } ?? []) == Set(copy.layout.tabIDs))
    }

    @Test func copyFromAnotherProjectsSessionGetsNewIDs() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let (session, ids) = try remoteSession(f)
        let other = Project(name: "Other", rootPath: f.base.path)
        try f.store.projectStore.upsert(other)
        func copied(into id: UUID) -> ProjectDraft? {
            let model = ProjectEditorViewModel(store: f.store.projectStore, initialSelection: id, captureSession: { root in
                SessionProjectCapture.capture(session: session, root: root)
            })
            #expect(model.copyFromCurrentSession(confirmDiscard: true) == .applied)
            return model.draft
        }
        let foreign = try #require(copied(into: other.id))
        #expect(foreign.layout.tabIDs.count == ids.count && Set(foreign.layout.tabIDs).isDisjoint(with: ids))
        #expect(foreign.sessionSource == nil)
        let own = try #require(copied(into: f.project.id))
        #expect(own.layout.tabIDs == ids)
        #expect(own.sessionSource?.sessionID == session.id)
    }

    @Test func cliLayoutEditKeepsMatchingTabs() async throws {
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        var stored = f.project(name: "Demo", background: nil)
        stored.layout = layout([[ProjectTab(title: "A"), ProjectTab(title: "B")]])
        stored.layout.root = .pane(.terminal(tabs: [ProjectTab(title: "A"), ProjectTab(title: "B")]))
        try store.projectStore.upsert(stored)
        let ids = try #require(store.projectStore.project(id: stored.id)).layout.tabIDs
        func edit(_ json: String) async throws -> ProjectWriteReply {
            let document = try JSONDecoder().decode(ProjectLayoutDocument.self, from: Data(json.utf8))
            switch await store.editProjectForXPC(ProjectWriteRequest(target: "Demo", layout: .document(document))) {
            case .success(let reply): return reply
            case .failure(let message): throw CocoaError(.validationMissingMandatoryProperty, userInfo: [NSDebugDescriptionErrorKey: message])
            }
        }
        let moved = try await edit(#"{"root":{"kind":"terminal","tabs":[{"title":"B"},{"title":"New"},{"title":"A"}]}}"#)
        #expect(moved.appliesOnNextOpen == ["layout"])
        let after = try #require(store.projectStore.project(id: stored.id)).layout.tabIDs
        #expect(after.count == 3 && after[0] == ids[1] && after[2] == ids[0] && !ids.contains(after[1]))
        let same = try await edit(#"{"root":{"kind":"terminal","tabs":[{"title":"B"},{"title":"New"},{"title":"A"}]}}"#)
        #expect(same.appliesOnNextOpen.isEmpty)
        #expect(store.projectStore.project(id: stored.id)?.layout.tabIDs == after)
    }

    /// Another Mac's layout change must survive a Save from a draft whose
    /// only difference is new ids.
    @Test func newIDsAloneDoNotRevertASyncedLayout() {
        let baseline = project(ambiguous.fillingTabIDs())
        var stored = baseline
        stored.layout = layout([[ProjectTab(title: "Synced")], [ProjectTab()]]).fillingTabIDs()
        var draft = baseline
        draft.layout = ambiguous.fillingTabIDs()
        ProjectEditorViewModel.keepSyncedFields(of: stored, notEditedFrom: baseline, in: &draft)
        #expect(draft.layout == stored.layout)
    }
}
