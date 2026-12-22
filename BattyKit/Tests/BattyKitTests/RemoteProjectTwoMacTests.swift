// RemoteProjectTwoMacTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Two Macs sharing a Project that opens on one Belfry server, on the same or
/// different Batty versions (#1023). Whatever happens to the Tab ids, a
/// startup command never runs beside an earlier run of it, and no Tab shows
/// another Tab's terminal.
@MainActor
struct RemoteProjectTwoMacTests {
    typealias World = RemoteProjectTabIdentityTests.World

    static let home = "/Users/test"
    static let commands = ["A": "serve a", "B": "serve b", "C": "serve c"]
    static let panes: [ProjectPane] = [
        .terminal(tabs: ["A", "B", "C"].map { ProjectTab(title: $0, startupCommand: commands[$0]) }), ProjectPane(kind: .systemMetrics),
    ]

    /// One Mac on this version, with its own key, records and Projects.
    @MainActor
    final class Mac {
        let w: World
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        private(set) var session: SessionRuntime?

        init(_ host: StatefulRemoteHost, _ device: TerminalCreator, panes: [ProjectPane] = RemoteProjectTwoMacTests.panes) throws {
            w = try World(panes, host: host, device: device, backend: backend)
        }

        func tearDown() { w.tearDown() }

        var ids: [UUID] { get throws { try w.stored().layout.tabIDs } }

        /// The Project as iCloud delivers it from this Mac.
        func record() throws -> ProjectSyncRecord {
            var project = try w.stored()
            project.isShared = true
            return try RemoteProjectTwoMacTests.delivered(project.syncRecord(home: RemoteProjectTwoMacTests.home))
        }

        /// Merges `record`, which makes it the Project this Mac opens.
        func receive(_ record: ProjectSyncRecord) throws {
            backend.receive([record.id: .record(record)])
            w.projects.mergeRemote()
            w.f.project = try #require(w.projects.project(id: record.id))
        }

        /// Opens the Project, first closing the last Session of it, and
        /// returns each Tab's terminal and the Tabs whose command is typed.
        func open() async throws -> (terminals: [String: String], typed: Set<String>) {
            if let session { w.f.store.removeSession(id: session.id) }
            let session = try w.f.open()
            self.session = session
            w.f.store.armStartupCommands(of: try w.stored(), in: session)
            try w.f.window(of: session).selectedSessionID = session.id
            let terminals = await w.attach(session)
            var typed = Set<String>()
            for tab in session.tree.allPanes.flatMap(\.tabs) {
                guard let remote = tab.remote else { continue }
                await awaitTerminalStatePublish { remote.slotResolution != nil }
                if tab.terminalDelegate.hasPendingStartupCommandForTesting { typed.insert(tab.titleOverride ?? "?") }
            }
            return (terminals, typed)
        }

        var resolutions: [SlotResolution?] {
            session?.tree.allPanes.flatMap(\.tabs).compactMap(\.remoteBridge).map(\.snapshot.slotResolution) ?? []
        }

        /// As a relaunch leaves a Session saved before Tabs had ids.
        func dropLiveIDs() {
            for tab in session?.tree.allPanes.flatMap(\.tabs) ?? [] { tab.projectTab = nil }
        }
    }

    static func delivered(_ record: ProjectSyncRecord) throws -> ProjectSyncRecord {
        let data = try ICloudKeyValueProjectSyncBackend.encoder.encode(record)
        guard case .record(let delivered)? = ICloudKeyValueProjectSyncBackend.decode(data, id: record.id) else { throw CocoaError(.coderReadCorrupt) }
        return delivered
    }

    /// `record` after a save elsewhere, `seconds` later. `keepsIDs` false is
    /// an older version's save.
    static func edited(_ record: ProjectSyncRecord, after seconds: TimeInterval = 100, keepsIDs: Bool = false, _ edit: (inout ProjectSyncRecord) -> Void = { _ in }) throws -> ProjectSyncRecord {
        var record = record
        if !keepsIDs { record.layout = record.layout.removingTabIDs }
        edit(&record)
        record.modifiedAt = (record.modifiedAt ?? .now).addingTimeInterval(seconds)
        return try delivered(record)
    }

    static func withNewIDs(_ record: ProjectSyncRecord) throws -> ProjectSyncRecord {
        try edited(record, keepsIDs: true) { $0.layout = $0.layout.removingTabIDs.fillingTabIDs() }
    }

    // MARK: - Both on this version

    /// Whatever gave the Tabs new ids elsewhere, this Mac's terminals still
    /// run the commands.
    @Test func replacedTabIDsNeverRunACommandTwice() async throws {
        let host = StatefulRemoteHost()
        let mac = try Mac(host, StatefulRemoteHost.mac)
        defer { mac.tearDown() }
        let first = try await mac.open()
        #expect(first.typed == ["A", "B", "C"])
        try mac.receive(Self.withNewIDs(mac.record()))
        let second = try await mac.open()
        #expect(second.typed.isEmpty)
        #expect(mac.resolutions.allSatisfy { $0 == .createdBesideEarlier(own: true) })
        #expect(Set(second.terminals.values).isDisjoint(with: first.terminals.values))
        #expect(host.all.count == 6, "the earlier three still run")
        // From here on the new ids name the new terminals.
        let third = try await mac.open()
        #expect(third.terminals == second.terminals && third.typed.isEmpty)
    }

    /// The other Mac updates from a Session restored without ids.
    @Test func updateFromASessionWithoutIDsKeepsThemOnBothMacs() async throws {
        let host = StatefulRemoteHost()
        let b = try Mac(host, StatefulRemoteHost.mac), a = try Mac(host, StatefulRemoteHost.otherMac)
        defer { a.tearDown(); b.tearDown() }
        let started = try await b.open()
        try a.receive(Self.edited(b.record(), keepsIDs: true))
        let ids = try a.ids
        #expect(try await a.open().terminals == started.terminals, "observed there")
        a.dropLiveIDs()
        try await a.w.update(try #require(a.session))
        #expect(try a.ids == ids)
        try b.receive(Self.edited(a.record(), after: 1000, keepsIDs: true))
        let reopened = try await b.open()
        #expect(reopened.terminals == started.terminals && reopened.typed.isEmpty)
        #expect(host.all.count == 3)
    }

    // MARK: - One old, one new, and updated one at a time

    /// A updates, B edits the color on the older
    /// version, then B updates. Their ids differ until one of them saves.
    @Test func macsUpdatedOneAtATimeWithAnEditBetweenNeverRunACommandTwice() async throws {
        let host = StatefulRemoteHost()
        let a = try Mac(host, StatefulRemoteHost.mac), b = try Mac(host, StatefulRemoteHost.otherMac)
        defer { a.tearDown(); b.tearDown() }
        let beforeUpdate = try Self.edited(a.record())
        try a.receive(beforeUpdate)
        let started = try await a.open()
        let byOldB = try Self.edited(beforeUpdate) { $0.color = .violet }
        try a.receive(byOldB)
        // B's first load on this version: it never had ids.
        try b.receive(byOldB)
        let onB = try await b.open()
        #expect(onB.typed.isEmpty, "A's terminals still run the commands")
        for (title, terminal) in started.terminals { #expect(onB.terminals.allSatisfy { $0.key == title || $0.value != terminal }) }
        let onA = try await a.open()
        #expect(onA.terminals == started.terminals && onA.typed.isEmpty)
        // B saves: A takes B's ids.
        try a.receive(Self.edited(b.record(), keepsIDs: true))
        let after = try await a.open()
        #expect(after.typed.isEmpty)
        for (title, terminal) in started.terminals { #expect(after.terminals.allSatisfy { $0.key == title || $0.value != terminal }) }
        #expect(try a.ids == b.ids)
    }

    /// A on this version, B on the older one, which reorders and saves.
    @Test func reorderOnAnOlderMacKeepsEachTabsTerminal() async throws {
        let host = StatefulRemoteHost()
        let mac = try Mac(host, StatefulRemoteHost.mac)
        defer { mac.tearDown() }
        let started = try await mac.open()
        try mac.receive(Self.edited(mac.record()) { record in
            record.layout.root = record.layout.root.mappingPanes { slot, pane in
                var pane = pane
                if slot == 0 { pane.tabs.reverse() }
                return pane
            }
        })
        let reopened = try await mac.open()
        #expect(reopened.terminals == started.terminals && reopened.typed.isEmpty)
        #expect(host.all.count == 3)
    }

    /// The older Mac renames a Tab and changes another's command: neither is
    /// clearly the Tab it was, so each gets a new shell and nothing runs twice.
    @Test func editOnAnOlderMacNeverRunsAChangedTabBesideItsEarlierRun() async throws {
        let host = StatefulRemoteHost()
        let mac = try Mac(host, StatefulRemoteHost.mac)
        defer { mac.tearDown() }
        let started = try await mac.open()
        try mac.receive(Self.edited(mac.record()) { record in
            record.layout.root = record.layout.root.mappingPanes { slot, pane in
                var pane = pane
                guard slot == 0 else { return pane }
                pane.tabs[0].title = "A2"
                pane.tabs[1].startupCommand = "serve b --fast"
                return pane
            }
        })
        let reopened = try await mac.open()
        #expect(reopened.typed.isEmpty)
        #expect(reopened.terminals["C"] == started.terminals["C"])
        #expect(Set([reopened.terminals["A2"], reopened.terminals["B"]]).isDisjoint(with: started.terminals.values.map(Optional.some)))
    }

    /// The older Mac's terminals have only positions. This Mac watches the
    /// ones it can be sure of, and runs no command while it isn't sure.
    @Test(arguments: [true, false]) func anOlderMacsTerminalsAreWatchedOrHoldTheCommands(sure: Bool) async throws {
        let host = StatefulRemoteHost()
        let mac = try Mac(host, StatefulRemoteHost.mac)
        defer { mac.tearDown() }
        for (index, title) in ["A", "B", "C"].enumerated() {
            host.seed("old\(title)", project: mac.w.f.project.id, slot: "0.\(index)", title: title, creator: StatefulRemoteHost.otherMac,
                      created: sure ? .distantFuture : .distantPast)
        }
        let opened = try await mac.open()
        #expect(opened.typed.isEmpty)
        #expect((opened.terminals == ["A": "oldA", "B": "oldB", "C": "oldC"]) == sure)
        #expect(mac.resolutions.allSatisfy { $0 == (sure ? .observing : .createdBesideEarlier(own: false)) })
    }

    // MARK: - What still runs, and what is written

    @Test func commandRunsAgainOnceItsTerminalEnded() async throws {
        let host = StatefulRemoteHost()
        let mac = try Mac(host, StatefulRemoteHost.mac)
        defer { mac.tearDown() }
        let started = try await mac.open()
        host.exit(try #require(started.terminals["B"]))
        let reopened = try await mac.open()
        #expect(reopened.typed == ["B"])
        #expect(reopened.terminals["A"] == started.terminals["A"] && reopened.terminals["C"] == started.terminals["C"])
    }

    @Test func mergingAndOpeningNeverPublishOrRestamp() async throws {
        let host = StatefulRemoteHost()
        let mac = try Mac(host, StatefulRemoteHost.mac)
        defer { mac.tearDown() }
        _ = try await mac.open()
        for keepsIDs in [false, true] {
            let record = try Self.edited(mac.record(), keepsIDs: keepsIDs) { $0.color = keepsIDs ? .violet : .orange }
            try mac.receive(record)
            _ = try await mac.open()
            let stored = try mac.w.stored()
            #expect(stored.modifiedAt == record.modifiedAt)
            #expect(stored.color == record.color)
            #expect(stored.layout.removingTabIDs == record.layout.removingTabIDs)
        }
        #expect(mac.backend.calls.isEmpty)
    }
}
