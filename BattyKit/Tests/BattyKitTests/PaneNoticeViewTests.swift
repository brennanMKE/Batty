// PaneNoticeViewTests.swift

@testable import BattyKit
import Foundation
import SwiftUI
import Testing

/// Draws the notice off screen, where `PaneView` puts it.
@MainActor
struct PaneNoticeViewTests {
    private static let paneID = UUID()

    private func sharing(server: String, port: Int) throws -> PaneNotice {
        let url = try #require(URL(string: "http://localhost:\(port)/"))
        return RemoteTabStatusText.localhostNotOpened(try #require(LoopbackLink(url)), server: server)
    }

    private func pixels(_ notice: PaneNotice, width: CGFloat, height: CGFloat = 240) throws -> Data {
        let pane = Color.white
            .frame(width: width, height: height)
            .overlay(alignment: .bottomTrailing) { PaneNoticeView(notice: notice, paneID: Self.paneID).padding(10) }
            .clipped()
        let image = try #require(ImageRenderer(content: pane).cgImage)
        return try #require(image.dataProvider?.data) as Data
    }

    private func size(_ notice: PaneNotice, width: CGFloat) throws -> CGSize {
        let renderer = ImageRenderer(content: PaneNoticeView(notice: notice, paneID: Self.paneID))
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        let image = try #require(renderer.cgImage)
        return CGSize(width: image.width, height: image.height)
    }

    /// A character that is cut off or outside the Pane can change without changing the drawing.
    @Test(arguments: [
        ("gordon", 3000, 240.0), ("Brennan\u{2019}s MacBook Pro", 65535, 240),
        ("A Mac with a very long computer name that nobody would want to type out in full, ever", 65535, 240),
        ("Brennan\u{2019}s MacBook Pro", 65535, 70),
    ])
    func wholeSharingCommandIsDrawnInANarrowPane(server: String, port: Int, height: Double) throws {
        let notice = try sharing(server: server, port: port)
        let command = try #require(notice.command)
        #expect(command == "batty server share --port \(port) --tailnet")
        let drawn = try pixels(notice, width: 200, height: height)
        #expect(try pixels(notice, width: 200, height: height) == drawn)
        for index in command.indices where command[index] != " " {
            var changed = command
            changed.replaceSubrange(index...index, with: command[index] == "x" ? "o" : "x")
            let other = PaneNotice(message: notice.message, command: changed)
            #expect(try pixels(other, width: 200, height: height) != drawn, "\(changed)")
        }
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
