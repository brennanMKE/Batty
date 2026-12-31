// MyImagesPickerTests.swift

import AppKit
import CoreGraphics
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// What the real `BackgroundImagesView` shows of the images in the library:
/// two in one row. Texts are told apart by their number of characters.
@MainActor
struct MyImagesPickerTests {
    private static let used = "Harbor lights at night", unused = "Mountain top"
    private static let project = "Boats of the harbor"

    private let f: ProjectBackgroundFixture
    private let store: AppStateStore

    init() throws {
        f = try ProjectBackgroundFixture()
        store = f.appStore()
    }

    /// The path of a library image in one plain color.
    private func add(_ name: String, red: CGFloat) async throws -> String {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: red, green: 0.4, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        let image = NSBitmapImageRep(cgImage: try #require(context.makeImage()))
        let folder = f.base.appendingPathComponent("made-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(name).png")
        try #require(image.representation(using: .png, properties: [:])).write(to: file)
        return try await f.imageLibrary.add(from: file).path
    }

    private func show(current: String?, _ read: (HeaderSnapshot) async throws -> Void) async throws {
        let model = store.backgroundImages
        await model.refresh()
        try #require(model.entries.count == 2)
        // Made before, so that the cells get them without a wait for the disk.
        for entry in model.entries { try #require(await model.thumbnailer.thumbnail(for: entry).state == .usable) }
        let snapshot = HeaderSnapshot(
            BackgroundImagesView(model: model, current: current, onPick: { _ in }, onClose: {}), size: CGSize(width: 620, height: 460))
        defer { snapshot.probe.tearDown() }
        await snapshot.wait { snapshot.text(Self.used) != nil && snapshot.text(Self.unused) != nil }
        try await read(snapshot)
    }

    /// 40 pt above the name is inside the picture.
    private func picture(above name: String, in snapshot: HeaderSnapshot) throws -> NSColor {
        let frame = try #require(snapshot.text(name)?.frame)
        return try ProbePicture(snapshot.probe.root).color(at: CGPoint(x: frame.minX + 85, y: frame.minY - 60))
    }

    @Test func eachImageShowsItsPictureItsNameItsSizeAndItsUse() async throws {
        let path = try await add(Self.used, red: 1)
        _ = try await add(Self.unused, red: 0)
        try store.projectStore.upsert(f.project(name: Self.project, background: projectBackgroundValue(path: path)))
        try await show(current: path) { snapshot in
            for (name, red, use) in [(Self.used, 1.0, "Project \(Self.project)"), (Self.unused, 0, "Not in use")] {
                let color = NSColor(srgbRed: red, green: 0.4, blue: 0.6, alpha: 1)
                await snapshot.wait { snapshot.text(name) != nil && ((try? picture(above: name, in: snapshot))?.distance(to: color) ?? 1) < 0.1 }
                let title = try #require(snapshot.text(name)?.frame)
                let entry = try #require(store.backgroundImages.entries.first { $0.name == name })
                let size = ByteCountFormatter.string(fromByteCount: entry.sizeInBytes, countStyle: .file)
                /// The lines under the name, in the same cell.
                let lines = snapshot.texts.filter { abs($0.frame.minX - title.minX) < 1 && $0.frame.minY > title.minY && $0.frame.minY < title.maxY + 40 }
                #expect(lines.sorted { $0.frame.minY < $1.frame.minY }.map(\.characters) == [size.count, use.count], "\(name): \(snapshot.texts)")
            }
        }
    }

    /// The outline is on the left edge of the current image's cell only.
    @Test func theCurrentImageOpensSelected() async throws {
        let paths = [try await add(Self.used, red: 1), try await add(Self.unused, red: 0)]
        func edge(_ name: String, _ snapshot: HeaderSnapshot) throws -> NSColor {
            let frame = try #require(snapshot.text(name)?.frame)
            return try ProbePicture(snapshot.probe.root).color(at: CGPoint(x: frame.minX + 1, y: frame.minY - 60))
        }
        for (current, name, other) in [(paths[0], Self.used, Self.unused), (paths[1], Self.unused, Self.used)] {
            try await show(current: current) { snapshot in
                await snapshot.probe.settleConverged()
                let selected = try edge(name, snapshot), plain = try edge(other, snapshot)
                #expect(selected.distance(to: plain) > 0.1, "\(name): \(selected), \(other): \(plain)")
                let segments = try #require(snapshot.controls.lazy.compactMap { $0.control as? NSSegmentedControl }.first)
                #expect(segments.selectedSegment == 0, "not on My Images")
            }
        }
    }
}
