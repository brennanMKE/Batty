// ProjectTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct ProjectTests {
    @Test func aStorageSlotRoundTrips() throws {
        let data = try ProjectsFile.encoder.encode(ProjectPane(kind: .storage))
        #expect(String(decoding: data, as: UTF8.self).contains("\"storage\""))
        #expect(try ProjectsFile.decoder().decode(ProjectPane.self, from: data) == ProjectPane(kind: .storage))
    }

    private func roundTrip(_ project: Project) throws -> Project {
        let data = try ProjectsFile.encoder.encode(project)
        return try ProjectsFile.decoder().decode(Project.self, from: data)
    }

    @Test func roundTripsEveryPaneKindTabsAndNestedTopology() throws {
        let terminal = ProjectPane.terminal(tabs: [
            ProjectTab(title: "server", workingDirectory: "src/app", startupCommand: "npm run dev"),
            ProjectTab(title: nil, workingDirectory: ".", startupCommand: nil),
        ])
        let nested = ProjectLayoutNode.split(direction: .horizontal, children: [
            .pane(terminal),
            .split(direction: .vertical, children: [
                .pane(ProjectPane(kind: .gitStatus, repositoryPath: "sub/repo")),
                .split(direction: .horizontal, children: [
                    .pane(ProjectPane(kind: .processStatus)),
                    .pane(ProjectPane(kind: .lmStudioDashboard)),
                    .pane(ProjectPane(kind: .systemMetrics)),
                ]),
            ]),
        ])
        let project = Project(
            name: "Batty", rootPath: "/Users/test/Batty", color: .violet,
            layout: ProjectLayout(root: nested, preset: nil),
            runStartupCommandsOnOpen: true, approvedCommandsHash: "abc", hosts: ["aa11": ProjectHostUse(approvedHash: "def", lastOpenedAt: Date(timeIntervalSince1970: 1_600_000_000))],
            lastOpenedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let decoded = try roundTrip(project)
        #expect(decoded == project)
        #expect(decoded.layout.panes.allSatisfy { $0.unrecognized == nil })
        #expect(Set(decoded.layout.panes.map(\.kind)) == Set(PaneContentKind.projectSlotKinds(flags: FeatureFlags(sharedProjectImages: false))))
        #expect(decoded.paneCount == 5)
        #expect(decoded.tabCount == 2)
        #expect(decoded.startupCommands == [ProjectStartupCommand(paneIndex: 0, tabIndex: 0, command: "npm run dev")])
    }

    @Test func anUnreadableHostKeepsTheProject() throws {
        let project = Project(name: "A", rootPath: "/tmp/a", approvedCommandsHash: "abc", hosts: ["aa11": ProjectHostUse(approvedHash: "def")])
        let text = String(decoding: try ProjectsFile.encoder.encode(project), as: UTF8.self)
        #expect(text.contains("\"def\""))
        let decoded = try ProjectsFile.decoder().decode(Project.self, from: Data(text.replacingOccurrences(of: "\"def\"", with: "5").utf8))
        #expect(decoded.hosts.isEmpty)
        #expect(decoded.approvedCommandsHash == "abc" && decoded.name == "A")
    }

    @Test func withoutAHostTheFileIsUnchanged() throws {
        let project = Project(name: "A", rootPath: "/tmp/a", approvedCommandsHash: "abc")
        #expect(!String(decoding: try ProjectsFile.encoder.encode(project), as: UTF8.self).contains("hosts"))
    }

    @Test func presetPreservesPresetAndRoundTrips() throws {
        let project = Project(name: "A", rootPath: "/tmp/a", layout: .preset(.twoByTwoGrid))
        #expect(try roundTrip(project).layout.preset == .twoByTwoGrid)
    }

    @Test(arguments: PaneLayout.allCases)
    func presetSlotCountMatchesPaneCount(_ preset: PaneLayout) {
        let layout = ProjectLayout.preset(preset)
        #expect(layout.paneCount == preset.paneCount)
        #expect(layout.paneCount == preset.layoutPanes.count)
        #expect(layout.preset == preset)
        #expect(layout.panes.allSatisfy { $0.kind == .terminal && $0.tabs.count == 1 })
    }

    @Test(arguments: PaneLayout.allCases)
    func presetSlotOrderMatchesLayoutPanes(_ preset: PaneLayout) {
        let kinds: [PaneContentKind] = [.gitStatus, .processStatus, .systemMetrics, .lmStudioDashboard]
        let layout = ProjectLayout.preset(preset, kinds: kinds)
        #expect(layout.panes.map(\.kind) == Array(kinds.prefix(preset.paneCount)))
        // Reading the topology's geometry back (equal split per node) must
        // reproduce each layoutPanes frame's reading order.
        let frames = Self.slotFrames(layout.root, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let expected = preset.layoutPanes.map(\.frame)
        #expect(frames.count == expected.count)
        for (got, want) in zip(frames, expected) {
            #expect(abs(got.minX - want.minX) < 1e-9 && abs(got.minY - want.minY) < 1e-9)
            #expect(abs(got.width - want.width) < 1e-9 && abs(got.height - want.height) < 1e-9)
        }
    }

    private static func slotFrames(_ node: ProjectLayoutNode, in rect: CGRect) -> [CGRect] {
        switch node {
        case .pane: return [rect]
        case .split(let direction, let children):
            let n = CGFloat(children.count)
            return children.enumerated().flatMap { index, child -> [CGRect] in
                let i = CGFloat(index)
                let sub = direction == .horizontal
                    ? CGRect(x: rect.minX + rect.width / n * i, y: rect.minY, width: rect.width / n, height: rect.height)
                    : CGRect(x: rect.minX, y: rect.minY + rect.height / n * i, width: rect.width, height: rect.height / n)
                return slotFrames(child, in: sub)
            }
        }
    }

    @Test func resolvesPathsInsideTheRootAndRejectsEscapes() {
        let project = Project(name: "P", rootPath: "/Users/test/proj")
        #expect(project.resolve(".")?.path == "/Users/test/proj")
        #expect(project.resolve("src/app")?.path == "/Users/test/proj/src/app")
        #expect(project.resolve("src/../lib")?.path == "/Users/test/proj/lib")
        #expect(project.resolve("/Users/test/proj/src")?.path == "/Users/test/proj/src")
        #expect(project.resolve("../x") == nil)
        #expect(project.resolve("src/../../x") == nil)
        #expect(project.resolve("/etc") == nil)
        #expect(project.resolve("/Users/test/proj-other") == nil)
    }

    @Test func rootPathIsStandardizedOnInit() {
        #expect(Project(name: "P", rootPath: "/Users/test/./proj/../proj").rootPath == "/Users/test/proj")
    }

    @Test func blankStartupCommandsAreIgnored() {
        let layout = ProjectLayout(root: .pane(.terminal(tabs: [
            ProjectTab(startupCommand: "  "), ProjectTab(startupCommand: ""), ProjectTab(startupCommand: "make"),
        ])))
        let project = Project(name: "P", rootPath: "/tmp/p", layout: layout)
        #expect(project.startupCommands == [ProjectStartupCommand(paneIndex: 0, tabIndex: 2, command: "make")])
    }

    private func decodeProject(_ json: String) throws -> Project {
        try ProjectsFile.decoder().decode(Project.self, from: Data(json.utf8))
    }

    private let validID = "11111111-1111-1111-1111-111111111111"

    private func projectJSON(pane: String, extra: String = "") -> String {
        """
        {"id":"\(validID)","name":"P","rootPath":"/tmp/p",\(extra)
         "layout":{"root":{"type":"pane","pane":\(pane)}}}
        """
    }

    @Test func unknownFutureFieldsAreIgnored() throws {
        let json = projectJSON(pane: #"{"kind":"terminal","tabs":[{"workingDirectory":".","future":1}],"x":2}"#, extra: #""futureField":true,"#)
        #expect(try decodeProject(json).paneCount == 1)
    }

    private func unknownKindProject() throws -> Project {
        try decodeProject(#"{"id":"\#(validID)","name":"P","rootPath":"/tmp/p","layout":\#(UnknownPaneKindFixture.layoutJSON)}"#)
    }

    @Test func anUnknownKindDecodesToAnUnavailablePaneThatKeepsEveryField() throws {
        let project = try unknownKindProject()
        #expect(project.paneCount == 2)
        let terminal = project.layout.panes[0]
        #expect(terminal == ProjectPane.terminal(tabs: [ProjectTab(title: "server", workingDirectory: "web", startupCommand: "npm start")]))
        let unknown = project.layout.panes[1]
        #expect(unknown.kind == .unavailable)
        #expect(unknown.unrecognized?.kind == "future-view")
        #expect(unknown.tabs.isEmpty)
        #expect(unknown.isHidden)
        #expect(unknown.repositoryPath == nil && unknown.background == nil && unknown.activeTab == nil)
        let stored = try ProjectsFile.encoder.encode(ProjectJSONValue.object(try #require(unknown.unrecognized).object))
        #expect(UnknownPaneKindFixture.object(stored) == UnknownPaneKindFixture.paneObject)
    }

    @Test func anUnknownKindPaneEncodesBackToExactlyWhatWasRead() throws {
        let data = try ProjectsFile.encoder.encode(try unknownKindProject())
        #expect(UnknownPaneKindFixture.unknownPaneObject(in: data) == UnknownPaneKindFixture.paneObject)
        let reread = try ProjectsFile.decoder().decode(Project.self, from: data)
        #expect(reread == (try unknownKindProject()))
    }

    @Test func showingAnUnknownKindPaneRemovesOnlyItsStoredHiddenFlag() throws {
        var pane = try #require(try UnknownPaneKindFixture.layout().panes.last)
        #expect(pane.isHidden)
        pane.isHidden = false

        let data = try ProjectsFile.encoder.encode(pane)
        let expected = UnknownPaneKindFixture.paneObject.mutableCopy() as! NSMutableDictionary
        expected.removeObject(forKey: "isHidden")
        #expect(UnknownPaneKindFixture.object(data) == expected)
        let reread = try ProjectsFile.decoder().decode(ProjectPane.self, from: data)
        #expect(reread.kind == .unavailable)
        #expect(reread.unrecognized?.kind == "future-view")
        #expect(!reread.isHidden)
        #expect(UnknownPaneKindFixture.object(try ProjectsFile.encoder.encode(reread)) == expected)
    }

    @Test func hidingAnUnknownKindPaneAddsOnlyItsStoredHiddenFlag() throws {
        let shown = UnknownPaneKindFixture.paneObject.mutableCopy() as! NSMutableDictionary
        shown.removeObject(forKey: "isHidden")
        let shownData = try JSONSerialization.data(withJSONObject: shown)
        var pane = try ProjectsFile.decoder().decode(ProjectPane.self, from: shownData)
        #expect(!pane.isHidden)
        pane.isHidden = true

        let data = try ProjectsFile.encoder.encode(pane)
        #expect(UnknownPaneKindFixture.object(data) == UnknownPaneKindFixture.paneObject)
        let reread = try ProjectsFile.decoder().decode(ProjectPane.self, from: data)
        #expect(reread.kind == .unavailable)
        #expect(reread.unrecognized?.kind == "future-view")
        #expect(reread.isHidden)
        #expect(UnknownPaneKindFixture.object(try ProjectsFile.encoder.encode(reread)) == UnknownPaneKindFixture.paneObject)
    }

    @Test func aStoredUnavailableKindIsKeptAsUnknown() throws {
        let pane = #"{"kind":"unavailable","extra":{"n":7}}"#
        let project = try decodeProject(projectJSON(pane: pane))
        let decoded = try #require(project.layout.panes.first)
        #expect(decoded.kind == .unavailable)
        #expect(decoded.unrecognized?.kind == "unavailable")
        #expect(!decoded.isHidden)
        let data = try ProjectsFile.encoder.encode(decoded)
        #expect(UnknownPaneKindFixture.object(data) == UnknownPaneKindFixture.object(pane))
    }

    @Test func anUnknownKindPaneAddsNoStartupCommandsOrTabs() throws {
        let project = try unknownKindProject()
        #expect(project.tabCount == 1)
        #expect(project.startupCommands == [ProjectStartupCommand(paneIndex: 0, tabIndex: 0, command: "npm start")])
    }

    @Test func aNonObjectPaneStillFailsTheDecode() {
        #expect(throws: DecodingError.self) { try decodeProject(projectJSON(pane: #"["logs"]"#)) }
        #expect(throws: DecodingError.self) { try decodeProject(projectJSON(pane: #"{"kind":7}"#)) }
    }

    @Test func missingKindDoesNotBecomeTerminal() {
        #expect(throws: DecodingError.self) { try decodeProject(projectJSON(pane: #"{"tabs":[]}"#)) }
    }

    @Test func unknownNodeTypeFailsTheDecode() {
        let json = #"{"id":"\#(validID)","name":"P","rootPath":"/tmp/p","layout":{"root":{"type":"tabs"}}}"#
        #expect(throws: DecodingError.self) { try decodeProject(json) }
    }

    @Test func relativeRootResolvesNothingAndFailsDecode() {
        let relative = Project(name: "P", rootPath: "proj")
        #expect(relative.resolve("../../etc") == nil)
        #expect(relative.resolve(".") == nil)
        let json = #"{"id":"\#(validID)","name":"P","rootPath":"proj","layout":{"root":{"type":"pane","pane":{"kind":"terminal"}}}}"#
        #expect(throws: DecodingError.self) { try decodeProject(json) }
    }

    @Test func normalizationIsLexicalAndIgnoresTheFilesystem() {
        let project = Project(name: "P", rootPath: "/private/tmp/does-not-exist-\(UUID().uuidString)/./x")
        #expect(project.rootPath.hasPrefix("/private/tmp/does-not-exist-"))
        #expect(project.resolve("a/../b")?.path == project.rootPath + "/b")
        #expect(project.resolve("..") == nil)
    }

    @Test func outOfRangeColorStillLoads() throws {
        let json = #"{"id":"\#(validID)","name":"P","rootPath":"/tmp/p","color":99,"layout":{"root":{"type":"pane","pane":{"kind":"terminal"}}}}"#
        #expect(try decodeProject(json).color == .blue)
    }

    @Test func terminalPaneAlwaysHasAtLeastOneTab() throws {
        #expect(ProjectPane(kind: .terminal, tabs: []).tabs == [ProjectTab()])
        #expect(ProjectPane(kind: .gitStatus).tabs.isEmpty)
        for pane in [#"{"kind":"terminal"}"#, #"{"kind":"terminal","tabs":[]}"#] {
            #expect(try decodeProject(projectJSON(pane: pane)).layout.panes[0].tabs == [ProjectTab()])
        }
    }

    @Test func fractionalSecondDatesRoundTripExactly() throws {
        let project = Project(name: "P", rootPath: "/tmp/p", lastOpenedAt: Date(timeIntervalSince1970: 1_700_000_000.5))
        #expect(try roundTrip(project).lastOpenedAt == project.lastOpenedAt)
    }

    @Test func wholeSecondDatesStillDecode() throws {
        let json = #"{"id":"\#(validID)","name":"P","rootPath":"/tmp/p","lastOpenedAt":"2023-11-14T22:13:20Z","layout":{"root":{"type":"pane","pane":{"kind":"terminal"}}}}"#
        #expect(try decodeProject(json).lastOpenedAt == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test func aFileWrittenBeforeLastOpenedAtLoadsAsNeverOpenedAndRanksInStoreOrder() throws {
        let ids = ["11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"]
        let projects = try ids.enumerated().map { index, id in
            try decodeProject(#"{"id":"\#(id)","name":"P\#(index)","rootPath":"/tmp/p","layout":{"root":{"type":"pane","pane":{"kind":"terminal"}}}}"#)
        }
        #expect(projects.allSatisfy { $0.lastOpenedAt == nil })
        #expect(ProjectRecency.ranked(projects, openProjectIDs: []).map(\.name) == ["P0", "P1"])
    }

    @Test func anUnparseableLastOpenedAtDecodesToNilAndKeepsTheProject() throws {
        let project = try decodeProject(projectJSON(pane: #"{"kind":"terminal"}"#, extra: #""lastOpenedAt":"yesterday","#))
        #expect(project.name == "P")
        #expect(project.lastOpenedAt == nil)
    }

    @Test func aNonStringLastOpenedAtDecodesToNilAndKeepsTheProject() throws {
        for value in ["7", "true", "{}", "[1]", "null"] {
            let project = try decodeProject(projectJSON(pane: #"{"kind":"terminal"}"#, extra: "\"lastOpenedAt\":\(value),"))
            #expect(project.name == "P")
            #expect(project.lastOpenedAt == nil)
        }
    }

    // MARK: - Snapshot fields (#0589)

    private static let digest = String(repeating: "c", count: 64)

    private func fullProject() -> Project {
        let left = ProjectPane(
            kind: .terminal,
            tabs: [ProjectTab(title: "a"), ProjectTab(title: "b")],
            background: projectBackgroundValue(path: "/tmp/p/\(Self.digest)/x.png"),
            image: .custom(digest: Self.digest, name: "x"),
            isHidden: true,
            activeTab: 1
        )
        let layout = ProjectLayout(
            root: .split(direction: .horizontal, children: [.pane(left), .pane(.terminal())]),
            focusedSlot: 1,
            splitFractions: [[0.3, 0.7]]
        )
        return Project(name: "P", rootPath: "/tmp/p", layout: layout, notificationsMuted: true, paneListExpanded: true)
    }

    @Test func newFieldsRoundTripThroughJSON() throws {
        let project = fullProject()
        let decoded = try roundTrip(project)
        #expect(decoded == project)
        #expect(decoded.layout.panes[0].isHidden)
        #expect(decoded.layout.panes[0].activeTab == 1)
        #expect(decoded.layout.panes[0].image == .custom(digest: Self.digest, name: "x"))
        #expect(decoded.layout.focusedSlot == 1)
        #expect(decoded.layout.splitFractions == [[0.3, 0.7]])
        #expect(decoded.notificationsMuted)
        #expect(decoded.paneListExpanded)
    }

    @Test func aProjectWithoutTheNewFieldsEncodesAsBefore() throws {
        let project = Project(name: "P", rootPath: "/tmp/p", layout: .preset(.horizontalSplit))
        let text = String(decoding: try ProjectsFile.encoder.encode(project), as: UTF8.self)
        for key in ["isHidden", "activeTab", "focusedSlot", "splitFractions", "notificationsMuted", "paneListExpanded", "\"background\"", "\"image\""] {
            #expect(!text.contains(key), "\(key) was written")
        }
    }

    @Test func aBadPaneBackgroundCostsOnlyThePaneBackground() throws {
        let json = projectJSON(pane: #"{"kind":"terminal","tabs":[{"workingDirectory":"."}],"background":"nonsense","isHidden":true,"activeTab":"x"}"#)
        let project = try decodeProject(json)
        #expect(project.layout.panes[0].background == nil)
        #expect(project.layout.panes[0].isHidden)
        #expect(project.layout.panes[0].activeTab == nil)
    }

    @Test func fractionsThatDontFitTheTopologyAreInvalid() {
        var layout = ProjectLayout(root: .split(direction: .horizontal, children: [
            .pane(.terminal()),
            .split(direction: .vertical, children: [.pane(.terminal()), .pane(.terminal()), .pane(.terminal())]),
        ]))
        layout.splitFractions = [[0.5, 0.5], [0.2, 0.3, 0.5]]
        #expect(layout.validFractions() == [[0.5, 0.5], [0.2, 0.3, 0.5]])
        layout.splitFractions = [[0.5, 0.5]]
        #expect(layout.validFractions() == nil)
        layout.splitFractions = [[0.5, 0.5], [0.5, 0.5]]
        #expect(layout.validFractions() == nil)
        layout.splitFractions = [[1, 0], [0.2, 0.3, 0.5]]
        #expect(layout.validFractions() == nil)
        layout.splitFractions = nil
        #expect(layout.validFractions() == nil)
    }

    @Test func mappingTabsKeepsFocusAndFractions() {
        let layout = fullProject().layout
        let mapped = layout.mappingTabs { tab in
            var tab = tab
            tab.title = "x"
            return tab
        }
        #expect(mapped.focusedSlot == 1)
        #expect(mapped.splitFractions == [[0.3, 0.7]])
        let stripped = layout.mappingTabBackgrounds { $0.withImagePath(nil) }
        #expect(stripped.focusedSlot == 1)
        #expect(stripped.splitFractions == [[0.3, 0.7]])
        #expect(stripped.panes[0].background?.imagePath == nil)
        #expect(stripped.panes[0].image != nil)
    }
}
