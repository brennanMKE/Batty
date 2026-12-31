// ProjectRemoteModelTests.swift

@testable import BattyHostTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

private let pin = "ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12"
private let gordon = ProjectRemote(serverKeyHash: pin, serverName: "gordon", rootPath: "~/Developer/Batty")

@MainActor
struct ProjectRemoteCodingTests {
    private let validID = "11111111-1111-1111-1111-111111111111"

    private func decode(_ json: String) throws -> Project {
        try ProjectsFile.decoder(home: "/Users/test").decode(Project.self, from: Data(json.utf8))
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

    @Test func theServerOfOneOpenIsNotWritten() throws {
        let plain = Project(name: "P", rootPath: "/tmp/p")
        #expect(try encode(plain.opening(on: gordon)) == encode(plain))
    }

    @Test func hostsRoundTripAndBadOnesDecodeAsNone() throws {
        let hosts = [pin: ProjectHostUse(approvedHash: "h", lastOpenedAt: Date(timeIntervalSince1970: 1_700_000_000)), "aa11": ProjectHostUse()]
        let project = Project(name: "P", rootPath: "/tmp/p", hosts: hosts)
        #expect(try decode(String(decoding: try encode(project), as: UTF8.self)).hosts == hosts)
        let bad = try decode(#"{"id":"\#(validID)","name":"P","rootPath":"/tmp/p","hosts":["x"],"layout":{"root":{"type":"pane","pane":{"kind":"terminal","tabs":[]}}}}"#)
        #expect(bad.hosts.isEmpty && bad.name == "P")
    }

    @Test func aBadRemoteValueKeepsTheProjectAndItsFolder() throws {
        let bad = [
            #""remote":{"serverKeyHash":"","serverName":"g","rootPath":"~"},"#,
            #""remote":{"serverName":"g"},"#,
            #""remote":"gordon","#,
        ]
        for extra in bad {
            let project = try decode(#"{"id":"\#(validID)","name":"P","rootPath":"/tmp/p",\#(extra)"opensOn":"remote","layout":{"root":{"type":"pane","pane":{"kind":"terminal","tabs":[]}}}}"#)
            #expect(project.remote == nil)
            #expect(project.opensOn == .thisMac)
            #expect(project.name == "P" && project.rootPath == "/tmp/p" && project.hosts.isEmpty)
        }
    }

    @Test func anUnknownOpensOnCountsAsThisMac() throws {
        let project = try decode(#"{"id":"\#(validID)","name":"P","rootPath":"/tmp/p","remote":{"serverKeyHash":"\#(pin)","serverName":"gordon","rootPath":"~/x"},"opensOn":"elsewhere","layout":{"root":{"type":"pane","pane":{"kind":"terminal","tabs":[]}}}}"#)
        #expect(project.rootPath == "/tmp/p" && project.remote == nil && project.hosts.isEmpty)
    }

    @Test func opensOnWithoutAServerIsThisMac() {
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

/// The one warning under Folder, whether or not a remote can be used.
@MainActor
struct ProjectFolderWarningTests {
    private let root = "/projects/app"

    @Test func aFolderThatIsNotHereIsAWarningAndNothingBelowItIsLookedFor() {
        let project = Project(name: "App", rootPath: root, layout: ProjectLayout(root: .split(direction: .horizontal, children: [
            .pane(.terminal(tabs: [ProjectTab(workingDirectory: "src")])), .pane(ProjectPane(kind: .gitStatus, repositoryPath: "repo")),
        ])))
        var asked: [String] = []
        let result = ProjectValidator.validate(
            project, others: [], presence: { asked.append($0); return .missing }, imageState: { _ in .none }, flags: FeatureFlags(sharedProjectImages: false))
        #expect(result.isValid && result.warnings == [.root: "This folder isn't on this Mac."])
        #expect(asked == [root])
    }

    @Test func aRepositoryOutsideTheRootIsAnError() {
        let project = Project(name: "App", rootPath: root, layout: ProjectLayout(root: .pane(ProjectPane(kind: .gitStatus, repositoryPath: "../x"))))
        let result = ProjectValidator.validate(project, others: [], presence: { _ in .missing }, imageState: { _ in .none }, flags: FeatureFlags(sharedProjectImages: false))
        #expect(result.errors == [.repository(slot: 0): "This path leaves the Project's root folder."])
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
        let capture = SessionProjectCapture.capture(session: session, root: "/tmp", sessionRemote: gordon, gitDirectory: { _ in nil })
        let tabs = try #require(capture.layout.panes.first?.tabs)
        #expect(tabs.map(\.workingDirectory) == [".", "src", "."])
        #expect(capture.notes[.tabDirectory(slot: 0, tab: 2)] != nil)
        #expect(capture.notes[.tabDirectory(slot: 0, tab: 1)] == nil)
    }
}
