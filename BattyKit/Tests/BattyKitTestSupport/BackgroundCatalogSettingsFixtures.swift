// BackgroundCatalogSettingsFixtures.swift

import Foundation
@testable import BattyKit

/// Serves catalogs of real PNGs through the fixture's fake fetcher.
@MainActor
struct HostedCatalogServer {
    let fetcher: FakeBackgroundCatalogFetcher

    func url(_ catalogURL: URL, _ name: String) -> URL {
        URL(string: name, relativeTo: catalogURL)!.absoluteURL
    }

    @discardableResult
    func serve(_ catalogURL: URL, ids: [String] = ["one", "two"], etag: String? = "\"c1\"", lastModified: String? = nil) throws -> Data {
        var images: [[String: Any]] = []
        for (index, id) in ids.enumerated() {
            fetcher.set(.ok(try BackgroundTestImage.encoded(width: 64 + index, height: 48)), for: url(catalogURL, "\(id).png"))
            fetcher.set(.ok(try BackgroundTestImage.encoded(width: 32, height: 24)), for: url(catalogURL, "\(id)-thumb.png"))
            images.append(["title": "Picture \(id)", "full": "\(id).png", "thumbnail": "\(id)-thumb.png"])
        }
        let body = CatalogJSON.data(["sets": [["name": "Set \(catalogURL.host ?? "")", "images": images]]])
        fetcher.set(.ok(body, etag: etag, lastModified: lastModified), for: catalogURL)
        return body
    }
}
