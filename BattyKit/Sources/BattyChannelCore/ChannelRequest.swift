// ChannelRequest.swift

import BattyXPCCore
import Foundation

/// A request as sent. The app never acts on this type, only on a `ValidatedChannelRequest`.
public nonisolated struct ChannelRequest: Sendable, Equatable {
    public var id: UUID
    public var verb: String
    public var args: [String: ChannelJSON]
    /// The sending `batty`'s version, for messages to people.
    public var cli: String?
    /// The sending `batty`'s working directory, for a verb with `usesCallerFolder`. Not an argument,
    /// so that a Batty which doesn't know it neither refuses nor mentions it.
    public var callerFolder: String?

    public init(id: UUID = UUID(), verb: String, args: [String: ChannelJSON] = [:], cli: String? = nil, callerFolder: String? = nil) {
        self.id = id
        self.verb = verb
        self.args = args
        self.cli = cli
        self.callerFolder = callerFolder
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
        if let folder = callerFolder.flatMap(Self.usableCallerFolder) { body["cwd"] = .string(folder) }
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
            callerFolder: envelope["cwd"]?.stringValue.flatMap(usableCallerFolder),
            ignored: Array(unknown.filter(isPlainName).prefix(ChannelLimits.maxIgnoredNames))
        )
    }

    /// `path` if it can stand for the terminal's folder. Nobody typed it, so another one counts as
    /// not sent. `/` is where programs run that were started without a folder.
    private static func usableCallerFolder(_ path: String) -> String? {
        isExact(path, limit: ChannelLimits.serverFolder) && isServerFolder(path) && path.contains { $0 != "/" } ? path : nil
    }

    /// Nil when the field is absent, or is text with nothing left once cleaned.
    private static func value(
        of field: ChannelField, in args: [String: ChannelJSON], id: UUID
    ) throws(ChannelRefusal) -> ChannelValue? {
        guard let given = args[field.name], given != .null else { return nil }
        switch (field.kind, given) {
        case (.text(let limit), .string(let raw)):
            let text = ChannelText.clean(raw)
            if text.isEmpty {
                guard field.refusesBlank else { return nil }
                break
            }
            if text.unicodeScalars.count <= limit { return .text(text) }
        case (.exact(let limit), .string(let raw)):
            if isExact(raw, limit: limit) { return .text(raw) }
        case (.folder(let limit), .string(let raw)):
            if isExact(raw, limit: limit), isServerFolder(raw) { return .text(raw) }
        case (.oneOf(let names), .string(let raw)):
            let text = ChannelText.clean(raw)
            if names.contains(text) { return .text(text) }
        case (.integer(let range), .int(let number)):
            if range.contains(number) { return .integer(number) }
        case (.flag, .bool(let flag)):
            return .flag(flag)
        case (.id, .string(let raw)):
            if let uuid = uuid(raw) { return .id(uuid) }
        case (.terminalIDs(let limit), .array(let items)):
            // One bad id refuses them all, so that a program never gets a part without being told.
            let given = items.compactMap(\.stringValue).filter(isTerminalID)
            let ids = withoutRepeats(given)
            if given.count == items.count, (1...limit).contains(ids.count) { return .texts(ids) }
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
            let project = try projectFields(verb, values, id: id)
            guard project.opacity == nil || project.picture != nil else { throw .invalid("opacity", id: id) }
            return .projectCreate(project)
        case .projectEdit:
            guard let target = values["target"]?.text else { throw .invalid("target", id: id) }
            let project = try projectFields(verb, values, id: id)
            let fromSession = isSet(values["from-session"])
            guard fromSession || project.session == nil else { throw .invalid("session", id: id) }
            guard fromSession || project != ChannelProjectFields() else { throw .invalid("name", id: id) }
            return .projectEdit(ChannelProjectEdit(target: target, fromSession: fromSession, project: project))
        case .projectList:
            return .projectList
        case .projectOpen:
            guard let name = values["name"]?.text else { throw .invalid("name", id: id) }
            return .projectOpen(name: name)
        case .sessionRename:
            try check(verb, values, alternatives: [["name"], ["reset"]], id: id)
            return .sessionRename(ChannelSessionRename(name: values["name"]?.text, session: values["session"]?.id))
        case .sessionSet:
            let groups = [
                [["color"], ["reset-color"]],
                [["symbol"], ["symbol-name"], ["reset-symbol"]],
                [["theme"], ["dark-theme", "light-theme"], ["no-theme"]],
            ]
            for alternatives in groups {
                try check(verb, values, alternatives: alternatives, orNone: true, id: id)
            }
            guard groups.joined().joined().contains(where: { isSet(values[$0]) }) else {
                throw .invalid(verb.fields[0].name, id: id)
            }
            var color: ChannelSessionSet.Color?
            if let name = values["color"]?.text { color = .named(name) }
            if isSet(values["reset-color"]) { color = .automatic }
            var symbol: ChannelSessionSet.Symbol?
            if let name = values["symbol"]?.text { symbol = .curated(name) }
            if let name = values["symbol-name"]?.text { symbol = .systemName(name) }
            if isSet(values["reset-symbol"]) { symbol = .dot }
            let theme = theme(values, dark: "dark-theme", light: "light-theme")
            return .sessionSet(ChannelSessionSet(color: color, symbol: symbol, theme: theme, session: values["session"]?.id))
        case .tabRename:
            try check(verb, values, alternatives: [["title"], ["reset"]], id: id)
            return .tabRename(ChannelTabRename(title: values["title"]?.text, tab: values["tab"]?.id))
        case .backgroundApply:
            for alternatives in [
                [["background-set", "background-image"], ["none"]], [["none"], ["opacity", "terminal-opacity"]], [["session"], ["pane"], ["tab"]],
            ] {
                try check(verb, values, alternatives: alternatives, orNone: true, id: id)
            }
            var picture: ChannelBackgroundApply.Picture?
            if let named = try background(values, id: id) { picture = .named(named) }
            if isSet(values["none"]) { picture = .following }
            let (opacity, terminalOpacity) = (values["opacity"]?.integer, values["terminal-opacity"]?.integer)
            guard picture != nil || opacity != nil || terminalOpacity != nil else { throw .invalid(verb.fields[0].name, id: id) }
            return .backgroundApply(ChannelBackgroundApply(
                picture: picture, opacity: opacity, terminalOpacity: terminalOpacity,
                session: values["session"]?.id, pane: values["pane"]?.texts?.first, tab: values["tab"]?.id))
        case .backgroundList:
            return .backgroundList(set: values["set"]?.text)
        case .sessionRemind:
            try check(verb, values, alternatives: [["in"], ["tomorrow", "at"], ["cancel"]], id: id)
            try check(verb, values, alternatives: [["text"], ["note"]], orNone: true, id: id)
            try check(verb, values, alternatives: [["text", "note"], ["cancel"]], orNone: true, id: id)
            return .sessionRemind(ChannelSessionRemind(
                action: try remindAction(values, id: id), text: values["text"]?.text ?? values["note"]?.text,
                session: values["session"]?.id))
        case .reminderList:
            return .reminderList(ChannelTarget(session: values["session"]?.id))
        case .reminderCancel:
            guard let reminder = values["id"]?.id else { throw .invalid("id", id: id) }
            return .reminderCancel(id: reminder)
        case .sessionMute, .sessionUnmute:
            return .sessionMute(ChannelSessionMute(muted: verb == .sessionMute, session: values["session"]?.id))
        case .terminalShow:
            guard let terminalIDs = values["ids"]?.texts else { throw .invalid("ids", id: id) }
            let placement = values["placement"]?.text.flatMap(ChannelTerminalShow.Placement.init) ?? .tab
            guard placement != .down || terminalIDs.count == 1 else { throw .invalid("placement", id: id) }
            guard values["pane"] == nil || terminalIDs.count == 1 else { throw .invalid("pane", id: id) }
            return .terminalShow(ChannelTerminalShow(
                terminalIDs: terminalIDs,
                mode: values["mode"]?.text.flatMap(ChannelTerminalShow.Mode.init) ?? .control,
                placement: placement,
                reason: values["reason"]?.text,
                pane: values["pane"]?.texts?.first))
        case .tabNew:
            guard let terminalID = values["ids"]?.texts?.first else { throw .invalid("ids", id: id) }
            return .tabNew(ChannelTabNew(
                terminalID: terminalID, isBackground: values["background"]?.flag ?? false, reason: values["reason"]?.text,
                pane: values["pane"]?.texts?.first))
        case .sessionNew:
            guard let terminalID = values["ids"]?.texts?.first else { throw .invalid("ids", id: id) }
            return .sessionNew(ChannelSessionNew(terminalID: terminalID, reason: values["reason"]?.text))
        case .paneClose:
            guard let terminalID = values["ids"]?.texts?.first else { throw .invalid("ids", id: id) }
            return .paneClose(terminalID: terminalID)
        case .paneSplit:
            guard let view = values["view"]?.text.flatMap(PaneContentKind.init(rawValue:)) else { throw .invalid("view", id: id) }
            for (name, owner) in ChannelPaneSplit.ownFields where values[name] != nil && view != owner { throw .invalid(name, id: id) }
            guard values["level"] == nil || values["predicate"] != nil else { throw .invalid("level", id: id) }
            return .paneSplit(ChannelPaneSplit(
                view: view,
                direction: values["direction"]?.text.flatMap(ChannelPaneSplit.Direction.init) ?? .horizontal,
                path: values["path"]?.text, isUnique: values["unique"]?.flag ?? false,
                pid: values["pid"]?.integer.flatMap(Int32.init(exactly:)),
                predicate: values["predicate"]?.text, level: values["level"]?.text.flatMap(LogsQueryLevel.init(rawValue:)),
                pane: values["pane"]?.texts?.first))
        case .paneFocus:
            return .focus(.pane(values["id"]?.texts?.first))
        case .tabFocus:
            return .focus(.tab(values["id"]?.texts?.first))
        case .sessionFocus:
            return .focus(.session(values["id"]?.id))
        case .bellList:
            return .bellList(ChannelBellList(unreadOnly: isSet(values["unread"]), session: values["session"]?.id))
        case .bellClear:
            try check(verb, values, alternatives: [["session"], ["tab"]], orNone: true, id: id)
            return .bellClear(ChannelBellClear(tab: values["tab"]?.id, session: values["session"]?.id))
        case .bellJump:
            return .bellJump
        case .tabClose:
            return .tabClose(ChannelTabClose(tab: values["tab"]?.texts?.first, force: isSet(values["force"])))
        case .sessionClose:
            return .sessionClose(ChannelSessionClose(session: values["session"]?.id, force: isSet(values["force"])))
        case .paneHide:
            return .paneVisibility(ChannelPaneVisibility(isHidden: true, pane: values["pane"]?.texts?.first))
        case .paneShow:
            return .paneVisibility(ChannelPaneVisibility(isHidden: false, pane: values["id"]?.texts?.first))
        }
    }

    private static func isExact(_ text: String, limit: Int) -> Bool {
        !text.isEmpty && text.unicodeScalars.count <= limit && ChannelText.clean(text) == text
    }

    /// Whether `path` can only mean a folder on the server, whatever the current one is.
    public static func isServerFolder(_ path: String) -> Bool {
        path == "~" || path.hasPrefix("~/") || path.hasPrefix("/")
    }

    private static func projectFields(
        _ verb: ChannelVerb, _ values: [String: ChannelValue], id: UUID
    ) throws(ChannelRefusal) -> ChannelProjectFields {
        for alternatives in [
            [["color"], ["color-hex"]], [["symbol"], ["symbol-name"]], [["theme"], ["theme-dark", "theme-light"], ["no-theme"]],
            [["background-set", "background-image"], ["no-background"]], [["no-background"], ["opacity", "terminal-opacity"]],
            [["shared"], ["no-shared"]],
        ] {
            try check(verb, values, alternatives: alternatives, orNone: true, id: id)
        }
        var project = ChannelProjectFields(name: values["name"]?.text)
        if let name = values["color"]?.text { project.color = .named(name) }
        if let hex = values["color-hex"]?.text {
            guard isHexColor(hex) else { throw .invalid("color-hex", id: id) }
            project.color = .custom(hex)
        }
        if let name = values["symbol"]?.text { project.symbol = .curated(name) }
        if let name = values["symbol-name"]?.text { project.symbol = .systemName(name) }
        project.theme = theme(values, dark: "theme-dark", light: "theme-light")
        if isSet(values["shared"]) { project.shared = true }
        if isSet(values["no-shared"]) { project.shared = false }
        if let named = try background(values, id: id) { project.picture = .named(named) }
        if isSet(values["no-background"]) { project.picture = .removed }
        project.opacity = values["opacity"]?.integer
        project.terminalOpacity = values["terminal-opacity"]?.integer
        project.server = values["remote"]?.text
        if let folder = values["remote-root"]?.text {
            guard isServerFolder(folder) else { throw .invalid("remote-root", id: id) }
            project.serverFolder = folder
        }
        project.opensOnServer = values["opens-on"] != nil
        project.session = values["session"]?.id
        return project
    }

    private static func theme(_ values: [String: ChannelValue], dark: String, light: String) -> ChannelSessionSet.Theme? {
        if isSet(values["no-theme"]) { return .following }
        if let name = values["theme"]?.text { return .both(name) }
        let (dark, light) = (values[dark]?.text, values[light]?.text)
        return dark == nil && light == nil ? nil : .slots(dark: dark, light: light)
    }

    /// `#RRGGBB`, or the digits alone as the local verb takes them. ASCII only.
    private static func isHexColor(_ text: String) -> Bool {
        let digits = text.hasPrefix("#") ? text.dropFirst() : text[...]
        return digits.utf8.count == 6 && digits.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// Read by the CLI's own parsers. The fields have been checked against each other.
    private static func remindAction(_ values: [String: ChannelValue], id: UUID) throws(ChannelRefusal) -> SessionRemindAction {
        if isSet(values["cancel"]) { return .cancel }
        if let duration = values["in"]?.text {
            guard let minutes = SessionRemindRequest.parseDuration(duration) else { throw .invalid("in", id: id) }
            return .after(minutes: minutes)
        }
        var time: SessionRemindTimeOfDay?
        if let at = values["at"]?.text {
            time = SessionRemindTimeOfDay.parse(at)
            guard time != nil else { throw .invalid("at", id: id) }
        }
        if isSet(values["tomorrow"]) { return .tomorrow(time: time) }
        guard let time else { throw .invalid("in", id: id) }
        return .today(time: time)
    }

    /// Half a picture names the missing half.
    private static func background(_ values: [String: ChannelValue], id: UUID) throws(ChannelRefusal) -> ChannelBackground? {
        switch (values["background-set"]?.text, values["background-image"]?.text) {
        case (let set?, let image?): return ChannelBackground(set: set, image: image)
        case (nil, nil): return nil
        case (_?, nil): throw .invalid("background-image", id: id)
        case (nil, _?): throw .invalid("background-set", id: id)
        }
    }

    /// A flag sent as false counts as absent.
    private static func isSet(_ value: ChannelValue?) -> Bool {
        switch value {
        case nil, .flag(false)?: false
        default: true
        }
    }

    /// Fields of only one alternative may be there. A conflict names the later field, and a
    /// request without any names the first.
    private static func check(
        _ verb: ChannelVerb, _ values: [String: ChannelValue], alternatives: [[String]], orNone: Bool = false, id: UUID
    ) throws(ChannelRefusal) {
        let present = verb.fields.map(\.name).filter { name in
            isSet(values[name]) && alternatives.contains { $0.contains(name) }
        }
        guard let first = present.first else {
            if orNone { return }
            throw .invalid(alternatives[0][0], id: id)
        }
        let chosen = alternatives.first { $0.contains(first) } ?? []
        if let other = present.first(where: { !chosen.contains($0) }) { throw .invalid(other, id: id) }
    }

    private static func uuid(_ text: String) -> UUID? {
        text.utf8.count == 36 ? UUID(uuidString: text) : nil
    }

    /// Whether `text` can be an id of Belfry's.
    public static func isTerminalID(_ text: String) -> Bool {
        (1...ChannelLimits.terminalID).contains(text.utf8.count) && text.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-"): true
            default: false
            }
        }
    }

    /// `ids` in their order, each once.
    public static func withoutRepeats(_ ids: [String]) -> [String] {
        var seen: Set<String> = []
        return ids.filter { seen.insert($0).inserted }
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
    case text(String), texts([String]), integer(Int), flag(Bool), id(UUID)

    var text: String? { if case .text(let value) = self { value } else { nil } }
    var texts: [String]? { if case .texts(let value) = self { value } else { nil } }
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
    case projectCreate(ChannelProjectFields)
    case projectEdit(ChannelProjectEdit)
    case projectList
    /// By name or id.
    case projectOpen(name: String)
    case sessionRename(ChannelSessionRename)
    case sessionSet(ChannelSessionSet)
    case tabRename(ChannelTabRename)
    case backgroundApply(ChannelBackgroundApply)
    case backgroundList(set: String?)
    case sessionRemind(ChannelSessionRemind)
    case reminderList(ChannelTarget)
    case reminderCancel(id: UUID)
    /// Also `session.unmute`.
    case sessionMute(ChannelSessionMute)
    case terminalShow(ChannelTerminalShow)
    case tabNew(ChannelTabNew)
    case sessionNew(ChannelSessionNew)
    /// The Tab that shows this terminal, or the view with this Pane id, which the requesting one opened.
    case paneClose(terminalID: String)
    case paneSplit(ChannelPaneSplit)
    /// `pane.focus`, `tab.focus` and `session.focus`.
    case focus(ChannelFocus)
    case bellList(ChannelBellList)
    case bellClear(ChannelBellClear)
    case bellJump
    case tabClose(ChannelTabClose)
    case sessionClose(ChannelSessionClose)
    /// `pane.hide` and `pane.show`.
    case paneVisibility(ChannelPaneVisibility)

    public var verb: ChannelVerb {
        switch self {
        case .hello: .hello
        case .id: .id
        case .list: .list
        case .sessionInfo: .sessionInfo
        case .notify: .notify
        case .projectCreate: .projectCreate
        case .projectEdit: .projectEdit
        case .projectList: .projectList
        case .projectOpen: .projectOpen
        case .sessionRename: .sessionRename
        case .sessionSet: .sessionSet
        case .tabRename: .tabRename
        case .backgroundApply: .backgroundApply
        case .backgroundList: .backgroundList
        case .sessionRemind: .sessionRemind
        case .reminderList: .reminderList
        case .reminderCancel: .reminderCancel
        case .sessionMute(let mute): mute.muted ? .sessionMute : .sessionUnmute
        case .terminalShow: .terminalShow
        case .tabNew: .tabNew
        case .sessionNew: .sessionNew
        case .paneClose: .paneClose
        case .paneSplit: .paneSplit
        case .focus(.pane): .paneFocus
        case .focus(.tab): .tabFocus
        case .focus(.session): .sessionFocus
        case .bellList: .bellList
        case .bellClear: .bellClear
        case .bellJump: .bellJump
        case .tabClose: .tabClose
        case .sessionClose: .sessionClose
        case .paneVisibility(let change): change.isHidden ? .paneHide : .paneShow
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

/// What a request may choose about a Project. Nil, or `opensOnServer` false, leaves it alone.
public nonisolated struct ChannelProjectFields: Sendable, Equatable {
    /// `custom` is six hex digits, with or without a `#`.
    public enum Color: Sendable, Equatable { case named(String), custom(String) }
    public enum Symbol: Sendable, Equatable { case curated(String), systemName(String) }
    public enum Picture: Sendable, Equatable { case named(ChannelBackground), removed }

    public var name: String?
    public var color: Color?
    public var symbol: Symbol?
    public var theme: ChannelSessionSet.Theme?
    public var shared: Bool?
    public var picture: Picture?
    public var opacity: Int?
    public var terminalOpacity: Int?
    /// From an older `batty`, as is `opensOnServer`. Nothing is saved of them.
    public var server: String?
    /// The Project's folder, on the asking server.
    public var serverFolder: String?
    public var opensOnServer = false
    /// The Session to take the layout from, which can only be the requesting terminal's.
    public var session: UUID?
}

public nonisolated struct ChannelProjectEdit: Sendable, Equatable {
    /// The Project's name or id, as given. Only the app can check that it is the Session's own.
    public let target: String
    /// Replaces the layout with the Session's.
    public let fromSession: Bool
    /// Not empty unless `fromSession`.
    public let project: ChannelProjectFields
}

public nonisolated struct ChannelSessionRename: Sendable, Equatable {
    /// Nil for the automatic name.
    public let name: String?
    public let session: UUID?
}

public nonisolated struct ChannelSessionSet: Sendable, Equatable {
    public enum Color: Sendable, Equatable { case named(String), automatic }
    public enum Symbol: Sendable, Equatable { case curated(String), systemName(String), dot }
    public enum Theme: Sendable, Equatable {
        case both(String)
        /// A nil slot stays as it is.
        case slots(dark: String?, light: String?)
        case following
    }

    /// Each is nil when the request leaves it alone. At least one isn't.
    public let color: Color?
    public let symbol: Symbol?
    public let theme: Theme?
    public let session: UUID?
}

public nonisolated struct ChannelTabRename: Sendable, Equatable {
    /// Nil for the automatic title.
    public let title: String?
    public let tab: UUID?
}

public nonisolated struct ChannelBackgroundApply: Sendable, Equatable {
    /// `following`: no background of its own.
    public enum Picture: Sendable, Equatable { case named(ChannelBackground), following }

    /// Nil keeps the picture there is.
    public let picture: Picture?
    public let opacity: Int?
    public let terminalOpacity: Int?
    /// At most one of the three. Without any, the requesting terminal's Session.
    public let session: UUID?
    /// As `ChannelFocus`. Setting it also takes away the backgrounds that its Tabs on the asking server have of their own.
    public var pane: String? = nil
    public let tab: UUID?
}

public nonisolated struct ChannelSessionRemind: Sendable, Equatable {
    public let action: SessionRemindAction
    /// Nil also with `cancel`.
    public let text: String?
    public let session: UUID?
}

public nonisolated struct ChannelSessionMute: Sendable, Equatable {
    public let muted: Bool
    public let session: UUID?
}

/// What gets the focus. Nil is the requesting terminal's own. A Pane or Tab is named as in
/// `ChannelTerminalShow.pane`; only the app can check that it is in the requesting Tab's Session.
public nonisolated enum ChannelFocus: Sendable, Equatable {
    case pane(String?), tab(String?), session(UUID?)
}

public nonisolated struct ChannelBellList: Sendable, Equatable {
    public let unreadOnly: Bool
    public let session: UUID?
}

/// Without a Tab, every row that `bell.list` gives.
public nonisolated struct ChannelBellClear: Sendable, Equatable {
    public let tab: UUID?
    public let session: UUID?
}

public nonisolated struct ChannelTabClose: Sendable, Equatable {
    /// As `ChannelFocus`. Nil is the requesting Tab.
    public let tab: String?
    public let force: Bool
}

public nonisolated struct ChannelSessionClose: Sendable, Equatable {
    public let session: UUID?
    public let force: Bool
}

public nonisolated struct ChannelPaneVisibility: Sendable, Equatable {
    public let isHidden: Bool
    /// As `ChannelFocus`. Never nil to show one.
    public let pane: String?
}

/// Other terminals of the server that the request came from. There is no way to name a server or a
/// Session.
public nonisolated struct ChannelTerminalShow: Sendable, Equatable {
    public enum Mode: String, Sendable, CaseIterable { case control, observe }
    /// Beside the requesting Tab.
    /// `right`: a column of Panes in the order given. `down` takes one terminal only.
    public enum Placement: String, Sendable, CaseIterable { case tab, right, down }

    /// Belfry's ids, 1 to `ChannelLimits.shownTerminals`, each once, in the order given. They say
    /// nothing about whether there are such terminals.
    public let terminalIDs: [String]
    public let mode: Mode
    public let placement: Placement
    /// The program's claim. Shown only as a labeled value, never in a sentence of Batty's.
    public let reason: String?
    /// Beside this Pane instead of the requesting one: a Pane id, or the id of the terminal it shows.
    /// Only the app can check that the requesting terminal opened it. With one terminal only.
    public var pane: String? = nil

    /// Batty's words for a terminal that isn't there or that its Mac can't see. `batty` adds what
    /// to do to exactly this text.
    public static let notListedMessage = "there is no such terminal, or this Mac may not see it"
    public static let endedMessage = "that terminal has ended"
}

/// A new terminal of the server, for a Tab at the end of the requesting Tab's Pane. A verb of its
/// own, so that a Batty without it refuses instead of asking the user.
public nonisolated struct ChannelTabNew: Sendable, Equatable {
    public let terminalID: String
    /// Leaves the Pane's Tab in front as it is.
    public let isBackground: Bool
    /// As `ChannelTerminalShow.reason`.
    public let reason: String?
    /// As `ChannelTerminalShow.pane`: the Pane that gets the Tab.
    public var pane: String? = nil

    /// What the user is asked when it isn't the requesting terminal's own new one.
    public var show: ChannelTerminalShow {
        ChannelTerminalShow(terminalIDs: [terminalID], mode: .control, placement: .tab, reason: reason, pane: pane)
    }
}

/// A new terminal of the server that the requesting one started, for a Session of its own in the
/// requesting Tab's Window. There is no way to name a folder, a Window or how the Session looks.
public nonisolated struct ChannelSessionNew: Sendable, Equatable {
    public let terminalID: String
    /// As `ChannelTerminalShow.reason`.
    public let reason: String?

    public var show: ChannelTerminalShow {
        ChannelTerminalShow(terminalIDs: [terminalID], mode: .control, placement: .tab, reason: reason)
    }
}

/// A view beside the requesting Tab that reads that Tab's server. There is no way to name another
/// server, this Mac or a Session.
public nonisolated struct ChannelPaneSplit: Sendable, Equatable {
    public enum Direction: String, Sendable, CaseIterable { case horizontal, vertical }

    /// The views that can read a server.
    public static let views: [PaneContentKind] = [.gitStatus, .processStatus, .systemMetrics, .logs]
    /// The fields that only one view takes.
    static let ownFields: KeyValuePairs<String, PaneContentKind> = [
        "path": .gitStatus, "pid": .processStatus, "predicate": .logs, "level": .logs,
    ]

    /// One of `views`.
    public let view: PaneContentKind
    public let direction: Direction
    /// A folder on the server. Nil for the requesting Tab's.
    public let path: String?
    public let isUnique: Bool
    /// A process on the server.
    public let pid: Int32?
    /// For the server's `log`. The app checks it by Batty's own rule, not this module.
    public let predicate: String?
    public let level: LogsQueryLevel?
    /// As `ChannelTerminalShow.pane`.
    public var pane: String? = nil
}

/// A request that passed every check. Outside this module, `ChannelRequest.validate` is the only
/// way to get one.
public nonisolated struct ValidatedChannelRequest: Sendable, Equatable {
    public let id: UUID
    public let action: ChannelAction
    public let cli: String?
    /// The folder on the server that the asking program runs in, by its own word.
    public let callerFolder: String?
    /// Names of arguments this Batty doesn't know and skipped.
    public let ignored: [String]

    init(id: UUID, action: ChannelAction, cli: String?, callerFolder: String? = nil, ignored: [String]) {
        self.id = id
        self.action = action
        self.cli = cli
        self.callerFolder = callerFolder
        self.ignored = ignored
    }

    /// The first id argument that isn't the requesting terminal's Session or one of the Tabs it
    /// may see, or nil. Call it before acting: validation proves only that an id is a UUID. An
    /// id that doesn't exist and one of another Session give the same answer. A Reminder's id is
    /// checked where the Reminders are, and those of Panes and terminals where the Tabs are.
    public func foreignField(session: UUID, tabs: Set<UUID>) -> String? {
        func foreign(session given: UUID?) -> String? { given == nil || given == session ? nil : "session" }
        func foreign(tab given: UUID?) -> String? { given.map(tabs.contains) ?? true ? nil : "tab" }
        switch action {
        case .hello, .id, .projectList, .projectOpen, .backgroundList, .reminderCancel, .terminalShow, .tabNew, .sessionNew, .paneClose, .paneSplit,
             .focus(.pane), .focus(.tab), .paneVisibility, .bellJump, .tabClose:
            return nil
        case .bellList(let list):
            return foreign(session: list.session)
        case .bellClear(let clear):
            return foreign(session: clear.session) ?? foreign(tab: clear.tab)
        case .sessionClose(let close):
            return foreign(session: close.session)
        case .list(let target), .sessionInfo(let target), .reminderList(let target):
            return foreign(session: target.session)
        case .projectCreate(let project):
            return foreign(session: project.session)
        case .projectEdit(let edit):
            return foreign(session: edit.project.session)
        case .sessionRename(let rename):
            return foreign(session: rename.session)
        case .sessionRemind(let remind):
            return foreign(session: remind.session)
        case .sessionMute(let mute):
            return foreign(session: mute.session)
        case .sessionSet(let set):
            return foreign(session: set.session)
        case .focus(.session(let given)):
            return foreign(session: given).map { _ in "id" }
        case .notify(let notify):
            return foreign(tab: notify.tab)
        case .tabRename(let rename):
            return foreign(tab: rename.tab)
        case .backgroundApply(let apply):
            return foreign(session: apply.session) ?? foreign(tab: apply.tab)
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
