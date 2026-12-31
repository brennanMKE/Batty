// AppXPCServicePaneSplitServerTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import GatewayProtocol
import Testing

/// `pane split --server` through `AppXPCService.perform` (#0874). Process
/// Status builds the server placeholder; Git Status builds a remote Git
/// Status on `GatewayRemoteData.shared`, whose gate is closed under
/// `swift test`, so no data subscription starts.
@MainActor
struct AppXPCServicePaneSplitServerTests {
    static let gordon = GatewayPairedServer(pin: "aa11", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")
    static let gordonRef = RemoteServerRef(pin: "aa11", name: "gordon")

    private let testDefaults = TestDefaults()
    private let store: AppStateStore
    private let session: SessionRuntime

    init(remoteFlags: Bool = true, optIn: Bool = true) {
        let defaults = testDefaults.defaults
        defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let pane = PaneRuntime(tabs: [TabRuntime(workingDirectory: NSHomeDirectory(), hostBridgeFactory: .disabled)])
        session = SessionRuntime(tree: SplitTree(root: .leaf(pane)))
        store = AppStateStore(sessions: [session], preferences: defaults, featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: remoteFlags, remoteViews: remoteFlags))
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults)
        directory.replace(with: [Self.gordon])
        store.remoteServerDirectory = directory
    }

    private var target: UUID { session.tree.allPanes[0].id }

    private func perform(_ request: PaneSplitRequest) async throws -> XPCResponse {
        let service = AppXPCService(store: { [store] in store })
        let requestData = try JSONEncoder().encode(XPCRequest(verb: XPCVerb.paneSplit, payload: try JSONEncoder().encode(request)))
        let responseData: Data = await withCheckedContinuation { continuation in
            service.perform(requestData) { data in
                continuation.resume(returning: data)
            }
        }
        return try JSONDecoder().decode(XPCResponse.self, from: responseData)
    }

    private func tearDown() {
        session.tree.allPanes.forEach { $0.content?.tearDown() }
        testDefaults.tearDown()
    }

    @Test func serverWithTheGateClosedIsRefusedAndCreatesNothing() async throws {
        defer { tearDown() }
        let closed = AppXPCServicePaneSplitServerTests(optIn: false)
        defer { closed.tearDown() }
        let response = try await closed.perform(PaneSplitRequest(paneID: closed.target, direction: .horizontal, kind: .gitStatus, server: "gordon"))
        #expect(response.ok == false)
        #expect(response.error == "Remote Terminals is off; turn it on in Settings › Advanced › Remote Terminals (Preview)")
        #expect(closed.session.tree.allPanes.count == 1)

        let noFlags = AppXPCServicePaneSplitServerTests(remoteFlags: false)
        defer { noFlags.tearDown() }
        let flagResponse = try await noFlags.perform(PaneSplitRequest(paneID: noFlags.target, direction: .horizontal, kind: .gitStatus, server: "gordon"))
        #expect(flagResponse.error == "--server isn't available in this build")
        #expect(noFlags.session.tree.allPanes.count == 1)
    }

    @Test func unknownServerIsRefusedAndCreatesNothing() async throws {
        defer { tearDown() }
        let response = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus, server: "nope"))
        #expect(response.ok == false)
        #expect(response.error == #"no paired server named "nope" (paired: gordon)"#)
        #expect(session.tree.allPanes.count == 1)
    }

    @Test(arguments: [PaneContentKind.terminal, .lmStudioDashboard])
    func serverWithTerminalOrLMStudioIsRefused(kind: PaneContentKind) async throws {
        defer { tearDown() }
        let response = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: kind, server: "gordon"))
        #expect(response.ok == false)
        #expect(response.error == "--server is not valid with --view \(kind.rawValue)")
        #expect(session.tree.allPanes.count == 1)
    }

    @Test func serverWithPidPinsAProcessOnTheServer() async throws {
        defer { tearDown() }
        let response = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .processStatus, viewOptions: ["pid": "42"], server: "gordon"))
        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        let pane = try #require(session.tree.allPanes.first { $0.id == reply.paneID })
        let content = try #require(pane.content as? ProcessStatusPaneContent)
        #expect(content.server == Self.gordonRef)
        #expect(content.target == .pinned(42))
        #expect(pane.source == .server(Self.gordonRef))
    }

    @Test func knownServerCreatesAServerPaneAndEchoesTheName() async throws {
        defer { tearDown() }
        let response = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .processStatus, server: "Gordon"))
        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        #expect(reply.created == true)
        #expect(reply.server == "gordon")
        let pane = try #require(session.tree.allPanes.first { $0.id == reply.paneID })
        #expect(pane.source == .server(Self.gordonRef))
        let content = try #require(pane.content as? ProcessStatusPaneContent)
        #expect(content.server == Self.gordonRef)
        #expect(content.target == nil)
    }

    @Test func uniqueWithServerEchoesTheName() async throws {
        defer { tearDown() }
        let first = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus, unique: true, server: "gordon"))
        let created = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(first.payload))
        #expect(created.created == true)

        let second = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus, unique: true, server: "gordon"))
        let matched = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(second.payload))
        #expect(matched.created == false)
        #expect(matched.paneID == created.paneID)
        #expect(matched.server == "gordon")
        #expect(session.tree.allPanes.count == 2)
    }

    @Test func pathWithServerIsPassedAsSent() async throws {
        defer { tearDown() }
        let response = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus, viewOptions: ["path": "src/app"], server: "gordon"))
        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        let pane = try #require(session.tree.allPanes.first { $0.id == reply.paneID })
        // Never resolved into a local folder: the server's Git Status reads it as sent.
        let content = try #require(pane.content as? GitStatusPaneContent)
        #expect(content.server == Self.gordonRef)
        #expect(content.directoryPath == "src/app")
        #expect(pane.source == .server(Self.gordonRef))
    }

    @Test func requestWithoutServerHasNoServerInTheReply() async throws {
        defer { tearDown() }
        let response = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus, viewOptions: ["path": NSTemporaryDirectory()]))
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        #expect(reply.server == nil)
        #expect(session.tree.allPanes.first { $0.id == reply.paneID }?.source == .thisMac)
    }

    // MARK: Inherited from a remote Tab (#0878)

    @discardableResult
    private func addRemoteTab(folder: String = "/srv/repo", server: RemoteServerRef = Self.gordonRef) throws -> TabRuntime {
        let spec = RemoteTabSpec(server: server, request: .create(workingDirectory: folder, command: nil, labels: [:]),
                                 channel: FakeRemoteChannel(), clock: TestClock())
        return try #require(session.tree.allPanes[0].addRemoteTab(spec))
    }

    @Test func gitStatusSplitFromARemoteTabReadsItsServerWithTheGateOpen() async throws {
        defer { tearDown() }
        try addRemoteTab()
        let response = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus))
        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        #expect(reply.server == "gordon")
        let pane = try #require(session.tree.allPanes.first { $0.id == reply.paneID })
        #expect(pane.source == .server(Self.gordonRef))
        let content = try #require(pane.content as? GitStatusPaneContent)
        #expect(content.server == Self.gordonRef)
        #expect(content.directoryPath == "/srv/repo")
    }

    @Test func gitStatusSplitFromARemoteTabWithTheGateClosedKeepsThePlaceholder() async throws {
        defer { tearDown() }
        let closed = AppXPCServicePaneSplitServerTests(optIn: false)
        defer { closed.tearDown() }
        try closed.addRemoteTab()
        let response = try await closed.perform(PaneSplitRequest(paneID: closed.target, direction: .horizontal, kind: .gitStatus))
        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        #expect(reply.server == nil)
        let pane = try #require(closed.session.tree.allPanes.first { $0.id == reply.paneID })
        #expect(pane.source == .thisMac)
        #expect((pane.content as? RemoteViewUnavailablePaneContent)?.server == Self.gordonRef)
    }

    @Test func uniqueGitStatusFromARemoteTabFindsTheServerPaneItMade() async throws {
        defer { tearDown() }
        try addRemoteTab()
        let first = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus, unique: true))
        let created = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(first.payload))
        #expect(created.created == true)
        #expect(created.server == "gordon")

        let second = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus, unique: true))
        let matched = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(second.payload))
        #expect(matched.created == false)
        #expect(matched.paneID == created.paneID)
        #expect(matched.server == "gordon")
        #expect(session.tree.allPanes.count == 2)
    }

    @Test func uniqueGitStatusFromALocalTabStillMatchesThisMac() async throws {
        defer { tearDown() }
        let path = NSTemporaryDirectory()
        let first = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus, viewOptions: ["path": path], unique: true))
        let created = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(first.payload))
        #expect(created.created == true)
        #expect(created.server == nil)

        // A server Git Status in the same Session doesn't count for a local request.
        _ = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus, server: "gordon"))
        let second = try await perform(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus, viewOptions: ["path": path], unique: true))
        let matched = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(second.payload))
        #expect(matched.created == false)
        #expect(matched.paneID == created.paneID)
        #expect(matched.server == nil)
        #expect(session.tree.allPanes.count == 3)
    }

    // MARK: Process Status and System Metrics from a remote Tab (#0875)

    private func split(_ kind: PaneContentKind, in suite: AppXPCServicePaneSplitServerTests? = nil, viewOptions: [String: String]? = nil,
                       unique: Bool? = nil) async throws -> (PaneSplitReply, PaneRuntime) {
        let suite = suite ?? self
        let response = try await suite.perform(PaneSplitRequest(paneID: suite.target, direction: .horizontal, kind: kind, viewOptions: viewOptions, unique: unique))
        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        let pane = try #require(suite.session.tree.allPanes.first { $0.id == reply.paneID })
        return (reply, pane)
    }

    @Test func processStatusSplitFromARemoteTabFollowsItsTerminalOnTheServer() async throws {
        defer { tearDown() }
        let remote = try addRemoteTab()
        let (reply, pane) = try await split(.processStatus)
        #expect(reply.server == "gordon")
        #expect(pane.source == .server(Self.gordonRef))
        let content = try #require(pane.content as? ProcessStatusPaneContent)
        #expect(content.server == Self.gordonRef)
        #expect(content.target == .followingTab(remote.id))
    }

    @Test func systemMetricsSplitFromARemoteTabReadsItsServer() async throws {
        defer { tearDown() }
        try addRemoteTab()
        let (reply, pane) = try await split(.systemMetrics)
        #expect(reply.server == "gordon")
        #expect(pane.source == .server(Self.gordonRef))
        #expect((pane.content as? SystemMetricsPaneContent)?.server == Self.gordonRef)
    }

    @Test(arguments: [PaneContentKind.processStatus, .systemMetrics])
    func processStatusAndSystemMetricsFromARemoteTabWithTheGateClosedStayOff(kind: PaneContentKind) async throws {
        defer { tearDown() }
        let closed = AppXPCServicePaneSplitServerTests(optIn: false)
        defer { closed.tearDown() }
        try closed.addRemoteTab()
        let (reply, pane) = try await split(kind, in: closed)
        #expect(reply.server == nil)
        #expect(pane.source == .thisMac)
        if kind == .processStatus {
            #expect((pane.content as? RemoteViewUnavailablePaneContent)?.server == Self.gordonRef)
        } else {
            #expect((pane.content as? SystemMetricsPaneContent)?.server == nil)
        }
    }

    @Test func processStatusWithAPidFromARemoteTabStaysOnThisMac() async throws {
        defer { tearDown() }
        try addRemoteTab()
        let (reply, pane) = try await split(.processStatus, viewOptions: ["pid": "42"])
        #expect(reply.server == nil)
        #expect(pane.source == .thisMac)
        let content = try #require(pane.content as? ProcessStatusPaneContent)
        #expect(content.server == nil)
        #expect(content.target == .pinned(42))
    }

    @Test(arguments: [PaneContentKind.processStatus, .systemMetrics])
    func uniqueProcessStatusAndSystemMetricsFromARemoteTabFindTheServerPaneTheyMade(kind: PaneContentKind) async throws {
        defer { tearDown() }
        try addRemoteTab()
        let (created, _) = try await split(kind, unique: true)
        #expect(created.created == true)
        #expect(created.server == "gordon")

        let (matched, _) = try await split(kind, unique: true)
        #expect(matched.created == false)
        #expect(matched.paneID == created.paneID)
        #expect(matched.server == "gordon")
        #expect(session.tree.allPanes.count == 2)
    }

    @Test func viewSplitFromATabOnAnUnpairedServerStillReadsThatServer() async throws {
        defer { tearDown() }
        let hal = RemoteServerRef(pin: "cc33", name: "hal")
        try addRemoteTab(server: hal)
        let (reply, pane) = try await split(.systemMetrics)
        #expect(reply.server == "hal")
        #expect(pane.source == .server(hal))
        #expect((pane.content as? SystemMetricsPaneContent)?.server == hal)
    }
}
