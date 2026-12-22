// ChannelRequest.swift

import Foundation

/// A request as sent. The app never acts on this type, only on a `ValidatedChannelRequest`.
public nonisolated struct ChannelRequest: Sendable, Equatable {
    public var id: UUID
    public var verb: String
    public var args: [String: ChannelJSON]
    /// The sending `batty`'s version, for messages to people.
    public var cli: String?

    public init(id: UUID = UUID(), verb: String, args: [String: ChannelJSON] = [:], cli: String? = nil) {
        self.id = id
        self.verb = verb
        self.args = args
        self.cli = cli
    }

    /// The bytes to send. Runs the app's own checks first, so a mistake needs no round trip.
    public func encoded() throws(ChannelRefusal) -> Data {
        var body: [String: ChannelJSON] = [
            "v": .int(ChannelLimits.version),
            "id": .string(id.uuidString),
            "verb": .string(verb),
        ]
        if !args.isEmpty { body["args"] = .object(args) }
        if let cli { body["cli"] = .string(cli) }
        guard let data = try? ChannelJSON.compactData(ChannelJSON.object(body)) else {
            throw .invalid("body", id: id)
        }
        _ = try Self.validate(data)
        return data
    }

    /// Checks bytes from a server, which is untrusted. The first failure wins.
    public static func validate(_ body: Data) throws(ChannelRefusal) -> ValidatedChannelRequest {
        guard let json = try? ChannelJSON.parse(body, maxDepth: ChannelLimits.maxRequestDepth),
              case .object(let envelope) = json
        else { throw .invalid("body", id: nil) }

        let readableID = envelope["id"]?.stringValue.flatMap(uuid)
        guard envelope["v"] == .int(ChannelLimits.version) else { throw .invalid("v", id: readableID) }
        guard let id = readableID else { throw .invalid("id", id: nil) }
        guard let name = envelope["verb"]?.stringValue else { throw .invalid("verb", id: id) }
        guard let verb = ChannelVerb(rawValue: name) else {
            throw ChannelRefusal(id: id, status: .unsupported, field: nil)
        }

        let args: [String: ChannelJSON]
        switch envelope["args"] {
        case nil, .null?: args = [:]
        case .object(let given)? where given.count <= ChannelLimits.maxArguments: args = given
        default: throw .invalid("args", id: id)
        }

        let known = Set(verb.fields.map(\.name))
        let unknown = args.filter { $0.value != .null && !known.contains($0.key) }.keys.sorted()
        if let refused = unknown.first(where: { ChannelVerb.refusedNames.contains($0) }) {
            throw .invalid(refused, id: id)
        }

        var values: [String: ChannelValue] = [:]
        for field in verb.fields {
            let value = try value(of: field, in: args, id: id)
            guard value != nil || !field.isRequired else { throw .invalid(field.name, id: id) }
            values[field.name] = value
        }

        return ValidatedChannelRequest(
            id: id,
            action: try action(for: verb, values: values, id: id),
            cli: envelope["cli"]?.stringValue
                .map { ChannelText.clip(ChannelText.clean($0), to: ChannelLimits.clientName) }
                .flatMap { $0.isEmpty ? nil : $0 },
            ignored: Array(unknown.filter(isPlainName).prefix(ChannelLimits.maxIgnoredNames))
        )
    }

    /// Nil when the field is absent, or is text with nothing left once cleaned.
    private static func value(
        of field: ChannelField, in args: [String: ChannelJSON], id: UUID
    ) throws(ChannelRefusal) -> ChannelValue? {
        guard let given = args[field.name], given != .null else { return nil }
        switch (field.kind, given) {
        case (.text(let limit), .string(let raw)):
            let text = ChannelText.clean(raw)
            if text.isEmpty { return nil }
            if text.unicodeScalars.count <= limit { return .text(text) }
        case (.oneOf(let names), .string(let raw)):
            let text = ChannelText.clean(raw)
            if names.contains(text) { return .text(text) }
        case (.integer(let range), .int(let number)):
            if range.contains(number) { return .integer(number) }
        case (.flag, .bool(let flag)):
            return .flag(flag)
        case (.id, .string(let raw)):
            if let uuid = uuid(raw) { return .id(uuid) }
        default:
            break
        }
        throw .invalid(field.name, id: id)
    }

    private static func action(
        for verb: ChannelVerb, values: [String: ChannelValue], id: UUID
    ) throws(ChannelRefusal) -> ChannelAction {
        switch verb {
        case .hello:
            return .hello
        case .id:
            return .id
        case .list:
            return .list(ChannelTarget(session: values["session"]?.id))
        case .sessionInfo:
            return .sessionInfo(ChannelTarget(session: values["session"]?.id))
        case .notify:
            guard let title = values["title"]?.text else { throw .invalid("title", id: id) }
            return .notify(ChannelNotify(
                title: title,
                body: values["body"]?.text,
                sound: values["sound"]?.flag ?? false,
                tab: values["tab"]?.id
            ))
        case .projectCreate:
            guard values["from-session"]?.flag == true else { throw .invalid("from-session", id: id) }
            var background: ChannelBackground?
            switch (values["background-set"]?.text, values["background-image"]?.text) {
            case (let set?, let image?): background = ChannelBackground(set: set, image: image)
            case (nil, nil): break
            case (_?, nil): throw .invalid("background-image", id: id)
            case (nil, _?): throw .invalid("background-set", id: id)
            }
            let opacity = values["opacity"]?.integer
            guard opacity == nil || background != nil else { throw .invalid("opacity", id: id) }
            return .projectCreate(ChannelProjectDraft(
                name: values["name"]?.text,
                color: values["color"]?.text,
                symbol: values["symbol"]?.text,
                shared: values["shared"]?.flag ?? false,
                background: background,
                opacity: opacity
            ))
        }
    }

    private static func uuid(_ text: String) -> UUID? {
        text.utf8.count == 36 ? UUID(uuidString: text) : nil
    }

    private static func isPlainName(_ name: String) -> Bool {
        (1...32).contains(name.utf8.count) && name.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"): true
            default: false
            }
        }
    }
}

private nonisolated enum ChannelValue {
    case text(String), integer(Int), flag(Bool), id(UUID)

    var text: String? { if case .text(let value) = self { value } else { nil } }
    var integer: Int? { if case .integer(let value) = self { value } else { nil } }
    var flag: Bool? { if case .flag(let value) = self { value } else { nil } }
    var id: UUID? { if case .id(let value) = self { value } else { nil } }
}

public nonisolated enum ChannelAction: Sendable, Equatable {
    case hello
    case id
    case list(ChannelTarget)
    case sessionInfo(ChannelTarget)
    case notify(ChannelNotify)
    case projectCreate(ChannelProjectDraft)

    public var verb: ChannelVerb {
        switch self {
        case .hello: .hello
        case .id: .id
        case .list: .list
        case .sessionInfo: .sessionInfo
        case .notify: .notify
        case .projectCreate: .projectCreate
        }
    }
}

public nonisolated struct ChannelTarget: Sendable, Equatable {
    public let session: UUID?
}

public nonisolated struct ChannelNotify: Sendable, Equatable {
    public let title: String
    public let body: String?
    public let sound: Bool
    public let tab: UUID?
}

/// A picture of a Background Set, by the names people see.
public nonisolated struct ChannelBackground: Sendable, Equatable {
    public let set: String
    public let image: String
}

public nonisolated struct ChannelProjectDraft: Sendable, Equatable {
    public let name: String?
    public let color: String?
    public let symbol: String?
    public let shared: Bool
    public let background: ChannelBackground?
    public let opacity: Int?
}

/// A request that passed every check. Outside this module, `ChannelRequest.validate` is the only
/// way to get one.
public nonisolated struct ValidatedChannelRequest: Sendable, Equatable {
    public let id: UUID
    public let action: ChannelAction
    public let cli: String?
    /// Names of arguments this Batty doesn't know and skipped.
    public let ignored: [String]

    init(id: UUID, action: ChannelAction, cli: String?, ignored: [String]) {
        self.id = id
        self.action = action
        self.cli = cli
        self.ignored = ignored
    }

    /// The first id argument that isn't the requesting terminal's Session or one of the Tabs it
    /// may see, or nil. Call it before acting: validation proves only that an id is a UUID. An
    /// id that doesn't exist and one of another Session give the same answer.
    public func foreignField(session: UUID, tabs: Set<UUID>) -> String? {
        switch action {
        case .hello, .id, .projectCreate:
            return nil
        case .list(let target), .sessionInfo(let target):
            guard let given = target.session else { return nil }
            return given == session ? nil : "session"
        case .notify(let notify):
            guard let given = notify.tab else { return nil }
            return tabs.contains(given) ? nil : "tab"
        }
    }
}

/// Why a request wasn't accepted. Names the argument and never holds its value.
public nonisolated struct ChannelRefusal: Error, Sendable, Equatable {
    /// Nil when the request had no readable id.
    public let id: UUID?
    public let status: ChannelStatus
    public let field: String?

    public init(id: UUID?, status: ChannelStatus, field: String?) {
        self.id = id
        self.status = status
        self.field = field
    }

    static func invalid(_ field: String, id: UUID?) -> ChannelRefusal {
        ChannelRefusal(id: id, status: .invalid, field: field)
    }
}
