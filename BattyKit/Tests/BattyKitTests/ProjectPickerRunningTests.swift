// ProjectPickerRunningTests.swift

import AppKit
@testable import BattyKit
import BelfryProtocol
import Foundation
import Observation
import SwiftUI
import Testing

@MainActor
private enum Fixtures {
    static let cameron = RemoteServerRef(pin: "aa11", savedName: "cameron")
    static let gordon = RemoteServerRef(pin: "bb22", savedName: "gordon")

    /// Opens on `server`, or here.
    static func project(_ name: String, on server: RemoteServerRef? = nil, opened: TimeInterval? = nil) -> Project {
        Project(name: name, rootPath: server == nil ? "/Users/test/\(name)" : "", color: .violet, symbol: .hammer,
                layout: .preset(.singlePane), lastOpenedAt: opened.map(Date.init(timeIntervalSince1970:)),
                remote: server.map { ProjectRemote(serverKeyHash: $0.pin, serverName: $0.name, rootPath: "~/x") }, opensOn: server == nil ? .thisMac : .remote)
    }

    static func rows(_ runs: [RunSummary], on server: RemoteServerRef = cameron) -> [RunningProjectRow] {
        RunningProjectRow.rows(from: RunList(runs: runs), pin: server.pin)
    }

    static func run(_ id: UUID, _ name: String = "Theirs", state: RunState = .running, running: Int = 2, connected: [RunConnection]? = nil) -> RunSummary {
        RunningProjectRowTests.run(id.uuidString, run: "run-\(id)", name: name, color: "#7f52ff", state: state, running: running, connected: connected)
    }

    static func server(_ server: RemoteServerRef, _ status: RunningProjects.Status, _ runs: [RunSummary] = [], openHere: Set<UUID> = [], hadRuns: Bool = false) -> ProjectPickerServer {
        ProjectPickerServer(pin: server.pin, name: server.name, status: status, rows: rows(runs, on: server),
                            openHere: Set(openHere.map { ProjectRunKey(projectID: $0, pin: server.pin) }), hadRuns: hadRuns)
    }

    static func model(_ projects: [Project], open: Set<UUID> = [], servers: [ProjectPickerServer] = [], onServerMode: Bool = false) -> ProjectPickerModel {
        ProjectPickerModel(projects: projects, openProjectIDs: open, homeDirectory: "/Users/test", remoteServers: [cameron, gordon],
                           offersOnServer: true, onServerMode: onServerMode, servers: servers)
    }
}

private func key(_ id: UUID, _ server: RemoteServerRef = Fixtures.cameron) -> ProjectRunKey { ProjectRunKey(projectID: id, pin: server.pin) }

/// The Projects that run on servers, in the Open Project picker (#1133).
@MainActor
struct ProjectPickerRunningTests {
    private typealias F = Fixtures

    // MARK: - Rows

    @Test func aSavedProjectHasOneRow() throws {
        let site = F.project("Site", on: F.cameron), theirs = UUID()
        let m = F.model([F.project("Alpha"), site], servers: [F.answered(F.run(theirs, "Mine"), F.run(site.id, "Another name"))])
        let section = try #require(m.runSections.first)
        #expect(m.runSections.count == 1 && section.heading == "Running on cameron" && section.notice == nil && !section.offersSignIn)
        // This Mac's name and look for a saved one, also for the order.
        #expect(section.runs.map(\.id) == [key(theirs), key(site.id)] && section.runs.map(\.name) == ["Mine", "Site"])
        #expect(section.runs[1].color == .violet && section.runs[1].symbol == .hammer && section.runs[1].customColorHex == nil)
        #expect(section.runs[0].customColorHex == "#7F52FF" && !section.runs[0].isSaved)
        #expect(m.cards.map(\.name) == ["Alpha"])
    }

    @Test func aProjectThatOpensElsewhereHasBoth() {
        let here = F.project("Here"), there = F.project("There", on: F.gordon)
        var m = F.model([here, there], servers: [F.answered(F.run(here.id), F.run(there.id))])
        #expect(m.runSections.first?.runs.map(\.name) == ["Here", "There"] && m.cards.map(\.name) == ["Here", "There"])
        // Each acts on its own place.
        m.select(here.id)
        #expect(m.openAction(optionHeld: false) == .open(here.id, .focusExistingOrOpen))
        m.select(key(here.id))
        #expect(m.openAction(optionHeld: false) == .attach(key(here.id)))
        // The same Project on two servers.
        let both = F.model([], servers: [F.answered(F.run(here.id)), F.server(F.gordon, .answered, [F.run(here.id)])])
        #expect(both.runSections.flatMap(\.runs).map(\.id) == [key(here.id), key(here.id, F.gordon)])
    }

    @Test func anOpenProjectStaysInOpenNow() {
        let site = F.project("Site", on: F.cameron), theirs = UUID()
        let m = F.model([site], open: [site.id, theirs], servers: [F.server(F.cameron, .answered, [F.run(site.id), F.run(theirs)], openHere: [site.id, theirs])])
        #expect(m.openNow.map(\.name) == ["Site"])
        // One that isn't saved here has no other place in the picker.
        #expect(m.runSections.first?.runs.map(\.id) == [key(theirs)])
        #expect(m.runSections.first?.runs.map(\.isOpen) == [true])
        // Its Session shows something else, for example what a relaunch left.
        let other = F.model([site], open: [site.id], servers: [F.answered(F.run(site.id))])
        #expect(other.openNow.map(\.name) == ["Site"] && other.runSections.first?.runs.map(\.id) == [key(site.id)])
    }

    @Test func aRowSaysHowManyRunAndWhoControls() {
        func detail(_ running: Int, _ names: String...) -> String? {
            let connected = names.map { RunConnection(controlledBy: nil, name: $0, slots: ["a"]) }
            return F.rows([F.run(UUID(), running: running, connected: connected)]).first.map(ProjectPickerRun.detail)
        }
        #expect(detail(1) == "1 terminal" && detail(4) == "4 terminals")
        #expect(detail(4, "MacBook") == "4 terminals \u{00B7} controlled from MacBook")
        #expect(detail(4, "MacBook", "iMac", "MacBook") == "4 terminals \u{00B7} controlled from MacBook, iMac")
    }

    @Test func oneThatIsBeingEndedCannotBeAttached() {
        let id = UUID()
        let m = F.model([], servers: [F.answered(F.run(id, state: .ending))])
        #expect(m.runSections.first?.runs.first?.detail == "Ending\u{2026}" && m.selection == .run(key(id)))
        #expect(m.openAction(optionHeld: false) == nil && m.attachAction(for: key(id)) == nil && m.hint == "Ending\u{2026}")
    }

    @Test func endIsOfferedForAnUnsavedProject() {
        let site = F.project("Site", on: F.cameron), theirs = UUID()
        let m = F.model([site], servers: [F.answered(F.run(site.id), F.run(theirs))])
        // For the row that was clicked, whatever is selected.
        #expect(m.selection == .run(key(site.id)))
        #expect(m.endAction(for: key(theirs)) == .end(key(theirs)) && m.endAction(for: key(site.id)) == .end(key(site.id)))
        #expect(m.runSections[0].runs.allSatisfy(\.mayEnd) && m.endAction(for: key(theirs, F.gordon)) == nil && m.endAction(for: key(UUID())) == nil)
        // Return never ends anything.
        #expect(m.openAction(optionHeld: false) == .attach(key(site.id)))
    }

    @Test func endIsNotOfferedWhileEndingOrAway() {
        let id = UUID()
        func offered(_ server: ProjectPickerServer) -> Bool {
            let m = F.model([], servers: [server])
            #expect(m.runSections.first?.runs.map(\.id) == [key(id)])
            return m.endAction(for: key(id)) != nil || m.runSections[0].runs[0].mayEnd
        }
        #expect(offered(F.answered(F.run(id))))
        #expect(!offered(F.answered(F.run(id, state: .ending))))
        #expect(!offered(F.server(F.cameron, .unknown, [F.run(id)])) && !offered(F.server(F.cameron, .signInRequired, [F.run(id)])))
        // The server lets this Mac end nothing.
        var watched = F.answered(F.run(id))
        watched.mayEnd = false
        #expect(!offered(watched))
    }

    @Test func onlyBesideARunningOneACardSaysNotRunning() {
        let site = F.project("Site", on: F.cameron), here = F.project("Here")
        func notRunning(_ servers: ProjectPickerServer...) -> [String] { F.model([site, here], servers: servers).cards.filter(\.isNotRunning).map(\.name) }
        #expect(notRunning(F.answered(F.run(UUID()))) == ["Site"])
        #expect(notRunning(F.answered()).isEmpty && notRunning().isEmpty)
        #expect(notRunning(F.server(F.cameron, .unknown, [F.run(UUID())])).isEmpty, "a server that didn't answer never says so")
        #expect(notRunning(F.server(F.cameron, .signInRequired, [F.run(UUID())])).isEmpty)
        #expect(notRunning(F.server(F.gordon, .answered, [F.run(UUID())])).isEmpty)
    }

    // MARK: - Selection

    @Test func theSelectionStaysWhenTheListComes() {
        let alpha = F.project("Alpha", opened: 200), beta = F.project("Beta", opened: 100)
        let projects = [alpha, beta]
        var m = F.model(projects)
        #expect(m.selectedID == alpha.id)
        m.select(beta.id)
        let theirs = [F.answered(F.run(UUID()), F.run(UUID()))]
        #expect(m.refreshed(projects: projects, openProjectIDs: [], servers: theirs).selection == .project(beta.id))
        // Another one comes above the selected one, and one goes.
        let (one, two) = (UUID(), UUID())
        m = F.model(projects, servers: [F.answered(F.run(two, "Two"))])
        m.select(key(two))
        let more = m.refreshed(projects: projects, openProjectIDs: [], servers: [F.answered(F.run(one, "One"), F.run(two, "Two"))])
        #expect(more.selection == .run(key(two)) && more.runSections.first?.runs.map(\.name) == ["One", "Two"])
        #expect(more.refreshed(projects: projects, openProjectIDs: [], servers: [F.server(F.cameron, .unknown, [F.run(two, "Two")])]).selection == .run(key(two)))
    }

    @Test func theSelectionFollowsItsCard() {
        let site = F.project("Site", on: F.cameron, opened: 200), alpha = F.project("Alpha", opened: 100)
        let m = F.model([site, alpha])
        #expect(m.selectedID == site.id)
        let running = m.refreshed(projects: [site, alpha], openProjectIDs: [], servers: [F.answered(F.run(site.id))])
        #expect(running.selection == .run(key(site.id)) && running.selectedID == nil && running.cards.map(\.name) == ["Alpha"])
        #expect(running.openAction(optionHeld: false) == .attach(key(site.id)))
        // A click on the card just as it moves.
        var clicked = running
        clicked.select(alpha.id)
        clicked.select(site.id)
        #expect(clicked.selection == .run(key(site.id)))
    }

    /// The user saw Attach. It ended, and Return must not start it.
    @Test func aProjectThatEndedLeavesNothingSelected() {
        let site = F.project("Site", on: F.cameron, opened: 200), alpha = F.project("Alpha", opened: 100), theirs = UUID()
        let projects = [site, alpha]
        var m = F.model(projects).refreshed(projects: projects, openProjectIDs: [], servers: [F.answered(F.run(site.id), F.run(theirs))]).settled()
        for ended in [site.id, theirs] {
            m.select(key(ended))
            var after = m.refreshed(projects: projects, openProjectIDs: [], servers: [F.answered(F.run(ended == site.id ? theirs : site.id))])
            #expect(after.selection == nil && after.openAction(optionHeld: false) == nil && after.editAction() == nil && after.hint.isEmpty)
            #expect(after.refreshed(projects: projects, openProjectIDs: [], servers: []).selection == nil, "and stays so")
            after.move(.down)
            #expect(after.selection != nil)
        }
    }

    /// Nothing was selected, and the row may not be drawn yet.
    @Test func returnWaitsUntilTheFirstRowIsShown() {
        let id = UUID()
        let m = F.model([]).refreshed(projects: [], openProjectIDs: [], servers: [F.answered(F.run(id))])
        #expect(m.selection == .run(key(id)) && m.openAction(optionHeld: false) == nil)
        #expect(m.settled().openAction(optionHeld: false) == .attach(key(id)))
        // The only saved Project is deleted at that moment.
        let alpha = F.project("Alpha")
        let deleted = F.model([alpha]).refreshed(projects: [], openProjectIDs: [], servers: [F.answered(F.run(id))])
        #expect(deleted.openAction(optionHeld: false) == nil)
    }

    /// Its card moved into the section just before the click, and then it ended.
    @Test func aClickOnACardThatMovedStartsNothingLater() {
        let site = F.project("Site", on: F.cameron), projects = [site, F.project("Alpha")]
        var m = F.model(projects, servers: [F.answered(F.run(site.id))])
        m.select(site.id)
        #expect(m.openAction(optionHeld: false) == .attach(key(site.id)))
        let ended = m.refreshed(projects: projects, openProjectIDs: [], servers: [F.answered()])
        #expect(ended.selection == nil && ended.openAction(optionHeld: false) == nil)
    }

    @Test func returnAttaches() {
        let id = UUID()
        let m = F.model([], servers: [F.answered(F.run(id, "Batty"))])
        #expect(m.hint == "\u{21A9} Attach to Batty on cameron")
        // One Session for each run, so with ⌥ and ⌃ too.
        for (option, control) in [(false, false), (true, false), (false, true)] {
            #expect(m.openAction(optionHeld: option, controlHeld: control) == .attach(key(id)))
        }
        #expect(m.attachAction(for: key(id)) == .attach(key(id)) && m.attachAction(for: key(UUID())) == nil)
        let open = F.model([], servers: [F.server(F.cameron, .answered, [F.run(id, "Batty")], openHere: [id])])
        #expect(open.hint == "\u{21A9} Switch to the open Batty Session" && open.openAction(optionHeld: false) == .attach(key(id)))
    }

    @Test func editIsOffForAnUnsavedProject() {
        let site = F.project("Site", on: F.cameron), theirs = UUID()
        var m = F.model([site], servers: [F.answered(F.run(site.id), F.run(theirs))])
        m.select(key(site.id))
        #expect(m.editAction() == .edit(site.id))
        m.select(key(theirs))
        #expect(m.editAction() == nil)
    }

    @Test func arrowsGoThroughTheSections() {
        let projects = (0..<5).map { F.project("P\($0)") }
        let (a, b, c) = (UUID(), UUID(), UUID())
        var m = F.model(projects, servers: [F.answered(F.run(a, "A"), F.run(b, "B")), F.server(F.gordon, .answered, [F.run(c, "C")])])
        #expect(m.selectedID == projects[0].id)
        var up: [ProjectPickerSelection?] = []
        for _ in 0..<4 {
            m.move(.up)
            up.append(m.selection)
        }
        #expect(up == [.run(key(c, F.gordon)), .run(key(b)), .run(key(a)), .run(key(a))])
        for _ in 0..<3 { m.move(.down) }
        #expect(m.selectedID == projects[1].id, "the middle of three columns, from a section of one")
        m.move(.home)
        #expect(m.selection == .run(key(a)))
        m.move(.right)
        #expect(m.selection == .run(key(b)))
        m.move(.end)
        #expect(m.selectedID == projects[4].id)
    }

    // MARK: - Search

    @Test func theFilterFindsARunningProject() {
        let site = F.project("Site", on: F.cameron), alpha = F.project("Alpha"), theirs = UUID()
        var m = F.model([alpha, site], servers: [F.answered(F.run(site.id, "Old"), F.run(theirs, "Theirs"))])
        m.setQuery("their")
        #expect(m.runSections.flatMap(\.runs).map(\.name) == ["Theirs"] && m.cards.isEmpty && m.emptyState == nil && m.selection == .run(key(theirs)))
        m.setQuery("site")
        #expect(m.runSections.flatMap(\.runs).map(\.name) == ["Site"] && m.selection == .run(key(site.id)))
        m.setQuery("alp")
        #expect(m.runSections.isEmpty && m.selection == .project(alpha.id))
        m.setQuery("zzz")
        #expect(m.emptyState == .noMatches && m.selection == nil && m.openAction(optionHeld: false) == nil)
        _ = m.escape()
        #expect(m.selection == .project(alpha.id) && m.runSections.first?.runs.count == 2)
        // The better match, and with none saved.
        let whole = UUID()
        var better = F.model([F.project("Web site tools")], servers: [F.answered(F.run(whole, "tools"))])
        better.setQuery("tools")
        #expect(better.selection == .run(key(whole)))
        var unsaved = F.model([], servers: [F.answered(F.run(whole, "tools"))])
        unsaved.setQuery("x")
        #expect(unsaved.emptyState == .noMatches)
        unsaved.setQuery("too")
        #expect(unsaved.emptyState == nil)
    }

    // MARK: - A server that doesn't say

    @Test func anUnreachableServerSaysSo() throws {
        let site = F.project("Site", on: F.cameron), alpha = F.project("Alpha"), theirs = UUID()
        let rows = try #require(F.model([alpha], servers: [F.server(F.cameron, .unknown, [F.run(theirs)])]).runSections.first)
        #expect(rows.heading == "Running on cameron \u{00B7} can't reach it" && rows.runs.count == 1 && rows.notice == nil)
        let missing = "Can't reach cameron, so Projects running there may be missing."
        for m in [F.model([site], servers: [F.server(F.cameron, .unknown)]), F.model([], servers: [F.server(F.cameron, .unknown, hadRuns: true)])] {
            #expect(m.runSections.map(\.notice) == [missing] && m.runSections.first?.heading == nil)
        }
        // Not about a server that Batty knows nothing of, and nothing while searching.
        #expect(F.model([alpha], servers: [F.server(F.cameron, .unknown)]).runSections.isEmpty)
        var m = F.model([site], servers: [F.server(F.cameron, .unknown)])
        m.setQuery("site")
        #expect(m.runSections.isEmpty && m.selectedID == site.id)
    }

    @Test func aSignInIsOfferedNotShown() throws {
        let site = F.project("Site", on: F.cameron)
        let notice = "Sign in to cameron to see what runs there."
        let empty = try #require(F.model([site], servers: [F.server(F.cameron, .signInRequired)]).runSections.first)
        #expect(empty.offersSignIn && empty.notice == notice && empty.heading == nil)
        let rows = try #require(F.model([], servers: [F.server(F.cameron, .signInRequired, [F.run(UUID())])]).runSections.first)
        #expect(rows.offersSignIn && rows.notice == notice && rows.heading == "Running on cameron" && rows.runs.count == 1)
        #expect(F.model([F.project("Alpha")], servers: [F.server(F.cameron, .signInRequired)]).runSections.isEmpty)
    }

    // MARK: - As before

    @Test func withoutARunThePickerIsAsBefore() {
        let site = F.project("Site", on: F.cameron), projects = [F.project("Alpha", opened: 100), site]
        let before = F.model(projects)
        // Nothing runs, or the server's Belfry has no running Projects.
        for server in [F.answered(), F.server(F.cameron, .noRuns), F.server(F.cameron, .answered, [], hadRuns: true)] {
            let m = F.model(projects, servers: [server])
            #expect(m.runSections.isEmpty && m.tiers == before.tiers && m.selection == before.selection && m.cursor == before.cursor)
            #expect(m.showsTierHeadings == before.showsTierHeadings && m.showsNewProjectCard && m.hint == before.hint && m.emptyState == nil)
        }
        #expect(F.model([], servers: [F.answered()]).emptyState == .noProjects)
    }

    @Test func withoutASavedProjectTheEmptyStateStays() {
        let m = F.model([], servers: [F.answered(F.run(UUID()))])
        #expect(m.emptyState == .noProjects && m.runSections.count == 1 && m.offersNewProject && m.selection != nil)
        let headed = F.model([F.project("Alpha")], servers: [F.answered(F.run(UUID()))])
        #expect(headed.showsTierHeadings, "so the cards don't look like that server's")
    }

    @Test func onServerModeHasNoSection() {
        let site = F.project("Site", on: F.cameron)
        let servers = [F.answered(F.run(site.id))]
        let m = F.model([site], servers: servers, onServerMode: true)
        #expect(m == F.model([site], onServerMode: true) && m.runSections.isEmpty && m.openAction(optionHeld: false) == .openOnServer(site.id))
        #expect(m.refreshed(projects: [site], openProjectIDs: [], servers: servers) == m)
    }

    /// The view scrolls to the selection only when none of this changed.
    @Test func whatChangesInARowMovesNothing() {
        let id = UUID()
        func rows(_ server: ProjectPickerServer) -> [[String]] { F.model([], servers: [server]).serverRows }
        let before = rows(F.answered(F.run(id)))
        #expect(rows(F.answered(F.run(id, running: 5, connected: [RunConnection(controlledBy: nil, name: "iMac", slots: [])]))) == before)
        #expect(rows(F.server(F.cameron, .unknown, [F.run(id)])) != before && rows(F.answered(F.run(id), F.run(UUID()))) != before)
    }
}

private extension Fixtures {
    static func answered(_ runs: RunSummary...) -> ProjectPickerServer { server(cameron, .answered, runs) }
}

/// The sheet itself, in a window that is never ordered in or made key.
@MainActor
struct ProjectPickerRunningViewTests {
    private typealias F = Fixtures

    @Observable
    final class Source {
        var servers: [ProjectPickerServer] = []
        /// In place of the given ones.
        var projects: [Project]?
        @ObservationIgnored var reads = 0
        @ObservationIgnored var actions: [ProjectPickerAction] = []
    }

    private final class Hosted {
        let window: SessionPickerViewTests.KeyWindow
        let host: NSHostingView<ProjectPickerView>

        init(_ projects: [Project], _ source: Source, refresh: @escaping () async -> Void = {}) {
            window = SessionPickerViewTests.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 860, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            host = NSHostingView(rootView: ProjectPickerView(
                projects: { source.projects ?? projects }, openProjectIDs: { [] }, homeDirectory: "/Users/test", flags: FeatureFlags(sharedProjectImages: false), folders: .unhurried(),
                remoteServers: [F.cameron, F.gordon], offersOnServer: true, onAction: { source.actions.append($0) }, onSetShared: { _, _ in }, onCancel: {},
                servers: {
                    source.reads += 1
                    return source.servers
                }, refreshServers: refresh))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
        }

        /// The answer, and the update that shows it. `onChange` runs in that update.
        func show(_ servers: [ProjectPickerServer], in source: Source) async {
            let reads = source.reads
            source.servers = servers
            await awaitTerminalStatePublish(maxTurns: 200) {
                host.layoutSubtreeIfNeeded()
                return source.reads > reads
            }
        }

        func press(_ characters: String, keyCode: UInt16 = 0) throws {
            if !(window.firstResponder is NSTextView) { window.makeFirstResponder(SessionPickerViewTests.textField(in: host)) }
            window.sendEvent(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)))
        }

        func pressReturn() throws { try press("\r", keyCode: 36) }
    }

    @Test func itLaysOutInEveryState() {
        let site = F.project("Site", on: F.cameron)
        let run = F.run(UUID(), connected: [RunConnection(controlledBy: nil, name: "MacBook", slots: [])])
        for projects in [[], [site], (0..<5).map { F.project("P\($0)") }] {
            for status in [RunningProjects.Status.answered, .unknown, .signInRequired] {
                for runs in [[], [run, F.run(site.id), F.run(UUID(), state: .ending)]] {
                    let source = Source()
                    source.servers = [F.server(F.cameron, status, runs, hadRuns: true)]
                    #expect(Hosted(projects, source).host.fittingSize.width > 0)
                }
            }
        }
    }

    @Test func returnAttachesWhatIsSelected() async throws {
        let site = F.project("Site", on: F.cameron), source = Source()
        let hosted = Hosted([site, F.project("Alpha")], source)
        await hosted.show([F.answered(F.run(site.id))], in: source)
        try hosted.pressReturn()
        #expect(source.actions == [.attach(key(site.id))])
    }

    /// Neither the card that comes back nor another Project opens.
    @Test func returnAfterItEndedDoesNothing() async throws {
        let site = F.project("Site", on: F.cameron), source = Source()
        let hosted = Hosted([site, F.project("Alpha")], source)
        await hosted.show([F.answered(F.run(site.id))], in: source)
        // The key comes before the update.
        source.servers = [F.answered()]
        try hosted.pressReturn()
        #expect(source.actions.isEmpty)
        await hosted.show([F.answered()], in: source)
        try hosted.pressReturn()
        #expect(source.actions.isEmpty)
    }

    /// The selected Project is deleted elsewhere. Nothing opens in its place
    /// before that is shown.
    @Test func returnAfterADeletionOpensNothingUnseen() async throws {
        let alpha = F.project("Alpha", opened: 200), beta = F.project("Beta", opened: 100), source = Source()
        source.projects = [alpha, beta]
        let hosted = Hosted([], source)
        source.projects = [beta]
        try hosted.pressReturn()
        #expect(source.actions.isEmpty)
        await hosted.show([], in: source)
        try hosted.pressReturn()
        #expect(source.actions == [.open(beta.id, .focusExistingOrOpen)])
    }

    /// No update runs between the last letter and Return.
    @Test func returnRightAfterALetterTakesWhatTheWholeSearchFinds() throws {
        let theirs = UUID(), source = Source()
        source.servers = [F.answered(F.run(theirs, "Beta"))]
        let hosted = Hosted([F.project("Alpha"), F.project("Bus")], source)
        for letter in ["b", "e"] { try hosted.press(letter) }
        try hosted.pressReturn()
        #expect(source.actions == [.attach(key(theirs))])
    }

    @Test func theServersAreAskedOnlyWhileTheSheetIsUp() async throws {
        let (started, ended) = (AsyncMailbox<Bool>(), AsyncMailbox<Bool>())
        let clock = TestClock()
        var hosted: Hosted? = Hosted([F.project("Alpha")], Source()) {
            started.put(true)
            await clock.sleep(for: .seconds(15))
            ended.put(Task.isCancelled)
        }
        #expect(await started.next() == true)
        hosted?.window.contentView = nil
        hosted = nil
        #expect(await ended.next() == true)
    }
}
