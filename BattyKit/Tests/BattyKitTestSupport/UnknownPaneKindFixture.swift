// UnknownPaneKindFixture.swift

import Foundation
import Testing
@testable import BattyKit

/// A Pane of a kind no build knows, stored next to a terminal Pane. Every
/// field is non-default: nested objects, a mixed array, a non-terminal
/// `tabs` and a hidden flag.
@MainActor
enum UnknownPaneKindFixture {
    static let paneJSON = #"{"kind":"future-view","isHidden":true,"source":{"predicate":"subsystem == \"co.example\"","level":3},"tabs":[{"workingDirectory":"web","startupCommand":"tail -f x"}],"presets":["errors",1.5,null,false]}"#

    static let terminalJSON = #"{"kind":"terminal","tabs":[{"title":"server","workingDirectory":"web","startupCommand":"npm start"}]}"#

    static let layoutJSON = #"{"root":{"type":"split","direction":"horizontal","children":[{"type":"pane","pane":\#(terminalJSON)},{"type":"pane","pane":\#(paneJSON)}]}}"#

    static var paneObject: NSDictionary { object(paneJSON) }

    static func object(_ json: String) -> NSDictionary {
        object(Data(json.utf8))
    }

    static func object(_ data: Data) -> NSDictionary {
        (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary ?? [:]
    }

    static func layout() throws -> ProjectLayout {
        try JSONDecoder().decode(ProjectLayout.self, from: Data(layoutJSON.utf8))
    }

    /// `data`, an encoded object, with its `key` replaced by the fixture's
    /// layout.
    static func splicingLayout(into data: Data, key: String = "layout") throws -> Data {
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary).mutableCopy() as! NSMutableDictionary
        object[key] = try JSONSerialization.jsonObject(with: Data(layoutJSON.utf8))
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// The stored object of the layout's second slot in an encoded value
    /// whose layout sits under `layoutPath`.
    static func unknownPaneObject(in data: Data, layoutPath: [String] = ["layout"]) -> NSDictionary? {
        var node: Any? = try? JSONSerialization.jsonObject(with: data)
        for key in layoutPath { node = (node as? NSDictionary)?[key] }
        let children = ((node as? NSDictionary)?["root"] as? NSDictionary)?["children"] as? [NSDictionary]
        return children?.last?["pane"] as? NSDictionary
    }
}
