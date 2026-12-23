// ProjectRemoteModelTests.swift

import BattyXPCCore
import BelfryProtocol
import Foundation
import Testing
@testable import BattyKit

private let pin = "ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12"
private let gordon = ProjectRemote(serverKeyHash: pin, serverName: "gordon", rootPath: "~/Developer/Batty")

@MainActor
struct ProjectRemoteCodingTests {
    private let validID = "11111111-1111-1111-1111-111111111111"

    private func decode(_ json: String) throws -> Project {
        try ProjectsFile.decoder.decode(Project.self, from: Data(json.utf8))
    }

    private func encode(_ project: Project) throws -> Data {
        try ProjectsFile.encoder.encode(project)
    }

    @Test func decodesAProjectWithoutRemoteFieldsUnchanged() throws {
        let json = #"{"color":5,"id":"\#(validID)","isShared":true,"layout":{"root":{"pane":{"kind":"terminal","tabs":[{"workingDirectory":"."}]},"type":"pane"}},"name":"P","rootPath":"/tmp/p","runStartupCommandsOnOpen":false,"symbol":"folder","theme":{"dark":"Dracula"}}"#
        let project = try decode(json)
        #expect(project.remote == nil)
        #expect(project.opensOn == .thisMac)
        #expect(project.isShared && project.color.rawValue == 5 && project.theme?.dark == "Dracula")
        // What `main` (1.5.x) writes for this Project, generated there; any extra key, null or reordering fails.
        let pinned = """
            {
              "color" : 5,
              "id" : "11111111-1111-1111-1111-111111111111",
              "isShared" : true,
              "layout" : {
                "root" : {
                  "pane" : {
                    "kind" : "terminal",
                    "tabs" : [
                      {
                        "workingDirectory" : "."
                      }
                    ]
                  },
                  "type" : "pane"
                }
              },
              "name" : "P",
              "rootPath" : "\\/tmp\\/p",
              "runStartupCommandsOnOpen" : false,
              "symbol" : "folder",
              "theme" : {
                "dark" : "Dracula"
              }
            }
            """
        let reencoded = try encode(project)
        #expect(String(decoding: reencoded, as: UTF8.self) == pinned)
        #expect(try encode(decode(pinned)) == Data(pinned.utf8))
    }

    @Test func roundTripsRemoteAndOpensOn() throws {
        let project = Project(name: "P", rootPath: "/tmp/p", remote: gordon, opensOn: .remote)
        let decoded = try decode(String(decoding: try encode(project), as: UTF8.self))
        #expect(decoded.remote == gordon)
        #expect(decoded.opensOn == .remote)
        #expect(decoded.opensRemotely)
    }

    @Test func badRemoteValueDecodesAsNilAndKeepsTheProject() throws {
        let bad = [
            #""remote":{"serverKeyHash":"","serverName":"g","rootPath":"~"},"#,
            #""remote":{"serverName":"g"},"#,
            #""remote":"gordon","#,
        ]
        for extra in bad {
            let project = try decode(#"{"id":"\#(validID)","name":"P","rootPath":"/tmp/p",\#(extra)"opensOn":"remote","layout":{"root":{"type":"pane","pane":{"kind":"terminal","tabs":[]}}}}"#)
            #expect(project.remote == nil)
            #expect(project.opensOn == .thisMac)
            #expect(project.name == "P")
        }
    }

    @Test func emptyRemoteRootDecodesAsHome() throws {
        let project = try decode(#"{"id":"\#(validID)","name":"P","rootPath":"/tmp/p","remote":{"serverKeyHash":"\#(pin)","serverName":"gordon","rootPath":""},"layout":{"root":{"type":"pane","pane":{"kind":"terminal","tabs":[]}}}}"#)
        #expect(project.remote?.rootPath == "~")
    }

    @Test func unknownOpensOnDecodesAsThisMac() throws {
        let project = try decode(#"{"id":"\#(validID)","name":"P","rootPath":"/tmp/p","remote":{"serverKeyHash":"\#(pin)","serverName":"gordon","rootPath":"~/x"},"opensOn":"elsewhere","layout":{"root":{"type":"pane","pane":{"kind":"terminal","tabs":[]}}}}"#)
        #expect(project.remote == ProjectRemote(serverKeyHash: pin, serverName: "gordon", rootPath: "~/x"))
        #expect(project.opensOn == .thisMac)
    }

    @Test func opensOnRemoteWithoutRemoteNormalizesToThisMac() throws {
        let decoded = try decode(#"{"id":"\#(validID)","name":"P","rootPath":"/tmp/p","opensOn":"remote","layout":{"root":{"type":"pane","pane":{"kind":"terminal","tabs":[]}}}}"#)
        #expect(decoded.opensOn == .thisMac)
        #expect(Project(name: "P", rootPath: "/tmp/p", opensOn: .remote).opensOn == .thisMac)
    }

    @Test func remoteDirectoryJoinsLexicallyAndStaysInsideTheRoot() {
        #expect(gordon.directory(".") == "~/Developer/Batty")
        #expect(gordon.directory("") == "~/Developer/Batty")
        #expect(gordon.directory("src") == "~/Developer/Batty/src")
        #expect(gordon.directory("./src/../docs/") == "~/Developer/Batty/docs")
        #expect(gordon.directory("../../etc") == "~/Developer/Batty/etc")
        #expect(ProjectRemote(serverKeyHash: pin, serverName: "g", rootPath: "/srv/").directory("a") == "/srv/a")
    }
}

struct ProjectRemoteSyncRecordTests {
    private let home = "/Users/test"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    private func local(remote: ProjectRemote?, opensOn: ProjectOpensOn) -> Project {
        Project(
            name: "Site", rootPath: "/Users/test/Developer/Site", color: .teal,
            approvedCommandsHash: "approved", lastOpenedAt: Date(timeIntervalSince1970: 1_650_000_000),
            isShared: true, modifiedAt: base, remote: remote, opensOn: opensOn)
    }

    @Test func remoteFieldsTravelInARecordAndReplaceTheDefinition() {
        let source = local(remote: gordon, opensOn: .remote)
        let record = source.syncRecord(home: home)
        #expect(record.remote == gordon && record.opensOn == .remote)
        #expect(record.needsRemoteAwareReader)

        var other = local(remote: nil, opensOn: .thisMac)
        other.id = source.id
        var newer = record
        newer.modifiedAt = base.addingTimeInterval(60)
        let merged = ProjectSyncMerge.apply(remote: [source.id: .record(newer)], to: [other], home: home, now: now)
        #expect(merged.first?.remote == gordon)
        #expect(merged.first?.opensOn == .remote)
        #expect(merged.first?.approvedCommandsHash == "approved", "device state stays")
    }

    @Test func recordWithoutRemoteClearsRemote() {
        let existing = local(remote: gordon, opensOn: .remote)
        var record = local(remote: nil, opensOn: .thisMac).syncRecord(home: home)
        record.id = existing.id
        record.modifiedAt = base.addingTimeInterval(60)
        #expect(!record.needsRemoteAwareReader)
        let merged = ProjectSyncMerge.apply(remote: [existing.id: .record(record)], to: [existing], home: home, now: now)
        #expect(merged.first?.remote == nil)
        #expect(merged.first?.opensOn == .thisMac)
    }

    @Test func aThisMacRemoteRecordCarriesNoOpensOn() {
        let record = local(remote: gordon, opensOn: .thisMac).syncRecord(home: home)
        #expect(record.remote == gordon && record.opensOn == nil)
        #expect(record.needsRemoteAwareReader)
    }
}

@MainActor
struct ProjectRemoteSyncGuardTests {
    private func record(remote: ProjectRemote?, opensOn: ProjectOpensOn? = nil) -> ProjectSyncRecord {
        ProjectSyncRecord(
            id: UUID(), name: "Site", rootPath: "~/Developer/Site", color: .violet, symbol: .chip,
            layout: .preset(.twoByTwoGrid), runStartupCommandsOnOpen: true,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000.25), remote: remote, opensOn: opensOn)
    }

    private func backend(_ store: FakeKeyValueStore) -> ICloudKeyValueProjectSyncBackend {
        ICloudKeyValueProjectSyncBackend(store: store, notificationCenter: NotificationCenter(), hasEntitlement: { true }, hasAccount: { true })
    }

    /// What Batty 1.5.x tries, in its order.
    private func legacyDecodes(_ data: Data) -> Bool {
        (try? ICloudKeyValueProjectSyncBackend.decoder.decode(ProjectSyncRecord.self, from: data)) != nil
            || (try? ICloudKeyValueProjectSyncBackend.decoder.decode(ICloudKeyValueProjectSyncBackend.Tombstone.self, from: data)) != nil
    }

    @Test func recordWithoutRemoteIsWrittenAsTodaysBytes() throws {
        let store = FakeKeyValueStore()
        let r = ProjectSyncRecord(
            id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!, name: "Site", rootPath: "~/Developer/Site",
            color: .violet, symbol: .chip, layout: .preset(.singlePane), runStartupCommandsOnOpen: true,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000.25))
        try backend(store).publish(r)
        let data = try #require(store.data(forKey: ICloudKeyValueProjectSyncBackend.key(for: r.id)))
        #expect(String(decoding: data, as: UTF8.self) == Self.bareRecordJSON)
        #expect(legacyDecodes(data))
    }

    /// What `main` (1.5.x) publishes for the record in `recordWithoutRemoteIsWrittenAsTodaysBytes`, generated there.
    private static let bareRecordJSON = #"{"color":6,"id":"22222222-2222-2222-2222-222222222222","layout":{"preset":"singlePane","root":{"pane":{"kind":"terminal","tabs":[{"workingDirectory":"."}]},"type":"pane"}},"modifiedAt":"2023-11-14T22:13:20.250Z","name":"Site","rootPath":"~\/Developer\/Site","runStartupCommandsOnOpen":true,"symbol":"chip"}"#

    @Test func bareRecordFromBatty15RoundTripsByteForByte() throws {
        let input = Data(Self.bareRecordJSON.utf8)
        let record = try ICloudKeyValueProjectSyncBackend.decoder.decode(ProjectSyncRecord.self, from: input)
        #expect(record.remote == nil && record.opensOn == nil)
        #expect(try ICloudKeyValueProjectSyncBackend.encoder.encode(record) == input)
    }

    @Test func remoteRecordIsWrittenInAnEnvelope() throws {
        let store = FakeKeyValueStore()
        let r = record(remote: gordon, opensOn: .remote)
        try backend(store).publish(r)
        let data = try #require(store.data(forKey: ICloudKeyValueProjectSyncBackend.key(for: r.id)))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["remoteAware", "record"])
        #expect(object["remoteAware"] as? Int == 1)
    }

    @Test func envelopeIsSkippedByTheLegacyDecoders() throws {
        let store = FakeKeyValueStore()
        for r in [record(remote: gordon, opensOn: .remote), record(remote: gordon)] {
            try backend(store).publish(r)
            let data = try #require(store.data(forKey: ICloudKeyValueProjectSyncBackend.key(for: r.id)))
            #expect(!legacyDecodes(data))
        }
    }

    @Test func envelopeRoundTripsThroughSnapshot() throws {
        let store = FakeKeyValueStore()
        let b = backend(store)
        let r = record(remote: gordon, opensOn: .remote)
        try b.publish(r)
        #expect(b.snapshot()[r.id] == .record(r))
        #expect(!b.snapshotSkippedEntries)
    }

    @Test func anEnvelopeUnderAnotherKeyIsSkipped() throws {
        let store = FakeKeyValueStore()
        let b = backend(store)
        let r = record(remote: gordon, opensOn: .remote)
        try b.publish(r)
        let data = try #require(store.data(forKey: ICloudKeyValueProjectSyncBackend.key(for: r.id)))
        #expect(ICloudKeyValueProjectSyncBackend.decode(data, id: UUID()) == nil)
    }

    @Test func envelopeCountsAgainstTheValueQuota() {
        let store = FakeKeyValueStore()
        var huge = record(remote: gordon, opensOn: .remote)
        let envelopeOverhead = #"{"record":,"remoteAware":1}"#.utf8.count
        let bare = (try? ICloudKeyValueProjectSyncBackend.encoder.encode(huge).count) ?? 0
        huge.name += String(repeating: "x", count: ICloudKeyValueProjectSyncBackend.maxValueBytes - bare - envelopeOverhead + 1)
        #expect((try? ICloudKeyValueProjectSyncBackend.encoder.encode(huge).count) ?? 0 <= ICloudKeyValueProjectSyncBackend.maxValueBytes,
                "the bare record alone would fit")
        #expect(throws: ProjectSyncError.quotaExceeded(reason: .recordTooLarge)) { try backend(store).publish(huge) }
        #expect(store.writes.isEmpty)
    }

    @Test func olderMacKeepsALocalCopyWhenTheRecordBecomesUnreadable() throws {
        let store = FakeKeyValueStore()
        let center = NotificationCenter()
        let b = ICloudKeyValueProjectSyncBackend(store: store, notificationCenter: center, hasEntitlement: { true }, hasAccount: { true })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("batty-remote-guard-\(UUID().uuidString)/projects.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let projects = ProjectStore(fileURL: url, clock: { Date(timeIntervalSince1970: 1_750_000_000) }, backend: b, home: "/Users/test")
        let mine = Project(name: "Mine", rootPath: "/Users/test/Mine", color: .teal, isShared: true)
        try projects.upsert(mine)
        let key = ICloudKeyValueProjectSyncBackend.key(for: mine.id)
        // A value this build can't read stands in for an envelope on 1.5.x.
        let unreadable = Data(#"{"remoteAware":2,"record":{}}"#.utf8)
        store.seed(unreadable, forKey: key)
        let writesBefore = store.writes.count
        center.post(name: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: store,
                    userInfo: [NSUbiquitousKeyValueStoreChangeReasonKey: NSNumber(value: NSUbiquitousKeyValueStoreServerChange),
                               NSUbiquitousKeyValueStoreChangedKeysKey: [key]])
        #expect(b.snapshotIsAuthoritative)

        projects.mergeRemote()

        #expect(projects.project(id: mine.id)?.isShared == false)
        #expect(projects.project(id: mine.id)?.name == "Mine")
        #expect(store.writes.count == writesBefore, "nothing is published over the newer record")
        #expect(store.data(forKey: key) == unreadable)
    }
}

@MainActor
struct ProjectRemoteApprovalHashTests {
    private func project(remote: ProjectRemote?, opensOn: ProjectOpensOn = .remote) -> Project {
        Project(name: "P", rootPath: "/tmp/p", layout: ProjectLayout(root: .pane(.terminal(tabs: [
            ProjectTab(title: "build", workingDirectory: ".", startupCommand: "./build.sh"),
            ProjectTab(title: nil, workingDirectory: "src", startupCommand: "claude"),
        ]))), remote: remote, opensOn: opensOn)
    }

    @Test func approvalHashIsUnchangedWithoutRemote() {
        #expect(project(remote: nil).startupCommandsHash == "c7328cdec1f2d03bd616c62de28795e8346937d970bb97cc617c2be5122b30cc")
    }

    @Test func approvalHashCoversServerKeyHash() {
        var other = gordon
        other.serverKeyHash = String(pin.reversed())
        #expect(project(remote: gordon).startupCommandsHash != project(remote: other).startupCommandsHash)
        #expect(project(remote: gordon).startupCommandsHash != project(remote: nil).startupCommandsHash)
    }

    @Test func approvalHashCoversRemoteRoot() {
        var other = gordon
        other.rootPath = "~/Developer/Other"
        #expect(project(remote: gordon).startupCommandsHash != project(remote: other).startupCommandsHash)
    }

    @Test func approvalHashCoversOpensOn() {
        #expect(project(remote: gordon, opensOn: .remote).startupCommandsHash != project(remote: gordon, opensOn: .thisMac).startupCommandsHash)
    }

    @Test func approvalHashIgnoresTheServerName() {
        var renamed = gordon
        renamed.serverName = "gordon.local"
        #expect(project(remote: gordon).startupCommandsHash == project(remote: renamed).startupCommandsHash)
    }
}

@MainActor
struct ProjectRemoteValidatorTests {
    private let root = "/projects/app"

    private func validate(_ project: Project, gateOpen: Bool, existing: Set<String> = []) -> ProjectEditorValidation {
        ProjectValidator.validate(
            project, others: [],
            presence: { existing.contains($0) ? .folder : .missing },
            imageState: { _ in .none },
            flags: FeatureFlags(sharedProjectImages: false),
            remoteGateOpen: gateOpen)
    }

    private func project(remote: ProjectRemote? = gordon, opensOn: ProjectOpensOn = .remote) -> Project {
        Project(name: "App", rootPath: root, layout: ProjectLayout(root: .pane(.terminal(tabs: [
            ProjectTab(workingDirectory: "src"),
        ]))), remote: remote, opensOn: opensOn)
    }

    @Test func missingRootIsAWarningWhenOpeningRemotelyWithTheGateOpen() {
        let result = validate(project(), gateOpen: true)
        #expect(result.errors[.root] == nil)
        #expect(result.warnings[.root]?.contains("gordon") == true)
        #expect(result.isValid)
    }

    @Test func missingRootWarnsThatItCantOpenHereWithTheGateClosed() {
        let result = validate(project(), gateOpen: false)
        #expect(result.isValid)
        #expect(result.warnings[.root] == "This folder isn't on this Mac. The Project can't open here until it is.")
    }

    @Test func missingRootWarnsThatItCantOpenHereWhenTheProjectOpensOnThisMac() {
        let result = validate(project(opensOn: .thisMac), gateOpen: true)
        #expect(result.isValid)
        #expect(result.warnings[.root] == "This folder isn't on this Mac. The Project can't open here until it is.")
    }

    @Test func emptyRemoteFolderIsAnError() {
        var remote = gordon
        remote.rootPath = "  "
        let result = validate(project(remote: remote), gateOpen: true, existing: [root, root + "/src"])
        #expect(result.errors[.remoteFolder]?.contains("gordon") == true)
    }

    @Test func tabDirectoriesAreNotCheckedWhenRemote() {
        let remote = validate(project(), gateOpen: true, existing: [root])
        #expect(remote.warnings[.tabDirectory(slot: 0, tab: 0)] == nil)
        let local = validate(project(opensOn: .thisMac), gateOpen: true, existing: [root])
        #expect(local.warnings[.tabDirectory(slot: 0, tab: 0)] != nil, "the fixture's folder is missing, so a local check warns")
    }

    // MARK: - Git Status folders

    private static let missingRepository = "This folder does not exist yet; the Git Status view will not find a repository there."

    private func withRepository(_ path: String, opensOn: ProjectOpensOn = .remote) -> Project {
        Project(name: "App", rootPath: root, layout: ProjectLayout(root: .split(direction: .horizontal, children: [
            .pane(.terminal(tabs: [ProjectTab(workingDirectory: "src")])), .pane(ProjectPane(kind: .gitStatus, repositoryPath: path)),
        ])), remote: gordon, opensOn: opensOn)
    }

    /// The result, and the folders looked for on this Mac.
    private func looked(_ project: Project, gateOpen: Bool = true, viewsReadServers: Bool, existing: Set<String>) -> (result: ProjectEditorValidation, asked: [String]) {
        var asked: [String] = []
        let result = ProjectValidator.validate(
            project, others: [], presence: { asked.append($0); return existing.contains($0) ? .folder : .missing }, imageState: { _ in .none },
            flags: FeatureFlags(sharedProjectImages: false), remoteGateOpen: gateOpen, viewsReadServers: viewsReadServers)
        return (result, asked)
    }

    @Test func aRepositoryOnTheServerIsNotLookedForHere() {
        let (result, asked) = looked(withRepository("repo"), viewsReadServers: true, existing: [root])
        #expect(result.warnings.isEmpty && result.errors.isEmpty)
        #expect(asked == [root])
    }

    @Test func aRepositoryReadHereIsStillChecked() {
        let cases: [(name: String, project: Project, gateOpen: Bool, viewsReadServers: Bool)] = [
            ("Remote Terminals off", withRepository("repo"), false, true),
            ("opens here", withRepository("repo", opensOn: .thisMac), true, true),
            ("views read this Mac", withRepository("repo"), true, false),
        ]
        for c in cases {
            let missing = looked(c.project, gateOpen: c.gateOpen, viewsReadServers: c.viewsReadServers, existing: [root, root + "/src"])
            #expect(missing.result.warnings == [.repository(slot: 1): Self.missingRepository], "\(c.name)")
            let found = looked(c.project, gateOpen: c.gateOpen, viewsReadServers: c.viewsReadServers, existing: [root, root + "/src", root + "/repo"])
            #expect(found.result.warnings.isEmpty, "\(c.name)")
        }
    }

    @Test func aRepositoryOutsideTheRootIsAlwaysAnError() {
        for (gateOpen, opensOn, viewsReadServers) in [(true, .remote, true), (false, .remote, true), (true, .thisMac, true), (true, .remote, false)] as [(Bool, ProjectOpensOn, Bool)] {
            let (result, _) = looked(withRepository("../x", opensOn: opensOn), gateOpen: gateOpen, viewsReadServers: viewsReadServers, existing: [root, root + "/src"])
            #expect(result.errors == [.repository(slot: 1): "This path leaves the Project's root folder."])
        }
    }

    @Test func theRootWarningNamesGitStatusOnlyWhenOneReadsThisMac() {
        let tabsOnly = "This folder isn't on this Mac. Tabs open on gordon."
        #expect(looked(project(), viewsReadServers: false, existing: []).result.warnings == [.root: tabsOnly])
        #expect(looked(withRepository("repo"), viewsReadServers: true, existing: []).result.warnings == [.root: tabsOnly])
        #expect(looked(withRepository("repo"), viewsReadServers: false, existing: []).result.warnings
            == [.root: "This folder isn't on this Mac. Tabs open on gordon; Git Status Panes need the folder here."])
    }
}

@MainActor
struct ProjectRemoteCaptureTests {
    @Test func remoteRelativePathMatchesTildeAndHomeForms() {
        #expect(SessionProjectCapture.remoteRelativePath(of: "~/Developer/Batty/src", in: "~/Developer/Batty") == "src")
        #expect(SessionProjectCapture.remoteRelativePath(of: "/Users/brennan/Developer/Batty/docs/a", in: "~/Developer/Batty") == "docs/a")
        #expect(SessionProjectCapture.remoteRelativePath(of: "/home/b/Developer/Batty", in: "~/Developer/Batty/") == ".")
        #expect(SessionProjectCapture.remoteRelativePath(of: "/srv/app/x", in: "/srv/app") == "x")
        #expect(SessionProjectCapture.remoteRelativePath(of: "/Users/b/Other", in: "~/Developer/Batty") == nil)
    }

    @Test func updateProjectInRemoteFirstSessionKeepsRemoteRelativeFolders() throws {
        let pane = PaneRuntime(tabs: [TabRuntime(workingDirectory: "/tmp", hostBridgeFactory: .disabled)])
        let session = SessionRuntime(tree: SplitTree(root: .leaf(pane)))
        let onGordon = try #require(pane.addRemoteTab(RemoteTabSpec(
            server: RemoteServerRef(pin: pin, name: "gordon"), request: .attach(terminalID: "t1", role: .controller),
            channel: FakeRemoteChannel(), clock: TestClock())))
        onGordon.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .connecting, metadata: TerminalMetadata(workingDirectory: "/Users/b/Developer/Batty/src")))
        _ = try #require(pane.addRemoteTab(RemoteTabSpec(
            server: RemoteServerRef(pin: "ffee", name: "other"), request: .attach(terminalID: "t2", role: .controller),
            channel: FakeRemoteChannel(), clock: TestClock())))
        let capture = SessionProjectCapture.capture(session: session, root: "/tmp", remote: gordon, gitDirectory: { _ in nil })
        let tabs = try #require(capture.layout.panes.first?.tabs)
        #expect(tabs.map(\.workingDirectory) == [".", "src", "."])
        #expect(capture.notes[.tabDirectory(slot: 0, tab: 2)] != nil)
        #expect(capture.notes[.tabDirectory(slot: 0, tab: 1)] == nil)
    }

    @Test func updateProjectCarriesRemoteAndOpensOnFromTheStoredProject() {
        let stored = Project(name: "P", rootPath: "/tmp", remote: gordon, opensOn: .remote)
        let capture = SessionProjectCapture(layout: .preset(.singlePane), rootPath: "/tmp", rootIsFallback: false, color: .blue, notes: [:])
        let draft = capture.updateDraft(of: stored)
        #expect(draft.remote == gordon)
        #expect(draft.opensOn == .remote)
    }
}

@MainActor
struct ProjectRemotePickerTests {
    private func card(servers: [RemoteServerRef]?, opensOn: ProjectOpensOn = .remote) -> ProjectPickerCard {
        let project = Project(name: "Batty", rootPath: "/Users/test/missing", remote: gordon, opensOn: opensOn)
        return ProjectPickerModel(projects: [project], openProjectIDs: [], homeDirectory: "/Users/test", missingRoots: [project.rootPath], remoteServers: servers).cards[0]
    }

    @Test func remoteProjectCardSaysOpensOnServer() {
        let c = card(servers: [RemoteServerRef(pin: pin, name: "gordon-short")])
        #expect(c.opensOnServer == "gordon-short")
        #expect(c.serverIsPaired)
    }

    @Test func unpairedRemoteProjectCardSaysNotPaired() {
        let c = card(servers: [])
        #expect(c.opensOnServer == "gordon")
        #expect(!c.serverIsPaired)
    }

    @Test func remoteProjectCardWithGateClosedKeepsFolderNotFound() {
        let c = card(servers: nil)
        #expect(c.opensOnServer == nil)
        #expect(c.rootIsMissing)
        #expect(card(servers: [RemoteServerRef(pin: pin, name: "g")], opensOn: .thisMac).opensOnServer == nil)
    }
}
