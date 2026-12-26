// CLIReadVerbTests.swift

import XCTest

/// `--include-dimensions` against the frames on screen (#0447). The other
/// read verbs are steps in `CLIRemoteControlTests`.
nonisolated final class CLIReadVerbTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    private func split(_ flag: String, of paneID: UUID, extra: [String] = []) throws -> UUID {
        let result = BattyCLI.runExpectingSuccess(["pane", "split", flag, "--pane", paneID.uuidString] + extra)
        return try XCTUnwrap(result.ids.last, "pane split printed no id: \(result.summary)")
    }

    @MainActor
    func testIncludeDimensionsReportsFramesOfVisiblePanes() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let left = session.focusedPaneID
        let right = try split("-h", of: left)
        let below = try split("-v", of: right)
        let hidden = try split("-h", of: left)
        BattyCLI.runExpectingSuccess(["pane", "hide", "--pane", hidden.uuidString])
        let view = BattyCLI.runExpectingSuccess(["pane", "split", "--view", "system-metrics", "--pane", left.uuidString]).ids.last
        _ = try XCTUnwrap(view)
        let settled = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.panes.count == 5 && $0.pane(hidden)?.isHidden == true })
        for id in [left, right, below] {
            XCTAssertTrue(BattyScreen.terminalPane(id, in: app).waitForExistence(timeout: 10))
        }
        BattyScreen.expectMatches(settled, in: app)

        // Without the flag no Pane reports a frame.
        XCTAssertTrue(settled.sessions.allSatisfy { $0.panes.allSatisfy { $0.frame == nil } }, "frames must be absent without --include-dimensions")

        let withDimensions = try XCTUnwrap(BattyCLI.topology(includeDimensions: true))
        for id in [left, right, below] {
            let frame = try XCTUnwrap(withDimensions.pane(id)?.frame, "visible Pane \(id) reports no frame")
            let anchor = BattyScreen.terminalPane(id, in: app).frame
            XCTAssertGreaterThan(frame.width, 1)
            XCTAssertGreaterThan(frame.height, 1)
            XCTAssertEqual(frame.width, anchor.width, accuracy: max(8, anchor.width * 0.05), "frame width disagrees with the on-screen Pane \(id)")
            XCTAssertEqual(frame.height, anchor.height, accuracy: max(8, anchor.height * 0.05), "frame height disagrees with the on-screen Pane \(id)")
        }
        let widths = [left, right, below].compactMap { withDimensions.pane($0)?.frame?.size }
        XCTAssertGreaterThan(Set(widths.map { "\($0.width)x\($0.height)" }).count, 1, "distinct Panes should not all report one size")
        XCTAssertNil(withDimensions.pane(try XCTUnwrap(view))?.frame, "a view Pane has no terminal surface, so no frame")
        XCTAssertNil(withDimensions.pane(hidden)?.frame, "a hidden Pane is not laid out, so it reports no frame")

        // The plain-text printers add `frame=` for terminal Panes only when asked.
        let without = BattyCLI.runExpectingSuccess(["list", "panes"])
        XCTAssertFalse(without.output.contains("frame="))
        let plain = BattyCLI.runExpectingSuccess(["list", "panes", "--include-dimensions"])
        for id in [left, right, below] {
            let line = try XCTUnwrap(plain.lines.first { $0.hasPrefix("pane \(id.uuidString) ") })
            let frame = try XCTUnwrap(withDimensions.pane(id)?.frame)
            XCTAssertTrue(line.contains("frame=\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height))"), "plain frame disagrees with JSON: \(line)")
        }

        let info = BattyCLI.runExpectingSuccess(["session", "info", "--session", session.id.uuidString, "--include-dimensions", "--json"])
        let decoded = try XCTUnwrap(CLITopology(sessionInfoOutput: info.output))
        XCTAssertEqual(decoded.sessions.first?.pane(left)?.frame, withDimensions.pane(left)?.frame)
        let infoWithout = BattyCLI.runExpectingSuccess(["session", "info", "--session", session.id.uuidString, "--json"])
        XCTAssertNil(CLITopology(sessionInfoOutput: infoWithout.output)?.sessions.first?.pane(left)?.frame)
        let infoPlain = BattyCLI.runExpectingSuccess(["session", "info", "--session", session.id.uuidString, "--include-dimensions"])
        XCTAssertTrue(infoPlain.lines.contains { $0.hasPrefix("pane \(left.uuidString) ") && $0.contains("frame=") }, infoPlain.output)
    }
}
