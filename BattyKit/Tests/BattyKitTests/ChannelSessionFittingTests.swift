// ChannelSessionFittingTests.swift

@testable import BattyChannelCore
import Foundation
import Testing

nonisolated struct ChannelSessionFittingTests {
    private func session(tabs count: Int, title: String, folder: String?) -> ChannelSession {
        let panes = (0..<6).map { pane in
            ChannelSession.Pane(
                id: UUID(), kind: "terminal", isHidden: false,
                tabs: (0..<count).filter { $0 % 6 == pane }.map { index in
                    ChannelSession.Tab(id: UUID(), title: title, workingDirectory: folder, isActive: index < 6)
                },
                otherTabs: 0
            )
        }
        return ChannelSession(
            id: UUID(), name: "Help Desk", color: "teal", symbol: "server", project: "FamilyHelpDesk", panes: panes
        )
    }

    private func tabs(_ session: ChannelSession) -> [ChannelSession.Tab] {
        session.panes.flatMap(\.tabs)
    }

    private let ordinaryTitle = "claude - fix the login form"
    private let ordinaryFolder = "/Users/brennan/Developer/FamilyHelpDesk"
    private let longFolder = "/" + String(repeating: "f", count: 299)

    @Test func anOrdinarySessionOf50TabsIsNotTrimmed() {
        let session = session(tabs: 50, title: ordinaryTitle, folder: ordinaryFolder)
        #expect(session.fitted(keeping: tabs(session)[0].id) == session)
        #expect(session.trimmed == nil)
    }

    @Test func foldersGoFirst() {
        let session = session(tabs: 100, title: ordinaryTitle, folder: ordinaryFolder)
        let fitted = session.fitted(keeping: tabs(session)[0].id)
        #expect(fitted.trimmed == true)
        #expect(fitted.omittedTabs == nil)
        #expect(tabs(fitted).map(\.id) == tabs(session).map(\.id))
        #expect(tabs(fitted).allSatisfy { $0.workingDirectory == nil && $0.title == ordinaryTitle })
    }

    @Test func thenTitlesAreCut() {
        let session = session(tabs: 50, title: String(repeating: "\u{1F600}", count: 120), folder: longFolder)
        let fitted = session.fitted(keeping: tabs(session)[0].id)
        #expect(fitted.trimmed == true)
        #expect(fitted.omittedTabs == nil)
        #expect(tabs(fitted).count == 50)
        #expect(tabs(fitted).allSatisfy { $0.title == String(repeating: "\u{1F600}", count: 40) })
    }

    @Test func thenTabsAreDroppedAndCounted() throws {
        let session = session(tabs: 300, title: ordinaryTitle, folder: ordinaryFolder)
        let kept = tabs(session)[0].id
        let fitted = session.fitted(keeping: kept)
        let left = tabs(fitted).map(\.id)
        let omitted = try #require(fitted.omittedTabs)
        #expect(omitted > 0)
        #expect(left.count + omitted == 300)
        #expect(left == Array(tabs(session).map(\.id).prefix(left.count)))
        #expect(fitted.panes.count == 6)
        // One more Tab wouldn't have fit.
        let budget = ChannelLimits.maxBytes - ChannelLimits.envelopeBytes
        let size = try ChannelJSON.compactData(fitted).count
        let tabSize = try ChannelJSON.compactData(tabs(fitted)[0]).count
        #expect(size <= budget)
        #expect(size + tabSize + 10 > budget)
    }

    @Test func theRequestingTabIsKept() throws {
        let session = session(tabs: 300, title: ordinaryTitle, folder: ordinaryFolder)
        let last = try #require(tabs(session).last).id
        let fitted = session.fitted(keeping: last)
        #expect(tabs(fitted).last?.id == last)
        #expect(tabs(fitted).count + (fitted.omittedTabs ?? 0) == 300)
        let tiny = session.fitted(keeping: last, maxBytes: 2_000)
        #expect(tabs(tiny).map(\.id) == [last])
        #expect(tiny.omittedTabs == 299)
    }

    @Test func namesAndTitlesAreHeldToTheirLimits() {
        let base = session(tabs: 1, title: String(repeating: "t", count: 500), folder: ordinaryFolder)
        let long = ChannelSession(
            id: base.id, name: String(repeating: "n", count: 20_000), color: nil, symbol: nil,
            project: String(repeating: "p", count: 20_000), panes: base.panes
        )
        let fitted = long.fitted(keeping: tabs(base)[0].id)
        #expect(fitted.name.count == ChannelLimits.sessionName)
        #expect(fitted.project?.count == ChannelLimits.projectName)
        #expect(tabs(fitted).map(\.title.count) == [ChannelLimits.tabTitle])
        #expect(tabs(fitted)[0].workingDirectory == ordinaryFolder)
        #expect(fitted.trimmed == true)
    }

    @Test(arguments: [10, 50, 100, 300])
    func theWholeAnswerFitsAtEveryStep(_ count: Int) throws {
        let session = session(tabs: count, title: String(repeating: "\u{1F600}", count: 120), folder: longFolder)
        let answer = ChannelAnswer(
            id: UUID(), status: .ok, result: try ChannelJSON(encoding: session.fitted(keeping: tabs(session)[0].id)),
            message: String(repeating: "\u{1F600}", count: 100), ignored: ["include-dimensions"],
            app: "Batty/1.7.0", mac: String(repeating: "\u{1F600}", count: 63)
        )
        #expect(try answer.encoded().count <= ChannelLimits.maxBytes)
    }
}
