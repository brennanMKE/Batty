// SessionBackdropRenderTests.swift

import AppKit
import CryptoKit
import GhosttyTerminal
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Renders the production Session detail tree to a bitmap over a picture whose
/// colors name their place: red grows from left to right, green from top to
/// bottom. What a shell prints and when its terminal first draws isn't up to the
/// test, so a plain layer stands in for each terminal, filled as the terminal's
/// configuration says.
@MainActor
final class SessionBackdropRenderTests {
    private struct RGB: CustomStringConvertible {
        var red: Double, green: Double, blue: Double

        func distance(to other: RGB) -> Double {
            max(abs(red - other.red), abs(green - other.green), abs(blue - other.blue))
        }

        func mixed(with other: RGB, _ share: Double) -> RGB {
            RGB(red: red + (other.red - red) * share, green: green + (other.green - green) * share, blue: blue + (other.blue - blue) * share)
        }

        var description: String { String(format: "(%.3f, %.3f, %.3f)", red, green, blue) }
    }

    /// Points from the content's top left.
    private struct Snapshot {
        let bytes: [UInt8]
        let width: Int
        let height: Int

        func color(_ point: CGPoint) -> RGB {
            let offset = (Int(point.y) * width + Int(point.x)) * 4
            return RGB(red: Double(bytes[offset]) / 255, green: Double(bytes[offset + 1]) / 255, blue: Double(bytes[offset + 2]) / 255)
        }
    }

    private static let tolerance = 0.03

    private let images: ProjectBackgroundFixture
    private var fixtures: [SessionDetailFixture] = []

    init() throws { images = try ProjectBackgroundFixture() }

    @MainActor deinit { for fixture in fixtures { fixture.tearDown() } }

    // MARK: - Fixtures

    private func gradient(blue: Double = 0.5) throws -> String {
        let side = 256
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                bytes[(y * side + x) * 4] = UInt8(x)
                bytes[(y * side + x) * 4 + 1] = UInt8(y)
                bytes[(y * side + x) * 4 + 2] = UInt8(blue * 255)
            }
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let image = try #require(CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let data = NSMutableData()
        let output = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, image, nil)
        #expect(CGImageDestinationFinalize(output))
        let folder = images.projectFolder.appendingPathComponent(BackgroundTestImage.digest(of: data as Data))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("gradient.png")
        try (data as Data).write(to: file)
        return file.path
    }

    private func value(_ path: String, imageOpacity: Double = 1, terminalOpacity: Double = 1, cells: Bool = false) -> TerminalBackgroundSettings {
        TerminalBackgroundSettings(imagePath: path, fit: .stretch, imageOpacity: imageOpacity, terminalOpacity: terminalOpacity, opacityAffectsCells: cells)
    }

    /// One Session with `background`, shown in its window.
    private func host(_ background: TerminalBackgroundSettings?, arrange: (AppStateStore, SessionRuntime) -> Void = { _, _ in }) async throws -> (SessionDetailFixture, SessionRuntime) {
        let session = images.session()
        let store = images.appStore(sessions: [session])
        session.setBackgroundOverride(background)
        await session.pictureLoad?.value
        let fixture = SessionDetailFixture(store: store) { store, _ in arrange(store, session) }
        fixtures.append(fixture)
        await fixture.probe.settleConverged()
        return (fixture, session)
    }

    private func terminals(_ fixture: SessionDetailFixture) -> [AppTerminalView] {
        fixture.probe.allViews().compactMap { $0 as? AppTerminalView }.filter { !$0.isHidden }
    }

    private func snapshot(_ fixture: SessionDetailFixture) throws -> Snapshot {
        var standIns: [CALayer] = []
        for view in terminals(fixture) {
            let tab = try #require(TerminalHostStore.shared.tabID(for: view).flatMap { TerminalHostStore.shared.tabRuntime(forTabID: $0) })
            let line = backgroundLines(tab).first { $0.hasPrefix("background-opacity = ") }
            let opacity = line.flatMap { Double($0.dropFirst("background-opacity = ".count)) } ?? 1
            let color = tab.terminal.controller.backgroundColor
            let terminal = try #require(view.layer)
            let standIn = CALayer()
            standIn.frame = terminal.frame
            standIn.backgroundColor = CGColor(srgbRed: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255, blue: CGFloat(color.blue) / 255, alpha: opacity)
            terminal.superlayer?.insertSublayer(standIn, above: terminal)
            terminal.opacity = 0
            standIns.append(standIn)
        }
        defer {
            for standIn in standIns { standIn.removeFromSuperlayer() }
            for view in terminals(fixture) { view.layer?.opacity = 1 }
        }
        CATransaction.flush()
        let root = fixture.probe.root
        let layer = try #require(root.layer)
        let width = Int(root.bounds.width)
        let height = Int(root.bounds.height)
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        if layer.contentsAreFlipped() {
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
        }
        layer.render(in: context)
        let data = try #require(context.data)
        return Snapshot(bytes: Array(UnsafeRawBufferPointer(start: data, count: width * height * 4)), width: width, height: height)
    }

    /// In the content's top left coordinates.
    private func frame(of view: NSView, in fixture: SessionDetailFixture) -> CGRect {
        let root = fixture.probe.root
        let rect = view.convert(view.bounds, to: root)
        return root.isFlipped ? rect : CGRect(x: rect.minX, y: root.bounds.height - rect.maxY, width: rect.width, height: rect.height)
    }

    private func pictureView(_ fixture: SessionDetailFixture) -> SpanningPictureView? {
        fixture.probe.allViews().lazy.compactMap { $0 as? SpanningPictureView }.first
    }

    private func picture(at point: CGPoint, in area: CGRect, blue: Double = 0.5) -> RGB {
        RGB(red: (point.x - area.minX) / area.width, green: (point.y - area.minY) / area.height, blue: blue)
    }

    private func expectPicture(_ snapshot: Snapshot, at points: [CGPoint], in area: CGRect, blue: Double = 0.5, sourceLocation: SourceLocation = #_sourceLocation) {
        for point in points {
            let actual = snapshot.color(point)
            let expected = picture(at: point, in: area, blue: blue)
            #expect(actual.distance(to: expected) < Self.tolerance, "at \(point): \(actual), expected \(expected)", sourceLocation: sourceLocation)
        }
    }

    // MARK: - One picture

    @Test func onePictureRunsOnAcrossADivider() async throws {
        let (fixture, session) = try await host(value(try gradient())) { store, session in
            if let id = session.tree.allPanes.first?.id { store.splitPane(id: id, direction: .horizontal) }
        }
        let area = try frame(of: #require(pictureView(fixture)), in: fixture)
        let frames = terminals(fixture).map { frame(of: $0, in: fixture) }.sorted { $0.minX < $1.minX }
        try #require(frames.count == 2)
        #expect(area.contains(frames[0]) && area.contains(frames[1]))
        let shot = try snapshot(fixture)
        for y in [0.2, 0.5, 0.8].map({ frames[0].minY + frames[0].height * $0 }) {
            let left = CGPoint(x: frames[0].maxX - 4, y: y)
            let right = CGPoint(x: frames[1].minX + 4, y: y)
            expectPicture(shot, at: [left, right, CGPoint(x: frames[0].minX + 20, y: y), CGPoint(x: frames[1].maxX - 20, y: y)], in: area)
            // The divider is a line over the picture: near its color, not a gap.
            let divider = shot.color(CGPoint(x: (frames[0].maxX + frames[1].minX) / 2, y: y))
            #expect(divider.distance(to: picture(at: left, in: area)) < 0.25, "divider \(divider)")
        }

        let before = pictureView(fixture)
        guard case .split(let id, _, _, _, _) = session.tree.root else { throw CocoaError(.featureUnsupported) }
        session.tree.updateRatio(forSplitID: id, to: 0.3)
        await fixture.probe.settleConverged()
        #expect(pictureView(fixture) === before)
        #expect(try frame(of: #require(pictureView(fixture)), in: fixture) == area, "a divider drag must not move the picture")
        let moved = try snapshot(fixture)
        expectPicture(moved, at: [CGPoint(x: area.midX, y: area.midY), CGPoint(x: area.minX + 40, y: area.midY)], in: area)
    }

    @Test func aWindowResizeScalesTheOnePicture() async throws {
        let (fixture, _) = try await host(value(try gradient()))
        fixture.probe.resize(to: CGSize(width: 900, height: 560))
        await fixture.probe.settleConverged()
        let area = try frame(of: #require(pictureView(fixture)), in: fixture)
        let terminal = try frame(of: #require(terminals(fixture).first), in: fixture)
        #expect(area.width < 900)
        expectPicture(try snapshot(fixture), at: [
            CGPoint(x: terminal.minX + 10, y: terminal.minY + 10), CGPoint(x: terminal.midX, y: terminal.midY), CGPoint(x: terminal.maxX - 10, y: terminal.maxY - 10),
        ], in: area)
    }

    /// The Theme's color covers the picture by what Image Opacity leaves, also
    /// when the terminal paints a part of it.
    @Test(arguments: [false, true])
    func theThemesColorTintsThePicture(cells: Bool) async throws {
        let (fixture, session) = try await host(value(try gradient(), imageOpacity: 0.4, terminalOpacity: cells ? 0.999 : 1, cells: cells))
        let area = try frame(of: #require(pictureView(fixture)), in: fixture)
        let terminal = try frame(of: #require(terminals(fixture).first), in: fixture)
        let theme = session.tree.allPanes[0].tabs[0].terminal.controller.backgroundColor
        let color = RGB(red: Double(theme.red) / 255, green: Double(theme.green) / 255, blue: Double(theme.blue) / 255)
        let shot = try snapshot(fixture)
        for x in [0.1, 0.5, 0.9] {
            let point = CGPoint(x: terminal.minX + terminal.width * x, y: terminal.midY)
            let expected = color.mixed(with: picture(at: point, in: area), 0.4)
            #expect(shot.color(point).distance(to: expected) < Self.tolerance, "\(shot.color(point)), expected \(expected)")
        }
    }

    @Test func aPaneWithItsOwnBackgroundCoversThePicture() async throws {
        let (fixture, _) = try await host(value(try gradient())) { store, session in
            guard let id = session.tree.allPanes.first?.id else { return }
            store.splitPane(id: id, direction: .horizontal)
            session.tree.allPanes[1].setBackgroundOverride(.off)
        }
        let area = try frame(of: #require(pictureView(fixture)), in: fixture)
        let frames = terminals(fixture).map { frame(of: $0, in: fixture) }.sorted { $0.minX < $1.minX }
        let shot = try snapshot(fixture)
        let covered = CGPoint(x: frames[1].midX, y: frames[1].midY)
        expectPicture(shot, at: [CGPoint(x: frames[0].midX, y: frames[0].midY)], in: area)
        #expect(shot.color(covered).distance(to: picture(at: covered, in: area)) > 0.2)
    }

    // MARK: - Views

    private static func content(_ kind: PaneContentKind) -> (any PaneContentLifecycle)? {
        switch kind {
        case .logs:
            return LogsPaneContent(settings: LogsStreamSettings(predicate: "subsystem == \"com.example\""), source: FakeLogsSource())
        case .lmStudioDashboard:
            // Without LM Studio: a visible one would start the real `lms`.
            let content = LMStudioDashboardPaneContent()
            content.cliExecutableURLProvider = { nil }
            content.fetchModels = { throw URLError(.cannotConnectToHost) }
            return content
        default:
            return nil
        }
    }

    /// Hosts one terminal with a view of `kind` to its right. Returns the view
    /// Pane's body, below its header.
    private func hostView(_ kind: PaneContentKind, _ background: TerminalBackgroundSettings?) async throws -> (SessionDetailFixture, CGRect) {
        let (fixture, _) = try await host(background) { store, session in
            guard let id = session.tree.allPanes.first?.id else { return }
            store.splitPane(id: id, direction: .horizontal, kind: kind, contentFactory: { _ in Self.content(kind) })
        }
        let terminal = try frame(of: #require(terminals(fixture).first), in: fixture)
        let root = fixture.probe.root.bounds
        return (fixture, CGRect(x: terminal.maxX + 4, y: terminal.minY, width: root.width - terminal.maxX - 4, height: terminal.height))
    }

    /// The Pane's own color: `chromeBackground` of the Theme the fixture's store uses.
    private func viewColor(_ fixture: SessionDetailFixture) throws -> RGB {
        let chrome = fixture.store.themeChrome(for: fixture.windowRuntime)
        let color = try #require(NSColor(chrome.chromeBackground ?? Color(nsColor: .windowBackgroundColor)).usingColorSpace(.sRGB))
        return RGB(red: color.redComponent, green: color.greenComponent, blue: color.blueComponent)
    }

    /// The share of a grid of points in `body` whose color is `expected` there.
    private func share(_ shot: Snapshot, in body: CGRect, _ expected: (CGPoint) -> RGB) -> Double {
        var matches = 0
        var count = 0
        for x in stride(from: body.minX + 8, to: body.maxX - 20, by: 12) {
            for y in stride(from: body.minY + body.height * 0.4, to: body.maxY - 8, by: 12) {
                let point = CGPoint(x: x, y: y)
                count += 1
                if shot.color(point).distance(to: expected(point)) < Self.tolerance { matches += 1 }
            }
        }
        return Double(matches) / Double(count)
    }

    /// `.systemMetrics` stands for every kind here: with no content it is the
    /// shell that all of them share.
    @Test(arguments: [PaneContentKind.systemMetrics, .logs, .lmStudioDashboard])
    func aViewLetsThePictureThroughAndKeepsItsMinimumOfColor(kind: PaneContentKind) async throws {
        let (fixture, body) = try await hostView(kind, value(try gradient()))
        let area = try frame(of: #require(pictureView(fixture)), in: fixture)
        let color = try viewColor(fixture)
        let shot = try snapshot(fixture)
        let matching = share(shot, in: body) { color.mixed(with: picture(at: $0, in: area), 1 - SpanningBackground.minimumViewCover) }
        #expect(matching > 0.6, "\(kind): \(matching)")
        let header = CGPoint(x: body.midX, y: body.minY - 8)
        #expect(shot.color(header).distance(to: color) < Self.tolerance, "the header stays solid: \(shot.color(header))")
    }

    @Test(arguments: [nil, TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.4)])
    func aViewWithoutAPictureIsSolid(background: TerminalBackgroundSettings?) async throws {
        let (fixture, body) = try await hostView(.systemMetrics, background)
        let color = try viewColor(fixture)
        let matching = share(try snapshot(fixture), in: body) { _ in color }
        #expect(matching > 0.6, "\(matching)")
    }

    // MARK: - Sessions

    @Test func aSessionSwitchShowsTheOtherPictureInTheSameUpdate() async throws {
        let (fixture, first) = try await host(value(try gradient()))
        let second = fixture.windowRuntime.addSession()
        second.setBackgroundOverride(value(try gradient(blue: 1)))
        await second.pictureLoad?.value
        let plain = fixture.windowRuntime.addSession()
        await fixture.probe.settleConverged()

        fixture.windowRuntime.setSelectedSession(id: second.id)
        fixture.probe.window.layoutIfNeeded()
        let area = try frame(of: #require(pictureView(fixture)), in: fixture)
        let middle = CGPoint(x: area.midX, y: area.midY)
        expectPicture(try snapshot(fixture), at: [middle], in: area, blue: 1)

        fixture.windowRuntime.setSelectedSession(id: first.id)
        fixture.probe.window.layoutIfNeeded()
        expectPicture(try snapshot(fixture), at: [middle], in: area)

        fixture.windowRuntime.setSelectedSession(id: plain.id)
        fixture.probe.window.layoutIfNeeded()
        #expect(pictureView(fixture) == nil)
        await fixture.probe.settleConverged()
    }

    @Test func twoWindowsShowOneDecodedPicture() async throws {
        let path = try gradient()
        let (first, session) = try await host(value(path))
        let (second, other) = try await host(value(path))
        #expect(session.spanningPicture === other.spanningPicture)
        #expect(pictureView(first) != nil && pictureView(second) != nil)
    }

    // MARK: - Without a picture, and events

    @Test func aSessionWithoutAnImageHasNoPictureLayer() async throws {
        let (fixture, _) = try await host(nil)
        #expect(pictureView(fixture) == nil)
        let (translucent, _) = try await host(TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.5))
        #expect(pictureView(translucent) == nil)
        let (missing, _) = try await host(value("/tmp/batty-no-such-folder/a.png"))
        #expect(pictureView(missing) == nil)
    }

    @Test func thePictureIsBehindTheTerminalsAndTakesNoEvents() async throws {
        let (fixture, _) = try await host(value(try gradient()))
        let view = try #require(pictureView(fixture))
        let order = fixture.probe.allViews()
        let terminal = try #require(terminals(fixture).first)
        #expect(try #require(order.firstIndex { $0 === view }) < #require(order.firstIndex { $0 === terminal }))
        #expect(view.hitTest(NSPoint(x: view.frame.midX, y: view.frame.midY)) == nil)
        #expect(view.registeredDraggedTypes.isEmpty)
        #expect(!view.acceptsFirstResponder)
        #expect(!view.mouseDownCanMoveWindow)
        let root = fixture.probe.root
        let center = terminal.convert(NSPoint(x: terminal.bounds.midX, y: terminal.bounds.midY), to: root.superview)
        #expect(root.hitTest(center) === terminal)
    }
}
