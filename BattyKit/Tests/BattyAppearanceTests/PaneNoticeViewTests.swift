// PaneNoticeViewTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import SwiftUI
import Testing

/// Lays the notice out off screen, where `PaneView` puts it.
@MainActor
struct PaneNoticeViewTests {
    private static let paneID = UUID()

    private func sharing(server: String, port: Int) throws -> PaneNotice {
        let url = try #require(URL(string: "http://localhost:\(port)/"))
        return RemoteTabStatusText.localhostNotOpened(try #require(LoopbackLink(url)), server: server)
    }

    private func size(_ notice: PaneNotice, width: CGFloat) throws -> CGSize {
        let renderer = ImageRenderer(content: PaneNoticeView(notice: notice, paneID: Self.paneID))
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        let image = try #require(renderer.cgImage)
        return CGSize(width: image.width, height: image.height)
    }

    /// Measures the text layout, not pixels: the renderer changes how it rounds edges after a few
    /// drawings, so two drawings of the same notice aren't always equal.
    @Test(arguments: [
        ("gordon", 3000, 240.0), ("Brennan\u{2019}s MacBook Pro", 65535, 240),
        ("A Mac with a very long computer name that nobody would want to type out in full, ever", 65535, 240),
        ("Brennan\u{2019}s MacBook Pro", 65535, 70),
    ])
    func wholeSharingCommandIsDrawnInANarrowPane(server: String, port: Int, height: Double) async throws {
        let notice = try sharing(server: server, port: port)
        let command = try #require(notice.command)
        #expect(command == "batty server share --port \(port) --tailnet")
        let pane = CGSize(width: 200, height: height)
        let snapshot = HeaderSnapshot(
            PaneNoticeView(notice: notice, paneID: Self.paneID)
                .padding(10)
                .frame(width: pane.width, height: pane.height, alignment: .bottomTrailing),
            size: pane)
        defer { snapshot.probe.tearDown() }
        #expect(await snapshot.probe.settleConverged().converged)
        try #require(snapshot.texts.count == 2, "\(snapshot.texts)")
        let (messageText, commandText) = (snapshot.texts[0], snapshot.texts[1])
        #expect(!commandText.isTruncated, "\(commandText)")
        #expect(commandText.characters >= command.count, "\(commandText)")
        // 10 pt around the notice plus its own 8 and 4 pt, less half a point.
        let visible = CGRect(origin: .zero, size: pane).insetBy(dx: 17.5, dy: 13.5)
        #expect(visible.contains(commandText.frame), "\(commandText)")
        #expect(commandText.frame.minY >= messageText.frame.maxY, "\(messageText), \(commandText)")
    }

    @Test func theTextSaysTheMessageAndTheCommand() throws {
        #expect(try sharing(server: "gordon", port: 3000).text
            == "Not opened: localhost:3000 is on gordon, not this Mac. To share it, run there: batty server share --port 3000 --tailnet")
    }

    @Test func noticesWithoutACommandKeepTheirSize() throws {
        let line = try size(PaneNotice(message: "Path on gordon copied"), width: 180)
        let plain = ImageRenderer(content: Text("Path on gordon copied").font(.system(size: 11)).padding(.horizontal, 8).padding(.vertical, 4))
        let expected = try #require(plain.cgImage)
        #expect(line == CGSize(width: expected.width, height: expected.height))
        let two = try size(PaneNotice(message: "One\nTwo"), width: 180)
        let long = try size(PaneNotice(message: String(repeating: "Path on gordon copied ", count: 20)), width: 180)
        #expect(long.height == two.height)
        #expect(long.width <= 180)
    }
}
