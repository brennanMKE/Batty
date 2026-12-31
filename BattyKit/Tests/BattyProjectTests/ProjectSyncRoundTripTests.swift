// ProjectSyncRoundTripTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Shared Projects edited on two Macs (#1102).
@MainActor
struct ProjectSyncRoundTripTests {
    private func sync(_ from: SyncedMac, _ to: SyncedMac) { SyncedMac.sync(from, to) }

    /// Both Macs have the Shared Project "Site".
    private func pair(offsetOfB: TimeInterval = 0) throws -> (a: SyncedMac, b: SyncedMac) {
        let a = try SyncedMac(stampStep: 1), b = try SyncedMac(clockOffset: offsetOfB, stampStep: 2)
        try a.store.upsert(SyncedMac.project("Site"))
        sync(a, b)
        return (a, b)
    }

    @Test func anEditOnAMacWhoseClockIsBehindReachesTheOther() throws {
        let (a, b) = try pair(offsetOfB: -300)
        try b.edit { $0.color = .violet }
        sync(b, a)
        #expect(try a.only().color == .violet)
        #expect(try a.only().modifiedAt == b.only().modifiedAt)
    }

    @Test func aRefusedSaveDoesNotReachOtherMacs() throws {
        let (a, b) = try pair()
        let calls = a.backend.calls.count
        a.pass(60)
        try a.setWritable(false)
        #expect(throws: (any Error).self) { try a.edit { $0.name = "Renamed" } }
        #expect(throws: (any Error).self) { try a.store.setShared(id: a.only().id, false) }
        try a.setWritable(true)
        #expect(a.backend.calls.count == calls)
        sync(a, b)
        #expect(try b.only().name == "Site")
        #expect(try a.only().name == "Site")
    }

    @Test func aMergeThatCouldNotBeSavedIsNotLostToTheNextEdit() throws {
        let (a, b) = try pair()
        a.pass(60)
        try a.edit { $0.name = "Renamed" }
        try b.setWritable(false)
        sync(a, b)
        #expect(try b.only().name == "Site")
        try b.setWritable(true)
        b.pass(120)
        try b.edit { $0.color = .teal }
        sync(b, a)
        #expect(try a.only().name == "Renamed")
        #expect(try a.only().color == .teal)
        #expect(try b.only().name == "Renamed")
    }

    @Test func aSaveWhileTheMergeStillFailsIsRefused() throws {
        let (a, b) = try pair()
        a.pass(60)
        try a.edit { $0.name = "Renamed" }
        try b.setWritable(false)
        sync(a, b)
        let calls = b.backend.calls.count
        let id = try b.only().id
        #expect(throws: (any Error).self) { try b.edit { $0.color = .teal } }
        #expect(throws: (any Error).self) { try b.store.setShared(id: id, false) }
        try b.setWritable(true)
        #expect(b.backend.calls.count == calls)
        #expect(try b.only().color != .teal && b.only().isShared)
        // The next read takes the merge, with no change from iCloud.
        b.store.retryLoadIfNeeded()
        #expect(try b.only().name == "Renamed")
    }

    @Test func aChangeThatArrivesWithASaveIsKeptAndSentOn() throws {
        let (a, b) = try pair()
        a.pass(60)
        try a.edit { $0.name = "Renamed" }
        b.backend.receive(a.backend.snapshot())
        b.pass(120)
        try b.edit { $0.color = .teal }
        guard case .publish(let sent)? = b.backend.calls.last else { Issue.record("not published"); return }
        #expect(sent.name == "Renamed" && sent.color == .teal)
        #expect(try b.files.history().map(\.reason) == ["replacedByAnotherMac"])
    }

    @Test func anUnseenChangeOfTheSameFieldThatASaveOverrulesIsInTheHistory() throws {
        let (a, b) = try pair()
        a.pass(60)
        try a.edit { $0.name = "From A" }
        b.backend.receive(a.backend.snapshot())
        b.pass(120)
        try b.edit { $0.name = "From B" }
        #expect(try b.only().name == "From B")
        #expect(try b.files.history().map(\.name) == ["Site", "From A"])
        #expect(try b.files.history().last?.reason == "replacedByThisMac")
    }

    @Test func sharingTurnedOffOnTheOtherMacStaysOff() throws {
        let (a, b) = try pair()
        try a.store.setShared(id: a.only().id, false)
        b.backend.receive(a.backend.snapshot())
        b.pass(60)
        try b.edit { $0.color = .teal }
        #expect(try !b.only().isShared)
        #expect(b.backend.snapshot().isEmpty)
        #expect(!b.files.hasHistory, "withdrawing replaces nothing")
    }

    @Test func twoSlowClocksGiveTwoEditsDifferentDates() throws {
        let (a, b) = try pair()
        a.pass(-600)
        b.pass(-600)
        try a.edit { $0.color = .teal }
        try b.edit { $0.color = .violet }
        let dates = try [#require(a.only().modifiedAt), #require(b.only().modifiedAt)]
        #expect(dates.map { $0.timeIntervalSince(SyncedMac.start) }.map { ($0 * 1_000).rounded() } == [1, 2])
        sync(b, a)
        #expect(try a.only().color == .violet)
    }

    /// The date is written in milliseconds and was kept finer in memory.
    @Test func aMacDoesNotTakeItsOwnRecordForANewerOne() throws {
        let files = try ProjectsFolderFixture()
        let cloud = FakeKeyValueStore()
        var now = Date(timeIntervalSince1970: 1_750_000_000.000_7)
        let backend = ICloudKeyValueProjectSyncBackend(
            store: cloud, notificationCenter: NotificationCenter(), clock: { now }, hasEntitlement: { true }, hasAccount: { true })
        let store = ProjectStore(fileURL: files.file, clock: { now }, backend: backend, home: SyncedMac.home, stampStep: 1)
        var merges = 0
        store.onRemoteMerge = { _ in merges += 1 }
        for _ in 0..<40 {
            now += 0.123_456_7
            var project = store.projects.first ?? SyncedMac.project("Site")
            project.runStartupCommandsOnOpen.toggle()
            try store.upsert(project)
            let written = try Data(contentsOf: files.file)
            store.mergeRemote()
            #expect(try Data(contentsOf: files.file) == written)
            #expect(files.store().projects.first?.modifiedAt == store.projects.first?.modifiedAt)
        }
        #expect(merges == 0)
        #expect(!files.hasHistory)
    }

    @Test func whatAnotherMacReplacedOrDeletedIsInTheHistory() throws {
        let (a, b) = try pair()
        a.pass(60)
        try a.edit { $0.color = .teal }
        sync(a, b)
        #expect(try b.files.history().map(\.reason) == ["replacedByAnotherMac"])
        #expect(try b.files.history().first?.project["color"] as? Int == SessionColor.blue.rawValue)
        try a.store.delete(id: a.only().id)
        sync(a, b)
        #expect(b.store.projects.isEmpty)
        #expect(try b.files.history().map(\.reason) == ["replacedByAnotherMac", "deletedByAnotherMac"])
        #expect(try b.files.history().last?.project["color"] as? Int == SessionColor.teal.rawValue)
        #expect(!a.files.hasHistory, "this Mac's own edits and deletions aren't in it")
    }

    @Test func aMergeWhoseHistoryCannotBeWrittenReplacesNothing() throws {
        let (a, b) = try pair()
        try FileManager.default.createDirectory(at: b.files.historyFile, withIntermediateDirectories: true)
        a.pass(60)
        try a.edit { $0.color = .teal }
        sync(a, b)
        #expect(try b.only().color == .blue)
        try FileManager.default.removeItem(at: b.files.historyFile)
        b.store.retryLoadIfNeeded()
        #expect(try b.only().color == .teal)
    }

    @Test func anOlderICloudRecordIsInTheHistoryOnce() throws {
        let (a, b) = try pair()
        a.pass(10)
        try a.edit { $0.color = .teal }
        b.pass(20)
        try b.edit { $0.color = .violet }
        // iCloud rejects B's racing write and hands B the server's value, A's.
        for _ in 0..<3 { sync(a, b) }
        let again = b.files.store(backend: b.backend)
        again.mergeRemote()
        #expect(try b.only().color == .violet)
        let rows = try b.files.history()
        #expect(rows.map(\.reason) == ["olderThanThisMac"])
        #expect(rows.first?.project["color"] as? Int == SessionColor.teal.rawValue)
    }

    @Test func savingAProjectDeletedOnTheOtherMacBringsItBackOnBoth() throws {
        let (a, b) = try pair()
        let open = try b.only()
        a.pass(60)
        try a.store.delete(id: open.id)
        b.backend.receive(a.backend.snapshot())
        var edited = open
        edited.color = .teal
        try b.store.upsert(edited)
        sync(b, a)
        #expect(try a.only().id == open.id && a.only().color == .teal)
        #expect(try b.only().color == .teal)
    }

    // MARK: Names (#1101)

    @Test func aRecreatedProjectKeepsItsNameOnTheOtherMac() throws {
        let (a, b) = try pair()
        a.pass(60)
        try a.store.delete(id: a.only().id)
        try a.store.upsert(SyncedMac.project("Site"))
        sync(a, b)
        #expect(b.store.projects.map(\.name) == ["Site"])
        b.pass(120)
        try b.edit { $0.color = .teal }
        sync(b, a)
        #expect(a.store.projects.map(\.name) == ["Site"])
        #expect(try a.only().color == .teal)
    }

    /// B has its own "Clash", so it shows A's as "Clash 2".
    private func clash() throws -> (a: SyncedMac, b: SyncedMac, id: UUID) {
        let a = try SyncedMac(), b = try SyncedMac()
        try b.store.upsert(SyncedMac.project("Clash", shared: false))
        let shared = SyncedMac.project("Clash")
        try a.store.upsert(shared)
        sync(a, b)
        #expect(b.store.projects.map(\.name) == ["Clash", "Clash 2"])
        return (a, b, shared.id)
    }

    @Test func aRealClashIsSuffixedHereAndNeverRenamesTheOtherMac() throws {
        let (a, b, id) = try clash()
        b.pass(60)
        // Also from a value without the shared name, the store keeps it.
        var edited = ProjectDraft.normalized(try #require(b.store.project(id: id)))
        #expect(edited.sharedName == "Clash", "the editor's draft carries it")
        edited.sharedName = nil
        edited.color = .teal
        try b.store.upsert(edited)
        #expect(b.store.project(id: id)?.sharedName == "Clash")
        sync(b, a)
        #expect(try a.only().name == "Clash" && a.only().color == .teal)
        // Through the file, sharing off and on, and another edit from A.
        #expect(b.files.store().project(id: id)?.sharedName == "Clash")
        a.pass(120)
        try a.edit { $0.color = .red }
        sync(a, b)
        #expect(b.store.project(id: id)?.name == "Clash 2" && b.store.project(id: id)?.color == .red)
        try b.store.setShared(id: id, false)
        #expect(b.store.project(id: id)?.sharedName == nil)
    }

    /// A clash's local name isn't published by a save from the editor.
    @Test func anEditorSaveNeverRenamesTheOtherMac() throws {
        let a = try SyncedMac(), b = try SyncedMac()
        try b.store.upsert(SyncedMac.project("Clash", shared: false))
        let shared = SyncedMac.project("Clash")
        try a.store.upsert(shared)
        SyncedMac.sync(a, b)
        #expect(b.store.project(id: shared.id)?.name == "Clash 2")
        b.pass(60)
        let model = ProjectEditorViewModel(store: b.store, initialSelection: shared.id)
        model.setSymbol(.hammer)
        #expect(model.save()?.name == "Clash 2")
        #expect(b.store.project(id: shared.id)?.sharedName == "Clash")
        SyncedMac.sync(b, a)
        #expect(a.store.project(id: shared.id)?.name == "Clash")
        #expect(a.store.project(id: shared.id)?.symbol == .hammer)
        // A name the user types is for every Mac.
        b.pass(60)
        model.setName("Chosen")
        #expect(model.save() != nil)
        SyncedMac.sync(b, a)
        #expect(a.store.project(id: shared.id)?.name == "Chosen")
    }

    @Test func theNameComesBackWhenTheClashIsGone() throws {
        let (a, b, id) = try clash()
        var changes: [ProjectRemoteChange] = []
        b.store.onRemoteMerge = { changes += $0 }
        let mine = try #require(b.store.project(named: "Clash"))
        try b.store.delete(id: mine.id)
        let stamp = b.store.project(id: id)?.modifiedAt
        sync(a, b)
        #expect(try b.only().name == "Clash" && b.only().sharedName == nil)
        #expect(try b.only().modifiedAt == stamp)
        #expect(changes.map(\.previous.name) == ["Clash 2"], "an open Session is told of the name")
        #expect(!b.files.hasHistory)
    }

    @Test func renamingASuffixedProjectPublishesTheNewName() throws {
        let (a, b, id) = try clash()
        b.pass(60)
        var edited = try #require(b.store.project(id: id))
        edited.name = "Better"
        try b.store.upsert(edited)
        #expect(b.store.project(id: id)?.sharedName == nil)
        sync(b, a)
        #expect(try a.only().name == "Better")
    }
}
