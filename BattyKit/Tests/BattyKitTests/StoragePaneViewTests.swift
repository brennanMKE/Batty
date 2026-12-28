// StoragePaneViewTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit

@MainActor
struct StoragePaneViewTests {
    private static func volume(_ name: String, kind: StorageVolumeKind, free: Int64, important: Int64? = nil, state: StorageVolumeState = .ok) -> StorageVolume {
        StorageVolume(name: name, mountPath: "/Volumes/\(name)", fileSystem: "APFS", kind: kind, bus: "USB", isStartup: kind == .internal,
                      totalBytes: 1_000_000_000_000, freeBytes: free, importantBytes: important, state: state)
    }

    /// The view drawn into a picture, never on screen.
    private func picture(_ volumes: [StorageVolume]?, width: CGFloat) throws -> Data {
        let source = FakeStorageSource()
        let content = StoragePaneContent(source: source)
        content.setUp(visible: true)
        defer { content.tearDown() }
        if let volumes { source.deliver(StorageSnapshot(volumes: volumes, sampledAt: Date(timeIntervalSince1970: 0))) }
        let size = CGSize(width: width, height: 420)
        let view = NSHostingView(rootView: StoragePaneView(content: content).frame(width: size.width, height: size.height).background(.white).environment(\.colorScheme, .light))
        view.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    /// Each state draws, and looks different from the others.
    @Test(arguments: [640, 170] as [CGFloat])
    func rendersEveryState(width: CGFloat) throws {
        let startup = Self.volume("Macintosh HD", kind: .internal, free: 300_000_000_000, important: 600_000_000_000)
        let states: [(String, [StorageVolume]?)] = [
            ("first-read", nil),
            ("no-external", [startup]),
            ("checking", [startup, Self.volume("Share", kind: .network, free: 0, state: .checking)]),
            ("not-responding", [startup, Self.volume("Share", kind: .network, free: 0, state: .notResponding)]),
            ("nearly-full", [startup, Self.volume("Share", kind: .network, free: 80_000_000_000)]),
            ("critical", [startup, Self.volume("Share", kind: .network, free: 8_000_000_000)]),
        ]
        var seen: Set<Data> = []
        for (name, volumes) in states {
            let png = try picture(volumes, width: width)
            #expect(seen.insert(png).inserted, "\(name) looks like another state")
        }
    }
}
