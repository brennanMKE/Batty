// RemoteMixedSessionProjectTests.swift

@testable import BattyChannelCore
@testable import BattyCommandsTestSupport
@testable import BattyKit
import Foundation
import Testing
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
@testable import batty

/// One MCP call of `project_create` as an agent on a server made it, from the tool's arguments to
/// what the agent gets back.
@MainActor
struct RemoteMixedSessionProjectTests {
    private static let folder = "/Volumes/External/me/Developer/HarborDesk"
    private static let call: [String: MCPJSONValue] = [
        "from-session": .bool(true), "name": .string("Harbor Desk"), "color-hex": .string("#F2B84B"), "symbol": .string("community"),
        "background-set": .string("Winter Snow"), "background-image": .string("Mountain Village at Twilight"), "opacity": .int(60), "shared": .bool(true),
    ]
    private static let leftOut = "warning: 3 Tabs of this Session aren't on cameron, so they were left out, and the Session doesn't belong to the new Project"

    private func fixture(beside: (ProgramChangeFixture) -> [TabRuntime]) async throws -> ProgramProjectFixture {
        let p = try ProgramProjectFixture(folder: Self.folder, beside: beside, named: false)
        let fetcher = p.world.catalogFetcher
        fetcher.set(.ok(CatalogJSON.data(["sets": [["name": "Winter Snow", "images": [
            ["title": "Mountain Village at Twilight", "full": "village.png", "thumbnail": "village-thumb.png"],
        ]]]])), for: BackgroundCatalog.builtInURL)
        fetcher.set(.ok(try BackgroundTestImage.encoded(width: 64)), for: URL(string: "https://batty.sstools.co/backgrounds/village.png")!)
        await p.store.backgroundImages.hosted.browseAppeared()
        return p
    }

    /// What the agent gets, and the Session as `session info` gives it to the agent before and after.
    private func run(_ p: ProgramProjectFixture) async throws -> (dispatch: ChannelDispatch, before: ChannelSession, after: ChannelSession) {
        let arguments = try MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: MCPToolGroupsFixtures.remoteOn))
            .arguments(forToolName: "project_create", callArguments: Self.call)
        let sending = ScriptedChannelTransport(.noClient)
        _ = try ChannelDispatch(arguments, channel: sending)
        try #require(sending.sent.count == 1)
        let before = try info(p)
        let answer = try await p.f.answer(after: { try p.f.receive(sending.sent[0].body, from: p.tab, to: p.store) })
        #expect(p.tab.remote?.notice == nil && p.store.bellFeed.entries.isEmpty)
        let answering = ScriptedChannelTransport(
            status: answer.status, field: answer.field, result: answer.result, message: answer.message,
            ignored: answer.ignored, app: answer.app, mac: answer.mac)
        return (try ChannelDispatch(arguments, channel: answering), before, try info(p))
    }

    private func info(_ p: ProgramProjectFixture) throws -> ChannelSession {
        try #require(try p.f.answer(.sessionInfo, [:], from: p.tab, to: p.store).result(as: ChannelSession.self))
    }

    @Test func theCallSavesASessionWhoseTabsAreAllOnTheServer() async throws {
        let p = try await fixture { f in
            (0..<3).map { _ in
                let tab = f.remoteTab()
                tab.applyReportedWorkingDirectory(Self.folder)
                return tab
            }
        }
        let (dispatch, before, after) = try await run(p)
        #expect(before.panes.map(\.otherTabs) == [0] && before.panes[0].tabs.count == 4 && before.project == nil)
        #expect(dispatch.exitCode == 0 && dispatch.reports.isEmpty)
        let saved = try #require(p.projects.first)
        #expect(saved.name == "Harbor Desk" && saved.customColorHex == "#F2B84B" && saved.symbol == .community && saved.isShared)
        #expect(saved.background?.imageOpacity == 0.6 && saved.background?.imagePath.map(FileManager.default.fileExists(atPath:)) == true)
        #expect(saved.rootPath == Self.folder && saved.hosts == [ProgramChangeFixture.server.pin: ProjectHostUse()])
        #expect(saved.layout.panes.map(\.tabs.count) == [4])
        #expect(p.mine.projectID == saved.id && after.project == "Harbor Desk")
        #expect(RemoteChannelText.infoLines(before)[0].hasPrefix("session \(before.id) \"\(before.name)\" color="))
        #expect(!RemoteChannelText.infoLines(before)[0].contains("project="))
        #expect(RemoteChannelText.infoLines(after)[0].hasPrefix("session \(after.id) \"Harbor Desk\" project=\"Harbor Desk\" "))
        #expect(RemoteChannelText.infoLines(after)[0].hasSuffix(" symbol=community"))
    }

    /// `otherTabs` counts the Tabs that aren't on the asking server.
    @Test func threeTabsElsewhereAreLeftOutAndTheRestIsSaved() async throws {
        for isLocal in [true, false] {
            let p = try await fixture { f in
                (0..<3).map { _ in isLocal ? f.localTab() : f.remoteTab(ProgramChangeFixture.otherServer) }
            }
            let (dispatch, before, after) = try await run(p)
            #expect(before.panes.map(\.otherTabs) == [3] && before.panes[0].tabs.count == 1)
            #expect(dispatch.exitCode == 0)
            #expect(dispatch.reports.count == 1 && dispatch.reports[0].contains(Self.leftOut), "\(dispatch.reports)")
            let saved = try #require(p.projects.first)
            #expect(p.projects.count == 1 && saved.name == "Harbor Desk" && saved.customColorHex == "#F2B84B" && saved.symbol == .community && saved.isShared)
            #expect(saved.background?.imageOpacity == 0.6 && saved.background?.imagePath.map(FileManager.default.fileExists(atPath:)) == true)
            #expect(saved.rootPath == Self.folder && saved.hosts == [ProgramChangeFixture.server.pin: ProjectHostUse()])
            #expect(saved.layout.panes.map(\.tabs.count) == [1])
            #expect(p.mine.projectID == nil && after == before)
        }
    }

    /// Two Tabs in one folder, one of which came there through a link in the home folder.
    @Test func aFolderReportedByTwoPathsIsTheAskingTerminals() async throws {
        let p = try await fixture { f in
            let tab = f.remoteTab()
            tab.applyReportedWorkingDirectory("/Users/me/Developer/HarborDesk")
            return [tab]
        }
        let (dispatch, _, _) = try await run(p)
        #expect(dispatch.exitCode == 0)
        #expect(p.projects.first?.rootPath == Self.folder)
        #expect(p.projects.first?.layout.panes[0].tabs.map(\.workingDirectory) == [".", "."])
    }
}
