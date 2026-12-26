// BackgroundSetsRowLayoutTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit

/// The real `BackgroundSetsView` with one set of two images, wide enough for
/// both in one row. Texts are told apart by their number of characters.
@MainActor
struct BackgroundSetsRowLayoutTests {
    private static let size = CGSize(width: 620, height: 460)
    private static let first = "First picture"
    private static let second = "The second picture"
    private static let failure = "Not found (404)"
    private static let noMatches = "No backgrounds match \u{201C}zzz\u{201D}"

    private let f: ProjectBackgroundFixture
    private let store: AppStateStore
    private var hosted: HostedBackgroundsModel { store.backgroundImages.hosted }

    init() throws {
        f = try ProjectBackgroundFixture()
        store = f.appStore()
    }

    private static func url(_ name: String) -> URL {
        URL(string: "https://batty.sstools.co/backgrounds/\(name)")!
    }

    private static func id(_ title: String) -> String { title == first ? "first" : "second" }

    private static func key(_ title: String) -> HostedImageKey { HostedImageKey(url: url("\(id(title)).png")) }

    /// The catalog without its files: a download fails, and no thumbnail that
    /// loads later than another changes the colors at a cell's edge.
    private func loadCatalog() async throws {
        var images: [[String: Any]] = []
        for title in [Self.first, Self.second] {
            images.append(["title": title, "full": "\(Self.id(title)).png", "thumbnail": "\(Self.id(title))-thumb.png"])
        }
        f.catalogFetcher.set(.ok(CatalogJSON.data(["sets": [["name": "Pictures", "images": images]]])), for: BackgroundCatalog.builtInURL)
        await hosted.browseAppeared()
    }

    private func withView(current: HostedImageKey? = nil, query: String = "", _ read: (HeaderSnapshot) throws -> Void) async rethrows {
        try await withSnapshot(BackgroundSetsView(model: store.backgroundImages, current: current, query: query, onPick: { _ in }, onClose: {}), read)
    }

    private func withSnapshot(_ view: some View, _ read: (HeaderSnapshot) throws -> Void) async rethrows {
        let snapshot = HeaderSnapshot(view, size: Self.size)
        await snapshot.probe.settleConverged()
        defer { snapshot.probe.tearDown() }
        try read(snapshot)
    }

    private func text(_ string: String, in snapshot: HeaderSnapshot) -> HeaderSnapshot.TextItem? {
        snapshot.texts.first { $0.characters == string.count }
    }

    @Test func aFailedCellLinesUpWithItsNeighbour() async throws {
        try await loadCatalog()
        let image = try #require(hosted.catalogs.first?.catalog?.allImages.last)
        #expect(await hosted.select(image).value == nil)
        try await withView { snapshot in
            let failure = try #require(text(Self.failure, in: snapshot), "the cell shows no failure: \(snapshot.texts)")
            let first = try #require(text(Self.first, in: snapshot))
            let second = try #require(text(Self.second, in: snapshot))
            #expect(first.frame.maxX < second.frame.minX, "the two cells aren't in one row")
            #expect(failure.frame.minY >= second.frame.maxY - 1)
            #expect(abs(first.frame.minY - second.frame.minY) < 0.5, "\(first) and \(second)")
        }
    }

    @Test func aFilterWithoutMatchesSaysSo() async throws {
        try await loadCatalog()
        await withView { snapshot in
            #expect(text(Self.first, in: snapshot) != nil && text(Self.second, in: snapshot) != nil)
            #expect(text(Self.noMatches, in: snapshot) == nil)
        }
        await withView(query: "zzz") { snapshot in
            #expect(text(Self.noMatches, in: snapshot) != nil, "\(snapshot.texts)")
            #expect(text(Self.first, in: snapshot) == nil && text(Self.second, in: snapshot) == nil)
        }
    }

    /// The outline is drawn on the left edge of the current image's cell only.
    @Test func theCurrentImageOpensSelected() async throws {
        try await loadCatalog()
        try await withView(current: Self.key(Self.second)) { snapshot in
            let selected = try leftEdge(above: Self.second, in: snapshot)
            let other = try leftEdge(above: Self.first, in: snapshot)
            #expect(Self.distance(selected, other) > 0.1, "selected \(selected), other \(other)")
        }
        try await withView { snapshot in
            let second = try leftEdge(above: Self.second, in: snapshot)
            let first = try leftEdge(above: Self.first, in: snapshot)
            #expect(Self.distance(second, first) < 0.01, "\(second) and \(first)")
        }
    }

    /// The whole picker, given the path of a downloaded image of the set.
    @Test func thePickerOpensOnTheCurrentSetImage() async throws {
        try await loadCatalog()
        f.catalogFetcher.set(.ok(try BackgroundTestImage.encoded(width: 64, height: 40)), for: Self.key(Self.second).url)
        let image = try #require(hosted.catalogs.first?.catalog?.allImages.last)
        let path = try #require(await hosted.select(image).value)
        try await withSnapshot(BackgroundImagesView(model: store.backgroundImages, current: path, onPick: { _ in }, onClose: {})) { snapshot in
            let selected = try leftEdge(above: Self.second, in: snapshot)
            let other = try leftEdge(above: Self.first, in: snapshot)
            #expect(Self.distance(selected, other) > 0.1, "selected \(selected), other \(other)")
        }
    }

    private static func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
        max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent), abs(a.blueComponent - b.blueComponent))
    }

    /// The color 1 pt inside the picture's left edge, 40 pt above the cell's title.
    private func leftEdge(above title: String, in snapshot: HeaderSnapshot) throws -> NSColor {
        let frame = try #require(text(title, in: snapshot)?.frame)
        let root = snapshot.probe.root
        let bitmap = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / root.bounds.width
        return try #require(bitmap.colorAt(x: Int((frame.minX + 1) * scale), y: Int((frame.minY - 40) * scale))?.usingColorSpace(.sRGB))
    }
}
