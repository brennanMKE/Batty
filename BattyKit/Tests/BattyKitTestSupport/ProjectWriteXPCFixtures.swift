// ProjectWriteXPCFixtures.swift

import BattyXPCCore
import Foundation
@testable import BattyKit

/// A Background Sets catalog served by the fixture's fake fetcher.
@MainActor
enum HostedCatalogFixture {
    static let catalogURL = BackgroundCatalog.builtInURL
    static let imageURL = URL(string: "https://batty.sstools.co/backgrounds/one-01.png")!
    static let setName = "Set one"
    static let title = "Title one-01"

    static func serve(_ fixture: ProjectBackgroundFixture, browsed: Bool = true, image: Bool = true) throws {
        fixture.catalogFetcher.set(.ok(CatalogJSON.data(CatalogJSON.catalog())), for: catalogURL)
        if image {
            fixture.catalogFetcher.set(.ok(try BackgroundTestImage.encoded()), for: imageURL)
        }
        if browsed { SettingsPreference.markBackgroundCatalogsBrowsed(defaults: fixture.testDefaults.defaults) }
    }
}
