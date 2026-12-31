// AppStateStoreMemoryPressureTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
struct AppStateStoreMemoryPressureTests {
    private let f: ProjectBackgroundFixture

    init() throws { f = try ProjectBackgroundFixture() }

    @Test func releaseMemoryForPressureClearsThePickerThumbnails() async throws {
        let store = f.appStore()
        let data = try BackgroundTestImage.encoded(width: 64)
        let digest = BackgroundTestImage.digest(of: data)
        let folder = f.libraryFolder.appendingPathComponent(digest, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("photo.png")
        try data.write(to: file)
        let entry = BackgroundImageEntry(digest: digest, path: file.path, name: "photo", sizeInBytes: Int64(data.count), addedAt: Date())

        let thumbnailer = store.backgroundImages.thumbnailer
        #expect(await thumbnailer.thumbnail(for: entry).state == .usable)
        #expect(await thumbnailer.hasMemo(for: entry))

        await store.releaseMemoryForPressure().value
        #expect(await !thumbnailer.hasMemo(for: entry))
    }
}
