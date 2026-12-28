// ChannelAnswer.swift

import Foundation

/// Open, so that a status added by a newer Batty still decodes. One that isn't known here is a
/// failure, never `ok`.
public nonisolated struct ChannelStatus: RawRepresentable, Sendable, Hashable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let ok = ChannelStatus(rawValue: "ok")
    public static let declined = ChannelStatus(rawValue: "declined")
    /// The user hasn't decided yet, so it may still happen.
    public static let waiting = ChannelStatus(rawValue: "waiting")
    /// Batty has too many requests from this terminal open, or before 1.6.11 one that waits for the
    /// user; nothing was done for this one.
    public static let busy = ChannelStatus(rawValue: "busy")
    public static let unsupported = ChannelStatus(rawValue: "unsupported")
    public static let invalid = ChannelStatus(rawValue: "invalid")
    public static let off = ChannelStatus(rawValue: "off")
    public static let failed = ChannelStatus(rawValue: "failed")

    public static let known: [ChannelStatus] = [
        .ok, .declined, .waiting, .busy, .unsupported, .invalid, .off, .failed,
    ]
}

public nonisolated struct ChannelAnswer: Sendable, Equatable {
    /// Nil only when the request had no readable id.
    public var id: UUID?
    public var status: ChannelStatus
    /// The argument that was refused.
    public var field: String?
    public var result: ChannelJSON?
    public var message: String?
    /// Arguments the answering Batty didn't know and skipped.
    public var ignored: [String]?
    public var app: String?
    public var mac: String?

    public enum Failure: Error, Equatable {
        case tooBig, unreadable
    }

    public init(
        id: UUID?,
        status: ChannelStatus,
        field: String? = nil,
        result: ChannelJSON? = nil,
        message: String? = nil,
        ignored: [String]? = nil,
        app: String? = nil,
        mac: String? = nil
    ) {
        self.id = id
        self.status = status
        self.field = field
        self.result = result
        self.message = message
        self.ignored = ignored
        self.app = app
        self.mac = mac
    }

    public init(refusal: ChannelRefusal, app: String? = nil, mac: String? = nil) {
        self.init(id: refusal.id, status: refusal.status, field: refusal.field, app: app, mac: mac)
    }

    /// Throws `tooBig` over the limit instead of cutting the JSON; the caller answers `failed`.
    public func encoded() throws(Failure) -> Data {
        var body: [String: ChannelJSON] = [
            "v": .int(ChannelLimits.version),
            "status": .string(status.rawValue),
        ]
        body["id"] = id.map { .string($0.uuidString) }
        body["field"] = field.map { .string($0) }
        body["result"] = result
        body["message"] = message.map { .string($0) }
        body["ignored"] = ignored.map { names in .array(names.map { .string($0) }) }
        body["app"] = app.map { .string($0) }
        body["mac"] = mac.map { .string($0) }
        guard let data = try? ChannelJSON.compactData(ChannelJSON.object(body)) else { throw .unreadable }
        guard data.count <= ChannelLimits.maxBytes else { throw .tooBig }
        return data
    }

    /// Reads an answer for a terminal: every string is cleaned. Only `status` is needed; anything
    /// else that is missing or of another type is nil.
    public static func decode(_ data: Data) throws(Failure) -> ChannelAnswer {
        let json: ChannelJSON
        do {
            json = try ChannelJSON.parse(data, maxDepth: ChannelLimits.maxAnswerDepth)
        } catch {
            throw error == .tooBig ? .tooBig : .unreadable
        }
        // A status that cleaning would change is refused, so that it can't turn into `ok`.
        guard case .object(let body) = json,
              let status = body["status"]?.stringValue,
              !status.isEmpty, status == ChannelText.clean(status)
        else { throw .unreadable }

        func text(_ key: String) -> String? {
            guard let raw = body[key]?.stringValue else { return nil }
            let text = ChannelText.clean(raw)
            return text.isEmpty ? nil : text
        }
        var ignored: [String]?
        if case .array(let names)? = body["ignored"] {
            ignored = names.compactMap(\.stringValue).map { ChannelText.clean($0) }
        }
        return ChannelAnswer(
            id: body["id"]?.stringValue.flatMap { UUID(uuidString: $0) },
            status: ChannelStatus(rawValue: status),
            field: text("field"),
            result: body["result"].flatMap { $0 == .null ? nil : $0.cleaned() },
            message: text("message"),
            ignored: ignored,
            app: text("app"),
            mac: text("mac")
        )
    }

    /// Nil when there is no result or this build can't read it; `result` still has the JSON.
    public func result<Result: Decodable>(as type: Result.Type) -> Result? {
        guard let result, let data = try? ChannelJSON.compactData(result) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
