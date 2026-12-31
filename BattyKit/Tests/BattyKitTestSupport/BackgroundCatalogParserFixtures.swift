// BackgroundCatalogParserFixtures.swift

import Foundation
@testable import BattyKit

/// A catalog as JSON objects, so each test changes one field.
nonisolated enum CatalogJSON {
    static let url = URL(string: "https://batty.sstools.co/backgrounds/catalog.json")!

    static func image(_ name: String) -> [String: Any] {
        ["title": "Title \(name)", "full": "\(name).png", "thumbnail": "\(name)-thumb.png"]
    }

    static func set(_ name: String, images: [[String: Any]]) -> [String: Any] {
        ["name": "Set \(name)", "images": images]
    }

    static func catalog(sets: [[String: Any]] = [set("one", images: [image("one-01"), image("one-02")])]) -> [String: Any] {
        ["sets": sets]
    }

    static func data(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    static func parse(_ object: Any) throws(BackgroundCatalogError) -> BackgroundCatalog {
        try BackgroundCatalogParser.parse(data(object), catalogURL: url)
    }

    static func error(_ object: Any) -> BackgroundCatalogError? {
        do {
            _ = try parse(object)
            return nil
        } catch {
            return error
        }
    }

    /// Sets `value` at a dotted path such as `sets[0].images[1].full`; nil removes the key.
    static func setting(_ path: String, to value: Any?, in object: [String: Any] = catalog()) -> [String: Any] {
        var parts: [Any] = []
        for component in path.split(separator: ".") {
            var text = Substring(component)
            if let bracket = text.firstIndex(of: "[") {
                parts.append(String(text[..<bracket]))
                text = text[bracket...]
                while let open = text.firstIndex(of: "["), let close = text.firstIndex(of: "]") {
                    parts.append(Int(text[text.index(after: open)..<close])!)
                    text = text[text.index(after: close)...]
                }
            } else {
                parts.append(String(text))
            }
        }
        return apply(parts[...], value: value, to: object) as! [String: Any]
    }

    private static func apply(_ parts: ArraySlice<Any>, value: Any?, to node: Any) -> Any {
        guard let first = parts.first else { return value as Any }
        let rest = parts.dropFirst()
        if let key = first as? String, var dict = node as? [String: Any] {
            if rest.isEmpty {
                dict[key] = value
            } else {
                dict[key] = apply(rest, value: value, to: dict[key] as Any)
            }
            return dict
        }
        if let index = first as? Int, var array = node as? [Any] {
            array[index] = rest.isEmpty ? value as Any : apply(rest, value: value, to: array[index])
            return array
        }
        return node
    }
}
