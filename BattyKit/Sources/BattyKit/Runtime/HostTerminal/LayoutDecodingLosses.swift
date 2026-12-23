// LayoutDecodingLosses.swift

import Foundation

/// What a decode of `terminal-layout.json` had to leave out. One bad value
/// costs only the field, Tab, Pane or Session it belongs to; its coding path
/// goes here, never its value, because the file names folders and commands.
nonisolated final class LayoutDecodingLosses: @unchecked Sendable {
    static let userInfoKey = CodingUserInfoKey(rawValue: "co.sstools.Batty.layoutDecodingLosses")!

    private let lock = NSLock()
    private var recorded: [String] = []

    var paths: [String] { lock.withLock { recorded } }
    var count: Int { lock.withLock { recorded.count } }

    func record(_ path: String) {
        lock.withLock { recorded.append(path) }
    }

    /// Forgets the losses in `range`: those of a copy nothing is read from.
    func forget(_ range: Range<Int>) {
        lock.withLock { recorded.removeSubrange(range) }
    }
}

nonisolated extension Decoder {
    var layoutLosses: LayoutDecodingLosses? {
        userInfo[LayoutDecodingLosses.userInfoKey] as? LayoutDecodingLosses
    }

    func recordLayoutLoss(_ key: (any CodingKey)? = nil) {
        let path = (codingPath + (key.map { [$0] } ?? [])).map { $0.intValue.map(String.init) ?? $0.stringValue }
        layoutLosses?.record(path.joined(separator: "."))
    }

    /// `key`'s value, or nil when it is absent or can't be read. Only the
    /// second is a loss.
    func lossy<T: Decodable, Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> T? {
        guard container.contains(key) else { return nil }
        do {
            return try container.decode(T.self, forKey: key)
        } catch {
            recordLayoutLoss(key)
            return nil
        }
    }

    /// `key`'s array without its unreadable elements, or nil when it isn't an
    /// array. `onLoss` sees each element left out.
    func lossyArray<T: Decodable, Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key, onLoss: (any Decoder) -> Void = { _ in }) -> [T]? {
        guard container.contains(key), var elements = try? container.nestedUnkeyedContainer(forKey: key) else {
            recordLayoutLoss(key)
            return nil
        }
        var values: [T] = []
        while !elements.isAtEnd {
            // Moves past the element whether or not it can be read.
            guard let element = try? elements.superDecoder() else {
                recordLayoutLoss(key)
                break
            }
            do {
                values.append(try T(from: element))
            } catch {
                element.recordLayoutLoss()
                onLoss(element)
            }
        }
        return values
    }
}
