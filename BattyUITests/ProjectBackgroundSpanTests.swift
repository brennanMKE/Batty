// ProjectBackgroundSpanTests.swift

import CoreGraphics
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// A Project's image is one picture behind all of its Panes. The picture's
/// colors name their place: red grows from left to right, green from top to
/// bottom, blue stays at one half. One launch, because each step needs the
/// state before it, and every step keeps a screenshot to look at.
nonisolated final class ProjectBackgroundSpanTests: ProjectsUITestCase {
    /// A screen's own color profile moves a color a little.
    private static let tolerance = 0.09
    private static let tabBarHeight: CGFloat = 36
    /// The least of a view's own color over the picture
    /// (`SpanningBackground.minimumViewCover`).
    private static let viewCover = 0.8

    private var shownPanes: [UUID] = []

    private struct RGB: CustomStringConvertible {
        var red: Double, green: Double, blue: Double

        func distance(to other: RGB) -> Double {
            max(abs(red - other.red), abs(green - other.green), abs(blue - other.blue))
        }

        var description: String { String(format: "(%.2f, %.2f, %.2f)", red, green, blue) }
    }

    /// The whole screen, read in points.
    private struct Shot {
        let bytes: [UInt8]
        let width: Int
        let height: Int
        let scale: CGFloat

        func color(at point: CGPoint) -> RGB {
            let x = min(max(Int(point.x * scale), 0), width - 1)
            let y = min(max(Int(point.y * scale), 0), height - 1)
            let offset = (y * width + x) * 4
            return RGB(red: Double(bytes[offset]) / 255, green: Double(bytes[offset + 1]) / 255, blue: Double(bytes[offset + 2]) / 255)
        }
    }

    @MainActor
    func testAProjectsImageSpansItsPanes() throws {
        let root = try makeDirectory("root")
        let image = try writeGradient(in: storeFile.deletingLastPathComponent().appending(path: "ProjectBackgrounds"))
        let background: [String: Any] = [
            "imagePath": image, "fit": "stretch", "position": "center", "imageOpacity": 1.0, "terminalOpacity": 1.0, "opacityAffectsCells": false,
        ]
        var one = ProjectFixture.project(name: "One Pane", root: root, layout: ProjectFixture.terminal())
        one["background"] = background
        var four = ProjectFixture.project(name: "Four Panes", root: root, layout: ProjectFixture.split("horizontal", [
            ProjectFixture.split("vertical", [ProjectFixture.terminal(), ProjectFixture.view("git-status")]),
            ProjectFixture.split("vertical", [ProjectFixture.terminal(), ProjectFixture.view("system-metrics")]),
        ]))
        four["background"] = background
        let theme = "Dracula"
        let (app, _) = try launchApp(projects: [one, four], extraArguments: [
            "-co.sstools.Batty.themeName.dark", theme, "-co.sstools.Batty.themeName.light", theme,
        ])
        defer { app.terminate() }
        continueAfterFailure = true

        // One Pane.
        openThroughPicker("One Pane", in: app)
        waitForTerminals(1, in: app)
        waitForPicture(in: app)
        checkTerminals("1-one-pane", in: app)

        // Two terminals over a Git Status and a System Metrics Pane.
        openThroughPicker("Four Panes", in: app)
        waitForTerminals(2, in: app)
        waitForPicture(in: app)
        checkTerminals("2-split", in: app)
        checkViews("2-split-views", in: app)

        // The divider between the columns.
        let terminals = terminals(in: app)
        let before = terminals.map(\.frame)
        let y = before[0].midY
        let divider = CGPoint(x: (before[0].maxX + before[1].minX) / 2, y: y)
        point(divider, in: app).press(forDuration: 0.1, thenDragTo: point(CGPoint(x: divider.x + 120, y: y), in: app))
        XCTAssertTrue(waitUntil { self.terminals(in: app).first.map { $0.frame.maxX > before[0].maxX + 60 } ?? false }, "the divider should move")
        checkTerminals("3-divider-dragged", in: app)
        checkViews("3-divider-dragged-views", in: app)

        // The Window's bottom right corner.
        let window = app.windows.firstMatch
        let frame = window.frame
        let corner = CGPoint(x: frame.maxX - 2, y: frame.maxY - 2)
        point(corner, in: app).press(forDuration: 0.1, thenDragTo: point(CGPoint(x: corner.x - 140, y: corner.y - 90), in: app))
        XCTAssertTrue(waitUntil { abs(window.frame.width - frame.width) > 60 }, "the Window should resize")
        checkTerminals("4-window-resized", in: app)
        checkViews("4-window-resized-views", in: app)

        // Another Session and back.
        app.typeKey("n", modifierFlags: [.command])
        waitForTerminals(1, in: app)
        let shot = keepShot("5-second-session")
        if let terminal = self.terminals(in: app).first?.frame {
            let left = shot.color(at: CGPoint(x: terminal.minX + 30, y: terminal.maxY - 40))
            let right = shot.color(at: CGPoint(x: terminal.maxX - 30, y: terminal.maxY - 40))
            XCTAssertLessThan(left.distance(to: right), 0.03, "a Session without an image shows none")
        }
        element("session-row.Four Panes", in: app).click()
        waitForTerminals(2, in: app)
        waitForPicture(in: app)
        checkTerminals("6-back-to-the-project", in: app)

        // Native full screen. The VM may refuse it.
        let windowed = window.frame
        app.typeKey("f", modifierFlags: [.command, .control])
        if waitUntil(timeout: 10, { window.frame.width > windowed.width + 40 && window.frame.minX <= 0 }) {
            waitForPicture(in: app)
            checkTerminals("7-full-screen", in: app)
            app.typeKey("f", modifierFlags: [.command, .control])
            XCTAssertTrue(waitUntil(timeout: 10) { abs(window.frame.width - windowed.width) < 4 }, "leaving full screen")
        } else {
            keepShot("7-no-full-screen")
        }
    }

    // MARK: - Checks

    /// Points without text: the lower part of each terminal.
    @MainActor
    private func checkTerminals(_ name: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let shot = keepShot(name)
        let area = paneArea(in: app)
        for terminal in terminals(in: app).map(\.frame) {
            for x in [terminal.minX + 12, terminal.midX, terminal.maxX - 12] {
                for y in [terminal.minY + terminal.height * 0.6, terminal.maxY - 14] {
                    let point = CGPoint(x: x, y: y)
                    let actual = shot.color(at: point)
                    let expected = picture(at: point, in: area)
                    XCTAssertLessThan(actual.distance(to: expected), Self.tolerance, "\(name) at \(point): \(actual), expected \(expected)", file: file, line: line)
                }
            }
        }
    }

    /// A view covers the picture by at least `viewCover`, so what is left of the
    /// picture still changes from place to place. Looks at each view's left
    /// margin, which has no text, from top to bottom and from one view to the other.
    @MainActor
    private func checkViews(_ name: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let shot = keepShot(name)
        let area = paneArea(in: app)
        let share = 1 - Self.viewCover
        let margins = terminals(in: app).map(\.frame).map { terminal in
            (top: CGPoint(x: terminal.minX + 6, y: terminal.maxY + 4 + Self.tabBarHeight + 10), bottom: CGPoint(x: terminal.minX + 6, y: area.maxY - 8))
        }
        for margin in margins {
            let change = shot.color(at: margin.bottom).green - shot.color(at: margin.top).green
            let expected = (picture(at: margin.bottom, in: area).green - picture(at: margin.top, in: area).green) * share
            XCTAssertLessThan(abs(change - expected), 0.04, "\(name): green changes by \(change) from \(margin.top) to \(margin.bottom), expected \(expected)", file: file, line: line)
            XCTAssertGreaterThan(change, 0.02, "\(name): the view should let the picture through", file: file, line: line)
        }
        guard let first = margins.first?.bottom, let last = margins.last?.bottom else { return }
        let change = shot.color(at: last).red - shot.color(at: first).red
        let expected = (picture(at: last, in: area).red - picture(at: first, in: area).red) * share
        XCTAssertLessThan(abs(change - expected), 0.04, "\(name): red changes by \(change) between the views, expected \(expected)", file: file, line: line)
    }

    private func picture(at point: CGPoint, in area: CGRect) -> RGB {
        RGB(red: (point.x - area.minX) / area.width, green: (point.y - area.minY) / area.height, blue: 0.5)
    }

    /// What the picture fills: the Panes with their Tab bars, to the Window's
    /// right and bottom edges.
    @MainActor
    private func paneArea(in app: XCUIApplication) -> CGRect {
        let terminals = terminals(in: app).map(\.frame)
        let window = app.windows.firstMatch.frame
        let x = terminals.map(\.minX).min() ?? 0
        let y = (terminals.map(\.minY).min() ?? 0) - Self.tabBarHeight
        return CGRect(x: x, y: y, width: window.maxX - x, height: window.maxY - y)
    }

    // MARK: - Helpers

    /// The selected Session's terminals, from left to right. The other
    /// Sessions' may be in the accessibility tree too.
    @MainActor
    private func terminals(in app: XCUIApplication) -> [XCUIElement] {
        shownPanes.map { BattyScreen.terminalPane($0, in: app) }.filter(\.exists).sorted { $0.frame.minX < $1.frame.minX }
    }

    /// Waits until the selected Session has `count` terminal Panes on screen.
    @MainActor
    private func waitForTerminals(_ count: Int, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        func panes(_ topology: CLITopology) -> [UUID] {
            topology.selectedSession?.panes.filter { $0.kind == "terminal" }.map(\.id) ?? []
        }
        let previous = shownPanes
        let topology = BattyCLI.waitForTopology { panes($0).count == count && panes($0) != previous }
        XCTAssertNotNil(topology, "the selected Session should have \(count) terminals", file: file, line: line)
        shownPanes = topology.map(panes) ?? []
        XCTAssertTrue(waitUntil(timeout: 15) { self.terminals(in: app).count == count }, "\(count) terminals should show", file: file, line: line)
    }

    /// The image is decoded off the main thread, so it comes a moment later.
    @MainActor
    private func waitForPicture(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let shown = waitUntil(timeout: 10) {
            guard let terminal = self.terminals(in: app).first?.frame else { return false }
            let point = CGPoint(x: terminal.midX, y: terminal.maxY - 14)
            return self.takeShot().color(at: point).distance(to: self.picture(at: point, in: self.paneArea(in: app))) < Self.tolerance
        }
        XCTAssertTrue(shown, "the picture should show", file: file, line: line)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping @MainActor () -> Bool) -> Bool {
        BattyUITestHarness.waitFor({ MainActor.assumeIsolated { condition() } }, timeout: timeout)
    }

    @MainActor
    private func point(_ point: CGPoint, in app: XCUIApplication) -> XCUICoordinate {
        let window = app.windows.firstMatch
        return window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x - window.frame.minX, dy: point.y - window.frame.minY))
    }

    @MainActor
    @discardableResult
    private func keepShot(_ name: String) -> Shot {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return read(screenshot)
    }

    @MainActor
    private func takeShot() -> Shot { read(XCUIScreen.main.screenshot()) }

    @MainActor
    private func read(_ screenshot: XCUIScreenshot) -> Shot {
        guard let image = screenshot.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return Shot(bytes: [0, 0, 0, 0], width: 1, height: 1, scale: 1)
        }
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return Shot(bytes: bytes, width: width, height: height, scale: CGFloat(width) / max(screenshot.image.size.width, 1))
    }

    /// In a folder named for the file's digest, as Batty stores a copy.
    private func writeGradient(in folder: URL) throws -> String {
        let side = 256
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let offset = (y * side + x) * 4
                bytes[offset] = UInt8(x)
                bytes[offset + 1] = UInt8(y)
                bytes[offset + 2] = 128
            }
        }
        let image = try XCTUnwrap(CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData)),
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let data = NSMutableData()
        let output = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        let digest = SHA256.hash(data: data as Data).map { String(format: "%02x", $0) }.joined()
        let digestFolder = folder.appending(path: digest)
        try FileManager.default.createDirectory(at: digestFolder, withIntermediateDirectories: true)
        let file = digestFolder.appending(path: "Gradient.png")
        try (data as Data).write(to: file)
        return file.path
    }
}
