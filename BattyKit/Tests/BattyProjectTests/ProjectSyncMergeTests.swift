// ProjectSyncMergeTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

struct ProjectSyncMergeTests {
    private let home = "/Users/test"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let base = Date(timeIntervalSince1970: 1_700_000_000)
    private let opened = Date(timeIntervalSince1970: 1_650_000_000)

    /// Device state is set on every local Project, so "kept" is never vacuous.
    private func local(
        _ name: String, id: UUID = UUID(), shared: Bool = true, modified: Date? = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> Project {
        Project(
            id: id, name: name, rootPath: "/Users/test/Developer/\(name)", color: .teal, symbol: .hammer,
            layout: .preset(.twoByTwoGrid), runStartupCommandsOnOpen: true,
            approvedCommandsHash: "approved-\(name)", lastOpenedAt: Date(timeIntervalSince1970: 1_650_000_000),
            isShared: shared, modifiedAt: modified)
    }

    private func record(_ name: String, id: UUID, modified: Date?) -> ProjectSyncRecord {
        ProjectSyncRecord(
            id: id, name: name, rootPath: "~/Remote/\(name)", color: .violet, symbol: .chip,
            layout: .preset(.mainLeftTwoRight), runStartupCommandsOnOpen: false, modifiedAt: modified)
    }

    private func merge(_ remote: [UUID: ProjectSyncEntry], _ projects: [Project]) -> [Project] {
        ProjectSyncMerge.apply(remote: remote, to: projects, home: home, now: now)
    }

    @Test func anUnknownRecordIsInsertedAsASharedProjectWithNoDeviceState() {
        let existing = local("Keep")
        let id = UUID()
        let result = merge([id: .record(record("Fresh", id: id, modified: base))], [existing])
        let inserted = result.first { $0.id == id }
        #expect(result.count == 2)
        #expect(inserted?.isShared == true)
        #expect(inserted?.lastOpenedAt == nil)
        #expect(inserted?.approvedCommandsHash == nil)
        #expect(inserted?.rootPath == "/Users/test/Remote/Fresh", "the portable root is decoded against this Mac's home")
        #expect(inserted?.color == .violet)
        #expect(inserted?.modifiedAt == base)
    }

    @MainActor @Test func aSharedProjectWithAnUnknownPaneKindStaysSharedAndKeepsThePane() throws {
        var mine = local("Site", shared: true)
        mine.layout = try UnknownPaneKindFixture.layout()
        var remote = record("Site Renamed", id: mine.id, modified: base.addingTimeInterval(10))
        remote.layout = try UnknownPaneKindFixture.layout()
        let result = try #require(merge([mine.id: .record(remote)], [mine]).first)
        #expect(result.isShared)
        #expect(result.name == "Site Renamed")
        #expect(result.layout.panes.count == 2)
        #expect(result.layout.panes.last?.unrecognized?.kind == "future-view")
        #expect(result.layout == mine.layout)
        #expect(result.approvedCommandsHash == "approved-Site")
        #expect(result.lastOpenedAt == opened)
    }

    @MainActor @Test func aRecordWithAnUnknownPaneKindIsInsertedAsShared() throws {
        let existing = local("Keep")
        let id = UUID()
        var incoming = record("Fresh", id: id, modified: base)
        incoming.layout = try UnknownPaneKindFixture.layout()
        let result = merge([id: .record(incoming)], [existing])
        let inserted = try #require(result.first { $0.id == id })
        #expect(result.count == 2)
        #expect(inserted.isShared)
        #expect(inserted.layout.panes.last?.unrecognized?.kind == "future-view")
    }

    @Test func aSyncedChangeKeepsTheHosts() throws {
        var mine = local("Site", shared: true)
        mine.hosts = ["aa11": ProjectHostUse(approvedHash: "there-Site")]
        let remote = record("Site Renamed", id: mine.id, modified: base.addingTimeInterval(10))
        let result = try #require(merge([mine.id: .record(remote)], [mine]).first)
        #expect(result.name == "Site Renamed")
        #expect(result.hosts == mine.hosts)
    }

    @Test func aNewerRemoteReplacesTheDefinitionAndKeepsDeviceState() throws {
        let mine = local("Site", shared: true)
        let remote = record("Site Renamed", id: mine.id, modified: base.addingTimeInterval(10))
        let result = try #require(merge([mine.id: .record(remote)], [mine]).first)
        #expect(result.name == "Site Renamed")
        #expect(result.color == .violet)
        #expect(result.symbol == .chip)
        #expect(result.layout == .preset(.mainLeftTwoRight))
        #expect(result.rootPath == "/Users/test/Remote/Site Renamed")
        #expect(!result.runStartupCommandsOnOpen)
        #expect(result.modifiedAt == base.addingTimeInterval(10))
        #expect(result.approvedCommandsHash == "approved-Site", "the trust approval is never replaced or copied")
        #expect(result.lastOpenedAt == opened)
        #expect(result.isShared)
    }

    @Test(arguments: [0.0, -10.0])
    func anEqualOrOlderRemoteIsIgnored(offset: Double) throws {
        let mine = local("Site")
        let remote = record("Other", id: mine.id, modified: base.addingTimeInterval(offset))
        #expect(merge([mine.id: .record(remote)], [mine]) == [mine])
    }

    @Test func anOlderRecordDoesNotReshareAProjectTheUserMadeLocal() {
        let mine = local("Site", shared: false, modified: base.addingTimeInterval(100))
        let remote = record("Site", id: mine.id, modified: base)
        let result = merge([mine.id: .record(remote)], [mine])
        #expect(result == [mine])
        #expect(result[0].isShared == false)
    }

    @Test func aRecordAsNewAsTheLocalOneReSharesIt() {
        let mine = local("Site", shared: false, modified: base)
        let remote = record("Site", id: mine.id, modified: base)
        #expect(merge([mine.id: .record(remote)], [mine]).first?.isShared == true)
    }

    @Test func aLocalProjectWithNoModifiedDateLosesToAnyRemoteDate() throws {
        let mine = local("Site", shared: false, modified: nil)
        let remote = record("Remote Site", id: mine.id, modified: Date(timeIntervalSince1970: 1))
        let result = try #require(merge([mine.id: .record(remote)], [mine]).first)
        #expect(result.name == "Remote Site")
        #expect(result.isShared, "a record for a known id makes it shared")
        #expect(result.approvedCommandsHash == "approved-Site")
        #expect(result.lastOpenedAt == opened)
    }

    @Test func aRemoteWithNoDateDoesNotReplaceALocalWithNoDate() {
        let mine = local("Site", shared: true, modified: nil)
        let remote = record("Other", id: mine.id, modified: nil)
        #expect(merge([mine.id: .record(remote)], [mine]) == [mine])
    }

    @Test func aTombstoneDeletesASharedLocalAndKeepsOneTheUserMadeLocal() {
        let shared = local("Shared", shared: true)
        let madeLocal = local("Madeloc", shared: false)
        let remote: [UUID: ProjectSyncEntry] = [
            shared.id: .tombstone(deletedAt: base),
            madeLocal.id: .tombstone(deletedAt: base),
            UUID(): .tombstone(deletedAt: base),
        ]
        #expect(merge(remote, [shared, madeLocal]) == [madeLocal])
    }

    @Test func absenceMakesASharedProjectLocalAndNeverDeletesIt() {
        let withdrawn = local("Withdrawn", shared: true)
        let alwaysLocal = local("Always", shared: false)
        let result = merge([:], [withdrawn, alwaysLocal])
        var expected = withdrawn
        expected.isShared = false
        #expect(result == [expected, alwaysLocal])
        #expect(result[0].approvedCommandsHash == "approved-Withdrawn")
        #expect(result[0].lastOpenedAt == opened)
    }

    @Test func anIncomingNameThatCollidesGetsANumericSuffixOnThisMac() {
        let mine = local("Alpha", shared: false)
        let taken = local("alpha 2", shared: false)
        let id = UUID()
        let result = merge([id: .record(record("ALPHA", id: id, modified: base))], [mine, taken])
        #expect(result.first { $0.id == id }?.name == "ALPHA 3")
        #expect(result.filter { $0.id != id } == [mine, taken])
    }

    @Test func aNewerRecordWhoseNameNowCollidesWithAnotherProjectIsSuffixed() throws {
        let mine = local("Site", shared: true)
        let other = local("Docs", shared: false)
        let remote = record("docs", id: mine.id, modified: base.addingTimeInterval(5))
        let result = merge([mine.id: .record(remote)], [mine, other])
        #expect(result.first { $0.id == mine.id }?.name == "docs 2")
        #expect(result.first { $0.id == other.id } == other)
    }

    @Test func applyingTheSameRemoteSetTwiceEqualsApplyingItOnce() {
        let updated = local("Updated", shared: true)
        let gone = local("Gone", shared: true)
        let withdrawn = local("Withdrawn", shared: true)
        let kept = local("Kept", shared: false)
        let freshID = UUID()
        let remote: [UUID: ProjectSyncEntry] = [
            updated.id: .record(record("Updated 2", id: updated.id, modified: base.addingTimeInterval(1))),
            gone.id: .tombstone(deletedAt: base),
            freshID: .record(record("Updated 2", id: freshID, modified: base)),
        ]
        let once = merge(remote, [updated, gone, withdrawn, kept])
        let twice = merge(remote, once)
        #expect(once == twice)
        #expect(once.map(\.name).contains("Updated 2 2"), "the collision suffix is applied once and then stable")
    }

    @Test func aMergeCarriesThePaneImagePathByIdentity() throws {
        let digest = String(repeating: "e", count: 64)
        let path = "/Users/test/Library/ProjectBackgrounds/\(digest)/pane.png"
        func layout(_ path: String?) -> ProjectLayout {
            ProjectLayout(root: .pane(ProjectPane(
                kind: .terminal, tabs: [ProjectTab()],
                background: projectBackgroundValue(path: path), image: .custom(digest: digest, name: "pane")
            )))
        }
        var mine = local("Site")
        mine.layout = layout(path)
        var remote = mine
        remote.layout = layout(nil)
        remote.name = "Site 2"
        remote.modifiedAt = base.addingTimeInterval(10)
        let result = try #require(merge([mine.id: .record(remote.syncRecord(home: home))], [mine]).first)
        #expect(result.name == "Site 2")
        #expect(result.layout.panes[0].background?.imagePath == path)
    }

    private func later(_ name: String, _ project: Project) -> ProjectSyncEntry {
        .record(record(name, id: project.id, modified: base.addingTimeInterval(5)))
    }

    private func names(_ projects: [Project], _ ids: [UUID]) -> [String?] {
        ids.map { id in projects.first { $0.id == id }?.name }
    }

    @Test func aDeletedProjectsNameIsFreeInTheSameMerge() {
        let old = local("Foo"), id = UUID()
        let result = merge([old.id: .tombstone(deletedAt: base), id: .record(record("Foo", id: id, modified: base))], [old])
        #expect(result.map(\.name) == ["Foo"])
        #expect(result.first?.sharedName == nil)
    }

    @Test func aRenameAndANewProjectWithTheOldNameKeepBothNames() {
        let foo = local("Foo"), id = UUID()
        let result = merge([foo.id: later("Bar", foo), id: .record(record("Foo", id: id, modified: base))], [foo])
        #expect(names(result, [foo.id, id]) == ["Bar", "Foo"])
    }

    @Test func twoProjectsCanSwapNames() {
        let one = local("One"), two = local("Two")
        let result = merge([one.id: later("Two", one), two.id: later("One", two)], [one, two])
        #expect(result.map(\.name) == ["Two", "One"])
        #expect(result.allSatisfy { $0.sharedName == nil })
    }

    /// "Site" is edited on another Mac and keeps its name here, although a
    /// suffixed Project with a lower id wants it.
    @Test func anUntouchedProjectIsNeverRenamed() throws {
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        var suffixed = local("Site 2", id: ids[0])
        suffixed.sharedName = "Site"
        for site in [local("Site", id: ids[1]), local("Site", id: ids[1], shared: false)] {
            var remote: [UUID: ProjectSyncEntry] = [ids[0]: .record(suffixed.syncRecord(home: home))]
            #expect(names(merge(remote, [suffixed, site]), ids) == ["Site 2", "Site"])
            remote[ids[1]] = later("Site", site)
            #expect(names(merge(remote, [suffixed, site]), ids) == ["Site 2", "Site"])
        }
    }

    @Test func twoNewProjectsWithOneNameGetTheSameSuffixWhateverTheOrder() {
        let ids = [UUID(), UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let remote: [UUID: ProjectSyncEntry] = [
            ids[0]: .record(record("Foo", id: ids[0], modified: base)),
            ids[1]: .record(record("foo", id: ids[1], modified: base)),
            ids[2]: .record(record("Foo 2", id: ids[2], modified: base)),
        ]
        let once = merge(remote, [])
        #expect(names(once, ids) == ["Foo", "foo 3", "Foo 2"], "a name that is really Foo 2 isn't taken by a suffix")
        #expect(once.first { $0.id == ids[1] }?.sharedName == "foo")
        #expect(merge(remote, once) == once)
        #expect(merge(remote, once.reversed()) == once.reversed())
    }

    @Test func anUnpublishedSuffixAtAnEqualDateIsRepaired() throws {
        let clash = local("Site", shared: false), shown = local("Site 2")
        let remote: [UUID: ProjectSyncEntry] = [shown.id: .record(record("Site", id: shown.id, modified: base))]
        let kept = try #require(merge(remote, [clash, shown]).last)
        #expect(kept.name == "Site 2" && kept.sharedName == "Site")
        #expect(kept.syncRecord(home: home).name == "Site")
        #expect(merge(remote, [shown]).map(\.name) == ["Site"], "without the clash it gets its name back")
    }

    @Test func aNameThatOnlyLooksSuffixedStays() {
        for (name, published, seconds) in [("Foo 2", "Bar", 0.0), ("Foo 2", "Foo", 5), ("Foo 1", "Foo", 0), ("Foo 02", "Foo", 0), ("Foo bar", "Foo", 0)] {
            let mine = local(name, modified: base.addingTimeInterval(seconds))
            let result = merge([mine.id: .record(record(published, id: mine.id, modified: base))], [mine])
            #expect(result == [mine], "\(name)")
        }
    }

    @Test func sharedNameIsNeverInARecord() throws {
        var project = local("Site 2")
        project.sharedName = "Site"
        let text = String(decoding: try ICloudKeyValueProjectSyncBackend.encoder.encode(project.syncRecord(home: home)), as: UTF8.self)
        #expect(!text.contains("sharedName") && text.contains("\"name\":\"Site\""))
        let stored = String(decoding: try ProjectsFile.encoder.encode(project), as: UTF8.self)
        #expect(stored.contains("\"sharedName\" : \"Site\""))
        project.sharedName = nil
        #expect(!String(decoding: try ProjectsFile.encoder.encode(project), as: UTF8.self).contains("sharedName"))
    }
}
