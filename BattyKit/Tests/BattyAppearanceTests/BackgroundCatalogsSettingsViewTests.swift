// BackgroundCatalogsSettingsViewTests.swift

import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Settings › Appearance › Background Catalogs as the user sees it.
/// Texts are told apart by their number of characters.
@MainActor
struct BackgroundCatalogsSettingsViewTests {
    private static let builtInTitle = "Batty (built in)"
    private static let notFound = "Not found (404)"
    private let f: ProjectBackgroundFixture
    private let store: AppStateStore
    private let userURL = URL(string: "https://catalogs.example.com/catalog.json")!
    private var hosted: HostedBackgroundsModel { store.backgroundImages.hosted }

    init() throws {
        f = try ProjectBackgroundFixture()
        store = f.appStore()
    }

    private func addCatalog() async throws {
        try HostedCatalogServer(fetcher: f.catalogFetcher).serve(userURL)
        #expect(await hosted.addCatalog(userURL.absoluteString) == .success(userURL))
    }

    private func show(_ read: (HeaderSnapshot) async throws -> Void) async rethrows {
        let view = Form { BackgroundCatalogsSettingsSection(hosted: hosted) }.formStyle(.grouped).defaultAppStorage(f.testDefaults.defaults)
        let snapshot = HeaderSnapshot(view, size: CGSize(width: 620, height: 700))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        try await read(snapshot)
    }

    @Test func onlyAnAddedCatalogCanBeRemoved() async throws {
        try await addCatalog()
        try await show { snapshot in
            let builtIn = try #require(snapshot.frames(of: Self.builtInTitle).first, "\(snapshot.texts)")
            let added = try #require(snapshot.frames(of: userURL.host()!).first)
            let remove = snapshot.frames(of: "Remove")
            #expect(remove.count == 1 && remove.allSatisfy { abs($0.midY - added.midY) < 12 }, "\(remove) \(added)")
            #expect(snapshot.frames(of: "Check Now").filter { $0.minX > builtIn.maxX }.count == 2 && builtIn.maxY < added.minY)
            await hosted.removeCatalog(userURL)
            await snapshot.probe.pump { snapshot.frames(of: userURL.host()!).isEmpty }
            #expect(snapshot.frames(of: Self.builtInTitle).count == 1 && snapshot.frames(of: "Remove").isEmpty)
        }
    }

    @Test func aMissingCatalogShowsItsErrorOnItsRowOnly() async throws {
        try await addCatalog()
        try await show { snapshot in
            #expect(snapshot.frames(of: Self.notFound).isEmpty)
            f.catalogFetcher.set(.failure(.notFound), for: userURL)
            // The view compares with the real time: a day later the row says since when.
            f.clock.setWallClock(Date())
            let added = try #require(snapshot.frames(of: userURL.host()!).first)
            await hosted.refresh(userURL)
            await snapshot.probe.pump { !snapshot.frames(of: Self.notFound).isEmpty }
            let errors = snapshot.frames(of: Self.notFound)
            #expect(errors.count == 1 && errors.allSatisfy { $0.minY > added.maxY }, "\(errors) \(added)")
        }
    }
}
