// UnrecognizedProjectPane.swift

import Foundation

/// Any JSON value, kept so a stored object this build can't interpret is
/// written back with the same meaning.
public nonisolated indirect enum ProjectJSONValue: Codable, Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([ProjectJSONValue])
    case object([String: ProjectJSONValue])

    /// Bool is tried before the numbers and Int before Double, so `true`
    /// stays a Bool and `3` stays an integer.
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let value = try? c.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? c.decode(Int.self) {
            self = .int(value)
        } else if let value = try? c.decode(Double.self) {
            self = .double(value)
        } else if let value = try? c.decode(String.self) {
            self = .string(value)
        } else if let value = try? c.decode([ProjectJSONValue].self) {
            self = .array(value)
        } else if let value = try? c.decode([String: ProjectJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let value): try c.encode(value)
        case .int(let value): try c.encode(value)
        case .double(let value): try c.encode(value)
        case .string(let value): try c.encode(value)
        case .array(let value): try c.encode(value)
        case .object(let value): try c.encode(value)
        }
    }
}

/// A stored Pane whose `kind` this build doesn't know: the raw kind and the
/// whole stored object, which encodes back verbatim.
public nonisolated struct UnrecognizedProjectPane: Sendable, Hashable {
    public var kind: String
    public var object: [String: ProjectJSONValue]

    public init(kind: String, object: [String: ProjectJSONValue]) {
        self.kind = kind
        self.object = object
    }
}
