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

    /// Every field of the verb, each with a value that isn't its default.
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
        #expect(Set(args.keys) == Set(verb.fields.map(\.name)))
        let request = ChannelRequest(id: ChannelFixture.id, verb: verb.rawValue, args: args, cli: "1.7.0")
        let validated = try ChannelRequest.validate(try request.encoded())
        #expect(validated == ValidatedChannelRequest(
            id: ChannelFixture.id, action: ChannelFixture.fullAction(verb), cli: "1.7.0", ignored: []
        ))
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
