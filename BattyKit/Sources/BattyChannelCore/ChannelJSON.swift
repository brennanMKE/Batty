// ChannelJSON.swift

import Foundation

/// Any JSON value. Bytes from the other computer come in through `parse` only, which limits
/// size and nesting before `JSONDecoder` sees them.
public nonisolated indirect enum ChannelJSON: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([ChannelJSON])
    case object([String: ChannelJSON])

    public enum ParseError: Error, Equatable {
        case tooBig, notUTF8, tooDeep, notJSON
    }

    public static func parse(_ data: Data, maxDepth: Int) throws(ParseError) -> ChannelJSON {
        guard data.count <= ChannelLimits.maxBytes else { throw .tooBig }
        // JSONDecoder also reads UTF-16 and UTF-32, which the byte scan below can't.
        guard !data.contains(0), String(validating: data, as: UTF8.self) != nil else { throw .notUTF8 }
        guard isNested(data, atMost: maxDepth) else { throw .tooDeep }
        do {
            return try JSONDecoder().decode(ChannelJSON.self, from: data)
        } catch {
            throw .notJSON
        }
    }

    private static func isNested(_ data: Data, atMost maxDepth: Int) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
            case UInt8(ascii: "["), UInt8(ascii: "{"):
                depth += 1
                if depth > maxDepth { return false }
            case UInt8(ascii: "]"), UInt8(ascii: "}"):
                depth -= 1
            default:
                break
            }
        }
        return true
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([ChannelJSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: ChannelJSON].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// The JSON form of one of this Batty's own values, for an answer's `result`.
    public init(encoding value: some Encodable) throws {
        self = try JSONDecoder().decode(ChannelJSON.self, from: Self.compactData(value))
    }

    static func compactData(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    var stringValue: String? {
        if case .string(let value) = self { value } else { nil }
    }

    /// Every string cleaned, keys included.
    func cleaned() -> ChannelJSON {
        switch self {
        case .null, .bool, .int, .double:
            self
        case .string(let value):
            .string(ChannelText.clean(value))
        case .array(let values):
            .array(values.map { $0.cleaned() })
        case .object(let values):
            .object(Dictionary(
                values.sorted { $0.key < $1.key }.map { (ChannelText.clean($0.key), $0.value.cleaned()) },
                uniquingKeysWith: { first, _ in first }
            ))
        }
    }
}
