// HostLayoutDamageTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import HostProtocol
import Testing

/// One bad value in `terminal-layout.json` costs only what it belongs to
/// (#1099), and never turns a remote Tab or a view Pane into a local shell.
@MainActor
struct HostLayoutDamageTests {
    private typealias Layout = HostLayoutSnapshot

    private static func terminal(_ id: UUID = UUID(), tabs: [Layout.Tab]) -> Layout.Pane {
        Layout.Pane(id: id, isHidden: false, activeTabID: tabs.first?.id, tabs: tabs)
    }

    private static func session(_ title: String, _ layout: Layout.Node) -> Layout.Session {
        Layout.Session(id: UUID(), title: title, titleOverride: true, colorIndex: 3, colorOverride: true, notificationsMuted: true, isPaneListExpanded: true, focusedPaneID: layout.panes.first?.id, layout: layout)
    }

    private static func remoteTab() -> Layout.Tab {
        Layout.Tab(id: UUID(), remote: Layout.RemoteTab(serverPin: "aa11bb22cc33dd44", terminalID: "t1", role: "controller", runMember: Layout.RemoteTab.RunMember(slot: "a", added: true)))
    }

    /// Every optional field set somewhere, in the shape `capture` writes.
    private struct Fixture {
        let full: Layout.Session, remoteOnly: Layout.Session, plain: Layout.Session, placeholder: Layout.Session
        let snapshot: Layout

        init() {
            let background = TerminalBackgroundSettings(imagePath: nil, imageOpacity: 0.3, terminalOpacity: 0.8, opacityAffectsCells: true)
            let seed = Layout.Seed(slot: 1, tab: 0, value: background, imageRemoved: true)
            let local = Layout.Tab(id: UUID(), titleOverride: "build", workingDirectory: "/tmp/work", background: background, projectSeed: seed, startup: Layout.Startup(command: "make", unsure: nil),
                                   unopenedFolder: UnopenedProjectFolder(root: "/tmp", relative: "work", problem: .shellElsewhere("/x"), openedAt: "/tmp"), openedByAgent: true,
                                   command: Layout.Command(state: .exited, typed: true, startedAt: Date(timeIntervalSinceReferenceDate: 1), endedAt: Date(timeIntervalSinceReferenceDate: 2), durationNanos: 3, exitCode: 4, pid: 5))
            var terminals = terminal(tabs: [local, Layout.Tab(id: UUID())])
            terminals.background = background
            terminals.projectSeed = seed
            let view = Layout.Pane(id: UUID(), isHidden: true, activeTabID: nil, tabs: [], kind: PaneContentKind.processStatus.rawValue, gitStatusPath: "/tmp", processTarget: Layout.ProcessTarget(name: "make"), metricsSort: Layout.MetricsSort(field: "cpu", ascending: true, ranking: "CPU"), metricsShowsAllProcesses: true, logsPredicate: "p", logsLevel: "debug")
            func fullSession(_ layout: Layout.Node) -> Layout.Session {
                var session = session("Full", layout)
                session.id = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
                session.projectID = UUID(uuidString: "21111111-2222-4333-8444-555555555555")
                session.projectSymbol = "star"
                session.projectSymbolName = "star.fill"
                session.projectImagePending = true
                session.themeOverride = ThemePair(dark: "Dark One", light: "Light One")
                session.background = background
                session.reminder = Layout.Reminder(id: UUID(uuidString: "31111111-2222-4333-8444-555555555555"), createdAt: Date(timeIntervalSince1970: 1), instant: Date(timeIntervalSince1970: 2), wallClock: nil, note: "n")
                session.appearancePicked = true
                session.pickedSymbolName = "leaf"
                session.remoteServerPin = "aa"
                session.remoteServerName = "gordon"
                session.remoteRoot = "~/x"
                session.landedServerPin = "bb"
                session.landedServerName = "here"
                session.landedRoot = "/tmp/here"
                session.chosenSymbolName = "bolt"
                session.formerProjectLook = 3
                return session
            }
            let split = UUID()
            let full = fullSession(.split(id: split, direction: .vertical, ratio: 0.25, first: .pane(terminals), second: .pane(view)))
            let plain = session("Plain", .pane(terminal(tabs: [Layout.Tab(id: UUID(), titleOverride: "keep")])))
            let remoteView = Layout.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [], kind: Layout.remoteViewKind, remoteView: Layout.RemoteView(serverPin: "aa11bb22cc33dd44", kind: PaneContentKind.gitStatus.rawValue))
            let remoteOnly = session("Remote", .split(id: UUID(), direction: .horizontal, ratio: 0.5, first: .pane(terminal(tabs: [remoteTab()])), second: .pane(remoteView)))
            let beside = terminal(tabs: [Layout.Tab(id: UUID())])
            let unavailable = Layout.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [], kind: PaneContentKind.unavailable.rawValue, storedPane: #"{"kind":"future-view"}"#)
            let placeholder = session("Placeholder", .split(id: UUID(), direction: .vertical, ratio: 0.4, first: .pane(beside), second: .pane(unavailable)))
            var withoutPlaceholder = placeholder
            withoutPlaceholder.layout = .pane(beside)
            let window = UUID(), frame = Layout.Rect(x: 1, y: 2, width: 300, height: 400)
            func windows(_ sessions: [Layout.Session]) -> [Layout.Window] {
                [Layout.Window(id: window, frame: frame, sessions: sessions, selectedSessionID: plain.id)]
            }
            self.full = full
            self.plain = plain
            self.remoteOnly = remoteOnly
            self.placeholder = placeholder
            snapshot = Layout(
                windows: windows([fullSession(.pane(terminals)), plain, withoutPlaceholder]),
                windowsWithViews: windows([full, plain, withoutPlaceholder]),
                windowsWithRemote: windows([full, remoteOnly, plain, withoutPlaceholder]),
                windowsWithAllPanes: windows([full, remoteOnly, plain, placeholder]),
                projectBases: [full.id.uuidString: "{}"],
                unread: Layout.Unread(
                    bells: [Layout.Bell(id: UUID(), tabID: full.layout.panes.flatMap(\.tabs)[0].id, timestamp: Date(timeIntervalSinceReferenceDate: 200),
                                        firstOccurrenceAt: Date(timeIntervalSinceReferenceDate: 100), message: "m", summary: "s", source: "osc", repeatCount: 2)],
                    reminders: [Layout.DueReminder(id: UUID(), sessionID: full.id, note: "n", createdAt: Date(timeIntervalSinceReferenceDate: 1),
                                                   dueAt: Date(timeIntervalSinceReferenceDate: 2), firedAt: Date(timeIntervalSinceReferenceDate: 3),
                                                   requesterName: "cameron", requesterPin: "aa11")]),
                sessionsLackingTabs: [full.id.uuidString],
                projectRuns: [full.id.uuidString: Layout.ProjectRun(serverPin: "aa11", projectID: "21111111-2222-4333-8444-555555555555", runID: "r", folder: "~/x", closed: ["t9"], unsent: "[]", rearranged: true, pendingImages: [local.id.uuidString: .custom(digest: String(repeating: "a", count: 64), name: "A")])],
                pendingImages: [full.id.uuidString: [local.id.uuidString: .custom(digest: String(repeating: "b", count: 64), name: "B")]]
            )
        }
    }

    // MARK: JSON surgery

    private enum Step: Hashable { case key(String), index(Int) }

    private static func json(_ snapshot: Layout) throws -> Any {
        try JSONSerialization.jsonObject(with: try snapshot.encoded())
    }

    private static func load(_ object: Any) throws -> HostLayoutFile.Loaded {
        Layout.load(try JSONSerialization.data(withJSONObject: object))
    }

    private static func paths(_ value: Any) -> [[Step]] {
        if let object = value as? [String: Any] {
            return object.keys.sorted().flatMap { key in [[Step.key(key)]] + paths(object[key]!).map { [.key(key)] + $0 } }
        }
        if let array = value as? [Any] {
            return array.indices.flatMap { index in [[Step.index(index)]] + paths(array[index]).map { [.index(index)] + $0 } }
        }
        return []
    }

    private static func value(_ root: Any, at path: ArraySlice<Step>) -> Any {
        guard let step = path.first else { return root }
        switch step {
        case .key(let key): return value((root as! [String: Any])[key]!, at: path.dropFirst())
        case .index(let index): return value((root as! [Any])[index], at: path.dropFirst())
        }
    }

    private static func setting(_ root: Any, at path: ArraySlice<Step>, to new: Any?) -> Any {
        guard let step = path.first else { return new as Any }
        switch step {
        case .key(let key):
            var object = root as! [String: Any]
            object[key] = path.count == 1 ? new : setting(object[key]!, at: path.dropFirst(), to: new)
            return object
        case .index(let index):
            var array = root as! [Any]
            array[index] = setting(array[index], at: path.dropFirst(), to: new)
            return array
        }
    }

    private static func copy(_ name: String, _ steps: Step...) -> [Step] { [.key(name)] + steps }

    private static func snapshot(_ loaded: HostLayoutFile.Loaded) -> Layout? {
        guard case .loaded(let snapshot, _) = loaded else { return nil }
        return snapshot
    }

    // MARK: Tests

    @Test func oneBadValueInTheLayoutDoesNotCostEveryTerminal() throws {
        let file = HostLayoutFile(url: TestTemporaryDirectory.directory("layout-damage").appendingPathComponent(HostLayoutFile.fileName))
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let store = AppStateStore()
        store.windows[0].addSession(title: "Second")
        let tabs = store.windows[0].sessions.flatMap { $0.tree.allPanes.flatMap { $0.tabs.map(\.id) } }
        #expect(HostSessionPersistence(file: file, gate: { true }).persist(store: store))
        let original = try String(contentsOf: file.url, encoding: .utf8)
        let range = try #require(original.range(of: "\"colorIndex\":"))
        let bad = original.replacingCharacters(in: range, with: "\"colorIndex\":null,\"x\":")
        try file.write(Data(bad.utf8))
        let snapshot = try #require(HostSessionPersistence.launchSnapshot(file: file, gateOn: true))
        #expect(snapshot.allTabIDs == tabs)
        let plan = HostRestorePlanner.plan(restoredTabIDs: snapshot.allTabIDs, restoredPaneIDs: Set(snapshot.terminalPaneIDs), sessions: tabs.map { HostSessionInfo(id: $0, pid: 9, cols: 80, rows: 24, createdAt: Date(), state: .running) })
        #expect(Set(plan.claimed) == Set(tabs))
        #expect(HostSessionPersistence(file: file, gate: { true }).persist(store: AppStateStore()))
        let names = try FileManager.default.contentsOfDirectory(atPath: file.url.deletingLastPathComponent().path)
        #expect(names.count == 2)
        #expect(try String(contentsOf: try #require(file.setAsideFiles().first), encoding: .utf8) == bad)
    }

    /// The decoder is written by hand, so a new field it doesn't read would
    /// be lost without a compile error. Set each new field in the fixture.
    @Test func theFixtureSetsEveryFieldAndAllAreRead() throws {
        /// Optional fields that no value in `values` sets.
        func unset(_ values: [Any]) -> Set<String> {
            var optional: Set<String> = [], set: Set<String> = []
            for (name, value) in values.flatMap({ Mirror(reflecting: $0).children }) {
                let mirror = Mirror(reflecting: value)
                guard let name, mirror.displayStyle == .optional else { continue }
                optional.insert(name)
                if !mirror.children.isEmpty { set.insert(name) }
            }
            return optional.subtracting(set)
        }
        let fixture = Fixture()
        let windows = try #require(fixture.snapshot.windowsWithAllPanes)
        let panes = windows.flatMap(\.sessions).flatMap(\.layout.panes)
        #expect(unset([fixture.snapshot]) == [])
        #expect(unset(windows) == [])
        #expect(unset([fixture.full]) == [])
        #expect(unset(panes) == [])
        #expect(unset((fixture.snapshot.projectRuns ?? [:]).values.map { $0 }) == [])
        #expect(unset(panes.flatMap(\.tabs)) == [])
        #expect(unset(panes.flatMap(\.tabs).compactMap(\.command)) == [])
        #expect(unset(fixture.snapshot.unread?.bells ?? []) == [])
        #expect(unset(fixture.snapshot.unread?.reminders ?? []) == [])
        #expect(Layout.load(try fixture.snapshot.encoded()) == .loaded(fixture.snapshot, losses: 0))
    }

    /// Every value in the fullest copy, set to null and then to a wrong type.
    @Test func eachFieldSetToNullCostsOnlyThatField() throws {
        let fixture = Fixture()
        let root = try Self.json(fixture.snapshot)
        #expect(try Self.load(root) == .loaded(fixture.snapshot, losses: 0))
        let original = try #require(fixture.snapshot.windowsWithAllPanes)
        let panes = original.flatMap(\.sessions).flatMap(\.layout.panes)
        let viewPanes = Set(panes.filter { $0.kind != nil }.map(\.id))
        let remotePanes = Set(panes.filter(\.isAllRemote).map(\.id))
        let remoteTabs = Set(panes.flatMap(\.tabs).filter(\.isRemote).map(\.id))
        let all = Self.paths(root).filter { $0.first == .key("windowsWithAllPanes") }
        #expect(all.count > 100)

        for path in all {
            let old = Self.value(root, at: path[...])
            let wrong: Any = old is String || old is [Any] || old is [String: Any] ? 42 : "wrong"
            for new in [NSNull(), wrong] {
                let damaged = Self.setting(root, at: path[...], to: new)
                guard let read = Self.snapshot(try Self.load(damaged)) else {
                    Issue.record("\(path) = \(new): nothing was read")
                    continue
                }
                for pane in read.restorable.flatMap(\.sessions).flatMap(\.layout.panes) {
                    #expect(!viewPanes.contains(pane.id) || pane.kind != nil, "\(path) = \(new): a view Pane became a terminal")
                    #expect(!remotePanes.contains(pane.id) || !pane.tabs.isEmpty, "\(path) = \(new): a remote Pane would open a shell")
                    #expect(pane.tabs.allSatisfy { !remoteTabs.contains($0.id) || $0.isRemote }, "\(path) = \(new): a remote Tab became local")
                }
                // windowsWithAllPanes[0].sessions[n]…
                guard path.count >= 4, case .index(let hit) = path[3] else { continue }
                let sessions = read.restorable.flatMap(\.sessions)
                for (index, session) in original[0].sessions.enumerated() where index != hit {
                    #expect(sessions.first { $0.id == session.id } == session, "\(path) = \(new): it cost another Session")
                }
                #expect(read.restorable.map(\.id) == original.map(\.id))
                guard path.count >= 5, case .key(let field) = path[4], field != "id", field != "layout" else { continue }
                let session = try #require(sessions.first { $0.id == original[0].sessions[hit].id }, "\(path) = \(new): it cost the Session")
                #expect(session.layout == original[0].sessions[hit].layout, "\(path) = \(new)")
            }
        }
    }

    private func terminalsOnly(_ layout: Layout.Node, _ other: Layout.Session = session("Other", .pane(terminal(tabs: [Layout.Tab(id: UUID())])))) -> Layout {
        Layout(windows: [Layout.Window(id: UUID(), sessions: [Self.session("Hit", layout), other])])
    }

    private static let hitLayout: [Step] = [.key("windows"), .index(0), .key("sessions"), .index(0), .key("layout")]

    @Test func badTabPaneOrSessionCostsOnlyItself() throws {
        let tabs = [Layout.Tab(id: UUID()), Layout.Tab(id: UUID())]
        let second = Self.terminal(tabs: [Layout.Tab(id: UUID())])
        let snapshot = terminalsOnly(.split(id: UUID(), direction: .vertical, ratio: 0.3, first: .pane(Self.terminal(tabs: tabs)), second: .pane(second)))
        let root = try Self.json(snapshot)
        let firstPane = Self.hitLayout + [.key("split"), .key("first"), .key("pane"), .key("_0")]

        let tab = try #require(Self.snapshot(try Self.load(Self.setting(root, at: (firstPane + [.key("tabs"), .index(0), .key("id")])[...], to: "no"))))
        #expect(tab.windows[0].sessions[0].layout.panes.map { $0.tabs.map(\.id) } == [[tabs[1].id], second.tabs.map(\.id)])
        #expect(tab.windows[0].sessions[1] == snapshot.windows[0].sessions[1])

        let pane = try #require(Self.snapshot(try Self.load(Self.setting(root, at: (firstPane + [.key("id")])[...], to: "no"))))
        #expect(pane.windows[0].sessions[0].layout == .pane(second))

        let session = try #require(Self.snapshot(try Self.load(Self.setting(root, at: Self.hitLayout.dropLast() + [.key("id")], to: "no"))))
        #expect(session.windows[0].sessions == [snapshot.windows[0].sessions[1]])
    }

    @Test func aPaneThatLostEveryLocalTabStaysAndOpensAShell() throws {
        let pane = Self.terminal(tabs: [Layout.Tab(id: UUID())])
        let root = try Self.json(terminalsOnly(.pane(pane)))
        let path = Self.hitLayout + [.key("pane"), .key("_0"), .key("tabs"), .index(0)]
        let read = try #require(Self.snapshot(try Self.load(Self.setting(root, at: path[...], to: NSNull()))))
        let kept = try #require(read.windows[0].sessions[0].layout.panes.first)
        #expect(kept.id == pane.id)
        #expect(kept.tabs.isEmpty)
    }

    @Test func badSplitSideCollapsesToTheOther() throws {
        let first = Self.terminal(tabs: [Layout.Tab(id: UUID())]), second = Self.terminal(tabs: [Layout.Tab(id: UUID())])
        let root = try Self.json(terminalsOnly(.split(id: UUID(), direction: .vertical, ratio: 0.3, first: .pane(first), second: .pane(second))))
        for (side, other) in [("first", second), ("second", first)] {
            let path = Self.hitLayout + [.key("split"), .key(side)]
            for damaged in [Self.setting(root, at: path[...], to: 5), Self.setting(root, at: path[...], to: nil)] {
                let loaded = try Self.load(damaged)
                #expect(Self.snapshot(loaded)?.windows[0].sessions[0].layout == .pane(other))
                #expect(!loaded.isClean)
            }
        }
    }

    @Test func badWindowIDKeepsItsSessions() throws {
        let snapshot = terminalsOnly(.pane(Self.terminal(tabs: [Layout.Tab(id: UUID())])))
        let damaged = Self.setting(try Self.json(snapshot), at: Self.copy("windows", .index(0), .key("id"))[...], to: NSNull())
        let read = try #require(Self.snapshot(try Self.load(damaged)))
        #expect(read.windows.count == 1)
        #expect(read.windows[0].id != snapshot.windows[0].id)
        #expect(read.windows[0].sessions == snapshot.windows[0].sessions)
    }

    @Test func aSessionLostFromTheFullestCopyComesFromTheNext() throws {
        let fixture = Fixture()
        let root = try Self.json(fixture.snapshot)
        let damaged = Self.setting(root, at: Self.copy("windowsWithAllPanes", .index(0), .key("sessions"), .index(0), .key("id"))[...], to: NSNull())
        let read = try #require(Self.snapshot(try Self.load(damaged)))
        #expect(read.restorable.count == 1)
        #expect(read.restorable[0].sessions == [fixture.full, fixture.remoteOnly, fixture.plain, fixture.placeholder])
    }

    @Test func fillingFromAnotherCopyNeverRepeatsATab() throws {
        let fixture = Fixture()
        let root = try Self.json(fixture.snapshot)
        // The fullest copy still has the Tab, under another Session id.
        let damaged = Self.setting(root, at: Self.copy("windowsWithAllPanes", .index(0), .key("sessions"), .index(0), .key("id"))[...], to: UUID().uuidString)
        let withLoss = Self.setting(damaged, at: Self.copy("windowsWithAllPanes", .index(0), .key("sessions"), .index(2), .key("title"))[...], to: NSNull())
        let read = try #require(Self.snapshot(try Self.load(withLoss)))
        #expect(read.allTabIDs.count == Set(read.allTabIDs).count)
        #expect(read.restorable[0].sessions.count == 4)
    }

    @Test func repeatedIDsKeepTheFirst() throws {
        let shared = Layout.Tab(id: UUID(), titleOverride: "first")
        let snapshot = terminalsOnly(.pane(Self.terminal(tabs: [shared])), Self.session("Other", .pane(Self.terminal(tabs: [shared, Layout.Tab(id: UUID())]))))
        let loaded = Layout.load(try snapshot.encoded())
        let read = try #require(Self.snapshot(loaded))
        #expect(!loaded.isClean)
        #expect(read.windows[0].sessions.map { $0.layout.panes[0].tabs.count } == [1, 1])
        #expect(read.allTabIDs.filter { $0 == shared.id }.count == 1)
    }

    @Test func aPaneWhoseLostTabWasRemoteIsNotBuiltLocal() throws {
        let remote = Self.terminal(tabs: [Self.remoteTab()]), local = Self.terminal(tabs: [Layout.Tab(id: UUID())])
        let snapshot = Layout(windows: [], windowsWithRemote: [Layout.Window(id: UUID(), sessions: [Self.session("S", .split(id: UUID(), direction: .vertical, ratio: 0.5, first: .pane(remote), second: .pane(local)))])])
        let root = try Self.json(snapshot)
        let tab = Self.copy("windowsWithRemote", .index(0), .key("sessions"), .index(0), .key("layout"), .key("split"), .key("first"), .key("pane"), .key("_0"), .key("tabs"), .index(0))
        for damaged in [Self.setting(root, at: (tab + [.key("id")])[...], to: 1), Self.setting(root, at: tab[...], to: NSNull()), Self.setting(root, at: tab.dropLast(), to: 1)] {
            let read = try #require(Self.snapshot(try Self.load(damaged)))
            #expect(read.restorable[0].sessions[0].layout == .pane(local))
        }
    }

    @Test func unreadableKindIsNotBuiltAsATerminal() throws {
        let fixture = Fixture()
        let root = try Self.json(fixture.snapshot)
        let kind = Self.copy("windowsWithAllPanes", .index(0), .key("sessions"), .index(0), .key("layout"), .key("split"), .key("second"), .key("pane"), .key("_0"), .key("kind"))
        let read = try #require(Self.snapshot(try Self.load(Self.setting(root, at: kind[...], to: NSNull()))))
        let view = fixture.full.layout.panes[1].id
        let windows = HostLayoutRestorer.makeWindows(read, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero)) { tab, _ in
            TabRuntime(id: tab.id, hostBridgeFactory: .disabled)
        }
        let panes = windows.flatMap(\.sessions).flatMap { $0.tree.allPanes }
        #expect(!panes.isEmpty)
        #expect(!panes.contains { $0.id == view })
    }

    @Test func unreadableProjectBackgroundStaysPending() throws {
        var session = Fixture().full
        session.projectImagePending = nil
        let snapshot = Layout(windows: [Layout.Window(id: UUID(), sessions: [session])])
        let path = Self.copy("windows", .index(0), .key("sessions"), .index(0), .key("background"))
        let read = try #require(Self.snapshot(try Self.load(Self.setting(try Self.json(snapshot), at: path[...], to: 3))))
        #expect(read.windows[0].sessions[0].background == nil)
        #expect(read.windows[0].sessions[0].projectImagePending == true)
    }

    @Test func missingSchemaStillReads() throws {
        let snapshot = terminalsOnly(.pane(Self.terminal(tabs: [Layout.Tab(id: UUID())])))
        let root = try Self.json(snapshot)
        #expect(try Self.load(Self.setting(root, at: [.key("schema")], to: nil)) == .loaded(snapshot, losses: 0))
        #expect(try Self.load(Self.setting(root, at: [.key("schema")], to: "one")) == .loaded(snapshot, losses: 1))
        #expect(try Self.load(Self.setting(root, at: [.key("schema")], to: 2)) == .failed(.otherSchema(2)))
    }

    /// Damage only in a copy nothing is read from costs nothing.
    @Test func damageInAnUnusedCopyIsNotALoss() throws {
        let fixture = Fixture()
        let path = Self.copy("windows", .index(0), .key("sessions"), .index(0), .key("title"))
        let loaded = try Self.load(Self.setting(try Self.json(fixture.snapshot), at: path[...], to: NSNull()))
        #expect(loaded.isClean)
        #expect(Self.snapshot(loaded)?.restorable == fixture.snapshot.restorable)
    }

    /// A bad base costs no Session, Tab or other base, and isn't a loss: a
    /// loss would set the file aside.
    @Test func aDamagedProjectBaseIsNoLoss() throws {
        var snapshot = Fixture().snapshot
        let other = UUID().uuidString
        snapshot.projectBases?[other] = "kept"
        let root = try Self.json(snapshot)
        let hit = try #require(snapshot.projectBases?.keys.first { $0 != other })
        for new in [NSNull(), 42, ["a": 1]] as [Any] {
            let loaded = try Self.load(Self.setting(root, at: [.key("projectBases"), .key(hit)], to: new))
            var expected = snapshot
            expected.projectBases = [other: "kept"]
            #expect(loaded == .loaded(expected, losses: 0), "\(new)")
        }
        for new in [NSNull(), 42, "text", [1]] as [Any] {
            let loaded = try Self.load(Self.setting(root, at: [.key("projectBases")], to: new))
            var expected = snapshot
            expected.projectBases = nil
            #expect(loaded == .loaded(expected, losses: 0), "\(new)")
        }
    }

    /// Every value in what a Session shows of a running Project, the same way.
    @Test func aDamagedRunIsNoLoss() throws {
        let snapshot = Fixture().snapshot
        let root = try Self.json(snapshot)
        let all = Self.paths(root).filter { $0.first == .key("projectRuns") }
        #expect(all.count == 14)
        for path in all {
            for new in [NSNull(), 42, "text", [1], ["a": 1]] as [Any] {
                let loaded = try Self.load(Self.setting(root, at: path[...], to: new))
                #expect(loaded.isClean, "\(path) = \(new)")
                var expected = snapshot
                expected.projectRuns = Self.snapshot(loaded)?.projectRuns
                #expect(loaded == .loaded(expected, losses: 0), "\(path) = \(new)")
                if path.count > 1 { #expect(expected.projectRuns?.count == 1, "it still says that the Session shows one") }
            }
        }
    }

    /// A loss would set the file aside and add a row to the Bell Feed.
    @Test func aDamagedMarkIsNoLossAndNoMark() throws {
        let marked = [Layout.Tab(id: UUID(), titleOverride: "hit", openedByAgent: true), Layout.Tab(id: UUID(), openedByAgent: true)]
        let snapshot = terminalsOnly(.pane(Self.terminal(tabs: marked)))
        let root = try Self.json(snapshot)
        let path = Self.hitLayout + [.key("pane"), .key("_0"), .key("tabs"), .index(0), .key("openedByAgent")]
        #expect(Self.value(root, at: path[...]) as? Bool == true)
        for new in [NSNull(), "true", 1, false] as [Any] {
            let loaded = try Self.load(Self.setting(root, at: path[...], to: new))
            #expect(loaded.isClean, "\(new)")
            let tabs = try #require(Self.snapshot(loaded)?.windows[0].sessions[0].layout.panes.first?.tabs)
            #expect(tabs.map(\.id) == marked.map(\.id))
            #expect(tabs.map(\.titleOverride) == ["hit", nil])
            #expect(tabs.map(\.openedByAgent) == [nil, true], "\(new)")
        }
    }

    /// It still says that there was a command, so nothing answers "none".
    @Test func aDamagedCommandIsNoLossAndNotKnown() throws {
        let command = Layout.Command(state: .exited, exitCode: 4)
        let snapshot = terminalsOnly(.pane(Self.terminal(tabs: [Layout.Tab(id: UUID(), titleOverride: "hit", command: command)])))
        let root = try Self.json(snapshot)
        let path = Self.hitLayout + [.key("pane"), .key("_0"), .key("tabs"), .index(0), .key("command")]
        for (step, new) in [([], NSNull()), ([], "x"), ([], [1]), ([.key("state")], 5), ([.key("state")], "paused")] as [([Step], Any)] {
            let loaded = try Self.load(Self.setting(root, at: (path + step)[...], to: new))
            #expect(loaded.isClean, "\(new)")
            let tab = try #require(Self.snapshot(loaded)?.windows[0].sessions[0].layout.panes.first?.tabs.first)
            #expect(tab.titleOverride == "hit")
            let tracker = CommandRunTracker()
            tracker.restore(try #require(tab.command, "\(new)"))
            #expect(tracker.phase == .unknown, "\(new)")
            #expect(!tracker.asksHelper)
            #expect(tracker.record(programPID: 1) == Layout.Command(), "\(new)")
        }
        // Not a `-c` command, whose status the helper would know.
        let shell = try Self.json(terminalsOnly(.pane(Self.terminal(tabs: [Layout.Tab(id: UUID(), command: Layout.Command(state: .running, typed: true, pid: 7))]))))
        let typed = try Self.load(Self.setting(shell, at: (path + [.key("typed")])[...], to: "yes"))
        #expect(Self.snapshot(typed)?.windows[0].sessions[0].layout.panes[0].tabs[0].command?.state == nil)
        let code = try Self.load(Self.setting(root, at: (path + [.key("exitCode")])[...], to: "no"))
        #expect(Self.snapshot(code)?.windows[0].sessions[0].layout.panes[0].tabs[0].command == Layout.Command(state: .exited))
    }

    /// The shape Batty 1.6.6 writes.
    @Test func anIntactFileDecodesWithNoLosses() throws {
        let literal = #"""
        {"schema":1,"windows":[{"frame":{"height":600,"width":900,"x":10,"y":20},"id":"8E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","selectedSessionID":"1E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","sessions":[{"colorIndex":2,"colorOverride":true,"focusedPaneID":"2E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","id":"1E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","isPaneListExpanded":false,"layout":{"split":{"direction":"horizontal","first":{"pane":{"_0":{"activeTabID":"3E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","id":"2E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","isHidden":false,"tabs":[{"id":"3E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","workingDirectory":"/Users/me"}]}}},"id":"4E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","ratio":0.4,"second":{"pane":{"_0":{"id":"5E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","isHidden":true,"tabs":[{"id":"6E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F"}]}}}}},"notificationsMuted":true,"title":"Work","titleOverride":true}]}]}
        """#
        guard case .loaded(let snapshot, let losses) = Layout.load(Data(literal.utf8)) else {
            Issue.record("not read")
            return
        }
        #expect(losses == 0)
        let session = try #require(snapshot.windows.first?.sessions.first)
        #expect(session.title == "Work" && session.titleOverride && session.colorIndex == 2 && session.notificationsMuted)
        guard case .split(_, .horizontal, 0.4, .pane, .pane(let second)) = session.layout else {
            Issue.record("the split changed")
            return
        }
        #expect(second.isHidden)
        #expect(snapshot.allTabIDs.count == 2)
    }
}

nonisolated struct HostLayoutFileTests {
    private func makeFile(operations: HostLayoutFile.Operations = .init()) -> HostLayoutFile {
        HostLayoutFile(url: TestTemporaryDirectory.directory("layout-file").appendingPathComponent(HostLayoutFile.fileName), operations: operations)
    }

    @Test func missingIsNotAProblem() {
        let file = makeFile()
        #expect(file.load() == .missing)
        #expect(file.load().isClean)
        #expect(file.read() == nil)
        let noFolder = HostLayoutFile(url: file.url.deletingLastPathComponent().appendingPathComponent("none").appendingPathComponent("x.json"))
        #expect(noFolder.load() == .missing)
    }

    @Test(arguments: [
        ("", HostLayoutFile.Problem.damaged),
        ("x", .damaged),
        ("[]", .damaged),
        ("{}", .damaged),
        (#"{"schema":1,"windows":[7]}"#, .damaged),
        (#"{"schema":2,"windows":[]}"#, .otherSchema(2)),
    ])
    func emptyDamagedAndNewerAreEachReported(content: String, problem: HostLayoutFile.Problem) throws {
        let file = makeFile()
        try file.write(Data(content.utf8))
        #expect(file.load() == .failed(problem))
        #expect(!file.load().isClean)
    }

    /// A folder at that path can't be read as a file by any user.
    @Test func unreadableIsReportedAndCanBeSetAside() throws {
        let file = makeFile()
        try FileManager.default.createDirectory(at: file.url, withIntermediateDirectories: true)
        #expect(file.load() == .failed(.unreadable))
        try file.setAside()
        #expect(file.load() == .missing)
        #expect(file.setAsideFiles().count == 1)
    }

    @Test func setAsideKeepsTheNewestThree() throws {
        let file = makeFile()
        let neighbor = file.url.deletingLastPathComponent().appendingPathComponent("terminal-layout.unreadable-mine.json")
        try Data("mine".utf8).write(to: neighbor)
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        for (index, date) in [day, day, day, day.addingTimeInterval(60)].enumerated() {
            try file.write(Data("\(index)".utf8))
            try file.setAside(now: date)
        }
        #expect(try file.setAsideFiles().map { try String(contentsOf: $0, encoding: .utf8) } == ["1", "2", "3"])
        #expect(file.setAsideFiles()[0].lastPathComponent.hasSuffix("-2.json"))
        #expect(FileManager.default.fileExists(atPath: neighbor.path))
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
    }
}
