// ChannelRequestTests.swift

@testable import BattyChannelCore
import BattyXPCCore
import Foundation
import Testing

/// Requests and bytes shared by the channel suites.
nonisolated enum ChannelFixture {
    static let id = UUID(uuidString: "5F0C2D61-7A3B-4C55-9E0B-1B2D3C4E5F60")!
    static let session = UUID(uuidString: "A1000000-0000-4000-8000-000000000001")!
    static let tab = UUID(uuidString: "C3000000-0000-4000-8000-000000000003")!

    /// Valid arguments that name every field of the verb between them, since some fields exclude
    /// each other. Each has a value that isn't its default.
    static func argSets(_ verb: ChannelVerb) -> [[String: ChannelJSON]] {
        let full = fullArgs(verb)
        func with(_ fields: [String: ChannelJSON], without removed: String...) -> [String: ChannelJSON] {
            full.filter { !removed.contains($0.key) }.merging(fields) { $1 }
        }
        switch verb {
        case .sessionRename:
            return [full, with(["reset": .bool(true)], without: "name")]
        case .sessionSet:
            return [
                full,
                with(["reset-color": .bool(true), "symbol-name": .string("bolt"), "dark-theme": .string("Nord"), "light-theme": .string("Dracula")],
                     without: "color", "symbol", "theme"),
                with(["reset-symbol": .bool(true), "no-theme": .bool(true)], without: "symbol", "theme"),
            ]
        case .tabRename:
            return [full, with(["reset": .bool(true)], without: "title")]
        case .backgroundApply:
            return [full, ["none": .bool(true), "session": .string(session.uuidString)]]
        case .hello, .id, .list, .sessionInfo, .notify, .projectCreate, .backgroundList:
            return [full]
        }
    }

    /// The first of `argSets`: as many fields of the verb as go together.
    static func fullArgs(_ verb: ChannelVerb) -> [String: ChannelJSON] {
        switch verb {
        case .hello, .id:
            [:]
        case .list, .sessionInfo:
            ["session": .string(session.uuidString)]
        case .notify:
            [
                "title": .string("Build finished"), "body": .string("0 errors"),
                "sound": .bool(true), "tab": .string(tab.uuidString),
            ]
        case .projectCreate:
            [
                "from-session": .bool(true), "name": .string("FamilyHelpDesk"), "color": .string("teal"),
                "symbol": .string("server"), "shared": .bool(true), "background-set": .string("Abstract"),
                "background-image": .string("Blue Waves"), "opacity": .int(60),
            ]
        case .sessionRename:
            ["name": .string("Help Desk"), "session": .string(session.uuidString)]
        case .sessionSet:
            ["color": .string("teal"), "symbol": .string("server"), "theme": .string("Nord"), "session": .string(session.uuidString)]
        case .tabRename:
            ["title": .string("deploy"), "tab": .string(tab.uuidString)]
        case .backgroundApply:
            [
                "background-set": .string("Abstract"), "background-image": .string("Blue Waves"), "opacity": .int(60),
                "terminal-opacity": .int(80), "tab": .string(tab.uuidString),
            ]
        case .backgroundList:
            ["set": .string("Abstract")]
        }
    }

    static func fullAction(_ verb: ChannelVerb) -> ChannelAction {
        switch verb {
        case .hello: .hello
        case .id: .id
        case .list: .list(ChannelTarget(session: session))
        case .sessionInfo: .sessionInfo(ChannelTarget(session: session))
        case .notify: .notify(ChannelNotify(title: "Build finished", body: "0 errors", sound: true, tab: tab))
        case .projectCreate:
            .projectCreate(ChannelProjectDraft(
                name: "FamilyHelpDesk", color: "teal", symbol: "server", shared: true,
                background: ChannelBackground(set: "Abstract", image: "Blue Waves"), opacity: 60
            ))
        case .sessionRename: .sessionRename(ChannelSessionRename(name: "Help Desk", session: session))
        case .sessionSet:
            .sessionSet(ChannelSessionSet(color: .named("teal"), symbol: .curated("server"), theme: .both("Nord"), session: session))
        case .tabRename: .tabRename(ChannelTabRename(title: "deploy", tab: tab))
        case .backgroundApply:
            .backgroundApply(ChannelBackgroundApply(
                picture: .named(ChannelBackground(set: "Abstract", image: "Blue Waves")), opacity: 60, terminalOpacity: 80,
                session: nil, tab: tab))
        case .backgroundList: .backgroundList(set: "Abstract")
        }
    }

    /// A body with raw JSON for `args`, for input the encoder wouldn't produce.
    static func body(verb: String, args: String = "{}") -> Data {
        Data(#"{"v":1,"id":"\#(id.uuidString)","verb":"\#(verb)","args":\#(args)}"#.utf8)
    }

    /// The bytes of a request that the CLI's own checks would stop.
    static func body(_ verb: ChannelVerb, args: [String: ChannelJSON]) throws -> Data {
        let envelope: [String: ChannelJSON] = [
            "v": .int(1), "id": .string(id.uuidString), "verb": .string(verb.rawValue), "args": .object(args),
        ]
        return try ChannelJSON.compactData(ChannelJSON.object(envelope))
    }

    static func refusal(_ data: Data) -> ChannelRefusal? {
        do {
            _ = try ChannelRequest.validate(data)
            return nil
        } catch {
            return error
        }
    }

    static func invalid(_ field: String, id: UUID? = id) -> ChannelRefusal {
        ChannelRefusal(id: id, status: .invalid, field: field)
    }
}

nonisolated struct ChannelRequestTests {
    @Test(arguments: ChannelVerb.allCases)
    func everyVerbRoundTripsThroughEncodeAndValidate(_ verb: ChannelVerb) throws {
        let args = ChannelFixture.fullArgs(verb)
        #expect(ChannelFixture.argSets(verb).reduce(into: Set<String>()) { $0.formUnion($1.keys) } == Set(verb.fields.map(\.name)))
        let request = ChannelRequest(id: ChannelFixture.id, verb: verb.rawValue, args: args, cli: "1.7.0")
        let validated = try ChannelRequest.validate(try request.encoded())
        #expect(validated == ValidatedChannelRequest(
            id: ChannelFixture.id, action: ChannelFixture.fullAction(verb), cli: "1.7.0", ignored: []
        ))
    }

    private func action(_ verb: ChannelVerb, _ args: String) -> ChannelAction? {
        (try? ChannelRequest.validate(ChannelFixture.body(verb: verb.rawValue, args: args)))?.action
    }

    private func refused(_ verb: ChannelVerb, _ args: String) -> String? {
        let refusal = ChannelFixture.refusal(ChannelFixture.body(verb: verb.rawValue, args: args))
        #expect(refusal == nil || refusal?.status == .invalid)
        return refusal?.field
    }

    @Test func renameTakesANameOrAReset() {
        #expect(action(.sessionRename, #"{"name":" Help\nDesk "}"#) == .sessionRename(ChannelSessionRename(name: "Help Desk", session: nil)))
        #expect(action(.sessionRename, #"{"reset":true}"#) == .sessionRename(ChannelSessionRename(name: nil, session: nil)))
        #expect(action(.tabRename, #"{"reset":true}"#) == .tabRename(ChannelTabRename(title: nil, tab: nil)))
        for (verb, name) in [(ChannelVerb.sessionRename, "name"), (.tabRename, "title")] {
            #expect(refused(verb, "{}") == name)
            #expect(refused(verb, #"{"reset":false}"#) == name)
            #expect(refused(verb, #"{"\#(name)":"a","reset":true}"#) == "reset")
            #expect(refused(verb, #"{"\#(name)":" \u200b","reset":true}"#) == name)
            #expect(refused(verb, #"{"\#(name)":"\ufffc"}"#) == name)
            #expect(refused(verb, #"{"\#(name)":"\#(String(repeating: "a", count: 121))"}"#) == name)
        }
    }

    @Test func setRefusesOptionsThatExcludeEachOther() {
        let values = [
            "color": #""teal""#, "reset-color": "true", "symbol": #""server""#, "symbol-name": #""bolt""#, "reset-symbol": "true",
            "theme": #""Nord""#, "dark-theme": #""Nord""#, "light-theme": #""Nord""#, "no-theme": "true",
        ]
        let excluding: Set<[String]> = [
            ["color", "reset-color"], ["symbol", "symbol-name"], ["symbol", "reset-symbol"], ["symbol-name", "reset-symbol"],
            ["theme", "dark-theme"], ["theme", "light-theme"], ["theme", "no-theme"], ["dark-theme", "no-theme"], ["light-theme", "no-theme"],
        ]
        let names = ChannelVerb.sessionSet.fields.map(\.name).filter { values[$0] != nil }
        #expect(names.count == values.count)
        for (index, first) in names.enumerated() {
            for second in names[(index + 1)...] {
                let field = refused(.sessionSet, #"{"\#(second)":\#(values[second]!),"\#(first)":\#(values[first]!)}"#)
                #expect(field == (excluding.contains([first, second]) ? second : nil), "\(first), \(second)")
            }
        }
    }

    @Test func setNeedsSomethingToSet() {
        #expect(refused(.sessionSet, "{}") == "color")
        #expect(refused(.sessionSet, #"{"session":"\#(ChannelFixture.session)"}"#) == "color")
        #expect(refused(.sessionSet, #"{"reset-color":false,"reset-symbol":false,"no-theme":false}"#) == "color")
        #expect(refused(.sessionSet, #"{"color":"teal","theme":""}"#) == "theme")
        #expect(refused(.sessionSet, #"{"symbol-name":" "}"#) == "symbol-name")
    }

    @Test func halfAPictureNamesTheMissingHalf() {
        #expect(refused(.backgroundApply, #"{"background-set":"a"}"#) == "background-image")
        #expect(refused(.backgroundApply, #"{"background-image":"a","opacity":5}"#) == "background-set")
        #expect(refused(.backgroundApply, #"{"background-set":"a","background-image":" "}"#) == "background-image")
    }

    @Test func applyNeedsOneThingToDoAndOneLevel() {
        #expect(refused(.backgroundApply, "{}") == "background-set")
        #expect(refused(.backgroundApply, #"{"none":false,"session":"\#(ChannelFixture.session)"}"#) == "background-set")
        #expect(refused(.backgroundApply, #"{"none":true,"background-set":"a","background-image":"b"}"#) == "none")
        #expect(refused(.backgroundApply, #"{"none":true,"opacity":5}"#) == "opacity")
        #expect(refused(.backgroundApply, #"{"none":true,"terminal-opacity":5}"#) == "terminal-opacity")
        #expect(refused(.backgroundApply, #"{"none":true,"session":"\#(ChannelFixture.session)","tab":"\#(ChannelFixture.tab)"}"#) == "tab")
        #expect(refused(.backgroundApply, #"{"opacity":101}"#) == "opacity")
        #expect(action(.backgroundApply, #"{"none":true}"#)
            == .backgroundApply(ChannelBackgroundApply(picture: .following, opacity: nil, terminalOpacity: nil, session: nil, tab: nil)))
        #expect(action(.backgroundApply, #"{"terminal-opacity":0}"#)
            == .backgroundApply(ChannelBackgroundApply(picture: nil, opacity: nil, terminalOpacity: 0, session: nil, tab: nil)))
        #expect(refused(.backgroundList, #"{"set":""}"#) == "set")
    }

    @Test func aFalseFlagIsAbsent() {
        #expect(action(.sessionSet, #"{"color":"teal","reset-color":false,"reset-symbol":false,"dark-theme":"Nord","no-theme":false}"#)
            == .sessionSet(ChannelSessionSet(color: .named("teal"), symbol: nil, theme: .slots(dark: "Nord", light: nil), session: nil)))
        #expect(action(.sessionRename, #"{"name":"a","reset":false}"#) == .sessionRename(ChannelSessionRename(name: "a", session: nil)))
        #expect(action(.sessionSet, #"{"reset-color":true,"reset-symbol":true,"no-theme":true}"#)
            == .sessionSet(ChannelSessionSet(color: .automatic, symbol: .dot, theme: .following, session: nil)))
    }

    @Test func encodesOffTheMainActor() async throws {
        let data = try await Task.detached {
            try ChannelRequest(id: ChannelFixture.id, verb: "hello").encoded()
        }.value
        #expect(try ChannelRequest.validate(data).action == .hello)
    }

    @Test func encodedRefusesWhatValidateRefuses() {
        let cases: [(ChannelRequest, ChannelRefusal)] = [
            (ChannelRequest(id: ChannelFixture.id, verb: "notify"), ChannelFixture.invalid("title")),
            (
                ChannelRequest(id: ChannelFixture.id, verb: "project.create", args: ["path": .string("/tmp")]),
                ChannelFixture.invalid("path")
            ),
            (
                ChannelRequest(id: ChannelFixture.id, verb: "pane.close"),
                ChannelRefusal(id: ChannelFixture.id, status: .unsupported, field: nil)
            ),
            (
                ChannelRequest(id: ChannelFixture.id, verb: "notify", args: ["title": .double(.nan)]),
                ChannelFixture.invalid("body")
            ),
        ]
        for (request, expected) in cases {
            #expect(throws: expected) { try request.encoded() }
        }
    }

    @Test func anUnknownVerbIsUnsupportedAndKeepsTheID() {
        for verb in ["pane.close", "session info", "Hello", ""] {
            #expect(ChannelFixture.refusal(ChannelFixture.body(verb: verb, args: #"{"path":"/tmp"}"#))
                == ChannelRefusal(id: ChannelFixture.id, status: .unsupported, field: nil))
        }
    }

    @Test func anUnknownEnvelopeKeyIsTolerated() throws {
        let data = Data(#"{"v":1,"id":"\#(ChannelFixture.id)","verb":"id","later":{"a":[1]},"cli":7}"#.utf8)
        let validated = try ChannelRequest.validate(data)
        #expect(validated.action == .id)
        #expect(validated.cli == nil)
    }

    @Test func theClientNameIsCleanedAndCut() throws {
        let long = "\u{1B}1.7.0" + String(repeating: "x", count: 100)
        let validated = try ChannelRequest.validate(
            try ChannelRequest(verb: "hello", cli: long).encoded()
        )
        #expect(validated.cli == "1.7.0" + String(repeating: "x", count: 27))
    }

    @Test func unknownFieldsAreDroppedAndNamedInIgnored() throws {
        var args = ChannelFixture.fullArgs(.notify)
        args["urgency"] = .string("high")
        args["badge-2"] = .int(3)
        let validated = try ChannelRequest.validate(try ChannelFixture.body(.notify, args: args))
        #expect(validated.action == ChannelFixture.fullAction(.notify))
        #expect(validated.ignored == ["badge-2", "urgency"])
    }

    @Test func ignoredNamesAreBoundedAndPlain() throws {
        var args: [String: ChannelJSON] = [
            "Upper": .int(1), "with space": .int(1), "esc\u{1B}": .int(1), "": .int(1),
            String(repeating: "a", count: 33): .int(1),
        ]
        let hostile = try ChannelRequest.validate(try ChannelFixture.body(.hello, args: args))
        #expect(hostile.ignored == [])
        for index in 0..<20 { args["x\(index)"] = .int(1) }
        let many = try ChannelRequest.validate(try ChannelFixture.body(.hello, args: args))
        #expect(many.ignored.count == ChannelLimits.maxIgnoredNames)
        #expect(many.ignored.allSatisfy { $0.hasPrefix("x") })
    }

    @Test func aNullFieldIsAbsent() throws {
        let validated = try ChannelRequest.validate(
            ChannelFixture.body(verb: "notify", args: #"{"title":"Hi","body":null,"tab":null,"path":null,"new":null}"#)
        )
        #expect(validated.action == .notify(ChannelNotify(title: "Hi", body: nil, sound: false, tab: nil)))
        #expect(validated.ignored == [])
        #expect(ChannelFixture.refusal(ChannelFixture.body(verb: "notify", args: #"{"title":null}"#))
            == ChannelFixture.invalid("title"))
    }

    @Test func missingArgsIsEmpty() throws {
        let missing = Data(#"{"v":1,"id":"\#(ChannelFixture.id)","verb":"list"}"#.utf8)
        for data in [missing, ChannelFixture.body(verb: "list", args: "null")] {
            #expect(try ChannelRequest.validate(data).action == .list(ChannelTarget(session: nil)))
        }
    }
}
