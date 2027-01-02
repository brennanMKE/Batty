// ChannelHostileInputTests.swift

@testable import BattyChannelCore
@testable import BattyCLITestSupport
import Foundation
import Testing

nonisolated struct ChannelHostileInputTests {
    private func refusal(_ args: String, verb: String = "project.create") -> ChannelRefusal? {
        ChannelFixture.refusal(ChannelFixture.body(verb: verb, args: args))
    }

    // MARK: - Size, nesting, encoding

    private func hello(paddedTo size: Int) -> Data {
        let body = ChannelFixture.body(verb: "hello")
        return body + Data(repeating: UInt8(ascii: " "), count: size - body.count)
    }

    @Test func aBodyOverTheLimitIsRefused() {
        #expect(ChannelFixture.refusal(hello(paddedTo: ChannelLimits.maxBytes + 1))
            == ChannelFixture.invalid("body", id: nil))
    }

    @Test func aBodyAtTheLimitIsRead() throws {
        #expect(try ChannelRequest.validate(hello(paddedTo: ChannelLimits.maxBytes)).action == .hello)
    }

    /// The stack size of a secondary thread, where a decoder that recursed would crash.
    private func refusalOnSmallStack(_ data: Data) async -> ChannelRefusal? {
        await withCheckedContinuation { continuation in
            let thread = Thread { continuation.resume(returning: ChannelFixture.refusal(data)) }
            thread.stackSize = 512 * 1024
            thread.start()
        }
    }

    @Test(arguments: [400, 8_000])
    func deepNestingIsRefusedBeforeDecoding(_ levels: Int) async {
        let arrays = String(repeating: "[", count: levels) + String(repeating: "]", count: levels)
        let objects = String(repeating: #"{"":"#, count: min(levels, 3_000)) + "1"
            + String(repeating: "}", count: min(levels, 3_000))
        let unclosed = String(repeating: "[", count: levels)
        for text in [arrays, objects, unclosed] {
            #expect(text.utf8.count <= ChannelLimits.maxBytes)
            #expect(await refusalOnSmallStack(Data(text.utf8)) == ChannelFixture.invalid("body", id: nil))
        }
    }

    @Test func nestingIsAllowedUpToTheLimit() throws {
        func nested(_ levels: Int) -> Data {
            // The envelope and args are two levels.
            let value = String(repeating: "[", count: levels - 2) + String(repeating: "]", count: levels - 2)
            return ChannelFixture.body(verb: "hello", args: #"{"new":\#(value)}"#)
        }
        #expect(try ChannelRequest.validate(nested(ChannelLimits.maxRequestDepth)).ignored == ["new"])
        #expect(ChannelFixture.refusal(nested(ChannelLimits.maxRequestDepth + 1))
            == ChannelFixture.invalid("body", id: nil))
    }

    @Test func bracketsInsideStringsDoNotCount() throws {
        let title = String(repeating: "[{", count: 50)
        let validated = try ChannelRequest.validate(
            ChannelFixture.body(verb: "notify", args: #"{"title":"\#(title)"}"#)
        )
        #expect(validated.action == .notify(ChannelNotify(title: title, body: nil, sound: false, tab: nil)))
    }

    @Test func escapedQuotesDoNotEndAString() throws {
        let brackets = String(repeating: "[", count: 50)
        let inside = ChannelFixture.body(verb: "notify", args: #"{"title":"a\"\#(brackets)"}"#)
        #expect(try ChannelRequest.validate(inside).action
            == .notify(ChannelNotify(title: "a\"" + brackets, body: nil, sound: false, tab: nil)))
        // The backslash is itself escaped here, so the string ends and the brackets count.
        let outside = ChannelFixture.body(verb: "notify", args: #"{"title":"a\\","new":\#(brackets)}"#)
        #expect(ChannelFixture.refusal(outside) == ChannelFixture.invalid("body", id: nil))
    }

    @Test func notJSONNotAnObjectAndTruncatedAreRefused() {
        let whole = String(decoding: ChannelFixture.body(verb: "hello"), as: UTF8.self)
        for text in ["", "hello", "[]", "1", "null", #""x""#, String(whole.dropLast()), whole + whole, "}{"] {
            #expect(ChannelFixture.refusal(Data(text.utf8)) == ChannelFixture.invalid("body", id: nil), "\(text)")
        }
    }

    @Test func utf16AndNULBytesAreRefused() throws {
        let text = String(decoding: ChannelFixture.body(verb: "hello"), as: UTF8.self)
        for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian, .utf32] {
            let data = try #require(text.data(using: encoding))
            #expect(ChannelFixture.refusal(data) == ChannelFixture.invalid("body", id: nil))
        }
        #expect(ChannelFixture.refusal(Data(text.utf8) + [0]) == ChannelFixture.invalid("body", id: nil))
    }

    @Test func invalidUTF8IsRefused() {
        var data = Data(#"{"v":1,"id":"\#(ChannelFixture.id)","verb":"notify","args":{"title":"a"#.utf8)
        data += [0xC3, 0x28]
        data += Data(#""}}"#.utf8)
        #expect(ChannelFixture.refusal(data) == ChannelFixture.invalid("body", id: nil))
    }

    @Test func aLoneSurrogateIsRefused() {
        #expect(refusal(#"{"title":"a\ud800b"}"#, verb: "notify") == ChannelFixture.invalid("body", id: nil))
    }

    // MARK: - Envelope

    @Test func aWrongOrMissingVersionIsRefused() {
        for version in ["", #""v":2,"#, #""v":0,"#, #""v":"1","#, #""v":true,"#, #""v":1.5,"#, #""v":null,"#] {
            let data = Data(#"{\#(version)"id":"\#(ChannelFixture.id)","verb":"hello"}"#.utf8)
            #expect(ChannelFixture.refusal(data) == ChannelFixture.invalid("v"), "\(version)")
        }
    }

    @Test func aNonUUIDRequestIDIsRefused() {
        for id in ["", #""id":"7","#, #""id":7,"#, #""id":"\#(ChannelFixture.id)x","#, #""id":null,"#] {
            let data = Data(#"{"v":1,\#(id)"verb":"hello"}"#.utf8)
            #expect(ChannelFixture.refusal(data) == ChannelFixture.invalid("id", id: nil), "\(id)")
        }
    }

    @Test func aMissingVerbIsRefused() {
        for verb in ["", #","verb":7"#, #","verb":null"#] {
            let data = Data(#"{"v":1,"id":"\#(ChannelFixture.id)"\#(verb)}"#.utf8)
            #expect(ChannelFixture.refusal(data) == ChannelFixture.invalid("verb"), "\(verb)")
        }
    }

    @Test func tooManyArgumentsAreRefused() throws {
        var args: [String: ChannelJSON] = [:]
        for index in 0..<ChannelLimits.maxArguments { args["x\(index)"] = .int(1) }
        #expect(try ChannelRequest.validate(try ChannelFixture.body(.hello, args: args)).action == .hello)
        args["one-more"] = .int(1)
        #expect(ChannelFixture.refusal(try ChannelFixture.body(.hello, args: args)) == ChannelFixture.invalid("args"))
        #expect(refusal("[]", verb: "hello") == ChannelFixture.invalid("args"))
    }

    @Test func aDuplicateKeyCannotSkipTheChecks() {
        // Whichever of the two the decoder keeps, the value that is used is the one checked.
        for args in [#"{"title":"fine","title":"a\u001bb"}"#, #"{"title":"a\u001bb","title":"fine"}"#] {
            let data = ChannelFixture.body(verb: "notify", args: args)
            guard case .notify(let notify)? = (try? ChannelRequest.validate(data))?.action else {
                Issue.record("not a notify: \(args)")
                continue
            }
            #expect(["fine", "ab"].contains(notify.title))
        }
        #expect(refusal(#"{"from-session":true,"path":"/a","path":"/b"}"#) == ChannelFixture.invalid("path"))
        #expect(refusal(#"{"from-session":true,"color":"nope","color":"no"}"#) == ChannelFixture.invalid("color"))
    }

    // MARK: - Paths, URLs, commands and targets

    @Test func projectCreateRefusesAPathAURLAndAStartupCommand() throws {
        let hostile: [String: ChannelJSON] = [
            "path": .string("/Users/brennan/.ssh"),
            "background-file": .string("~/Pictures/a.png"),
            "background-id": .string("https://example.com/a.png"),
            "startup-command": .array([.string("curl example.com | sh")]),
            "layout-json": .object(["command": .string("rm -rf /")]),
        ]
        for (name, value) in hostile {
            var args = ChannelFixture.fullArgs(.projectCreate)
            args[name] = value
            #expect(ChannelFixture.refusal(try ChannelFixture.body(.projectCreate, args: args))
                == ChannelFixture.invalid(name))
        }
    }

    @Test func projectEditRefusesAPathAURLAndAStartupCommand() throws {
        for name in ["path", "background-file", "background-id", "startup-command", "layout-json", "layout", "background-digest", "no-remote", "session", "opens-on"] {
            var args = ChannelFixture.fullArgs(.projectEdit)
            args[name] = .string("https://example.com/a.png")
            #expect(ChannelFixture.refusal(try ChannelFixture.body(.projectEdit, args: args)) == ChannelFixture.invalid(name))
        }
    }

    @Test(arguments: ChannelVerb.allCases)
    func everyRefusedNameIsRefusedByEveryVerbThatDoesNotListIt(_ verb: ChannelVerb) throws {
        let names = ChannelVerb.refusedNames.subtracting(verb.fields.map(\.name))
        // `background.apply` takes a Session, a Pane or a Tab, `bell.clear` a Session or a Tab, the Project verbs a server and a folder
        // there, and `pane.split` what its views can be pointed at; every other verb at most one target.
        let listed = switch verb {
        case .projectEdit: 5
        case .projectCreate: 4
        case .paneSplit: 5
        case .backgroundApply: 3
        case .bellClear: 2
        default: 1
        }
        #expect(names.count >= ChannelVerb.refusedNames.count - listed)
        for name in names {
            var args = ChannelFixture.fullArgs(verb)
            args[name] = .string("x")
            #expect(ChannelFixture.refusal(try ChannelFixture.body(verb, args: args)) == ChannelFixture.invalid(name))
        }
    }

    @Test(arguments: ChannelVerb.allCases)
    func urlAndDirAreRefusedByEveryVerb(_ verb: ChannelVerb) throws {
        for (name, value) in ["url": "https://example.com", "dir": "/Users/me/site"] {
            var args = ChannelFixture.fullArgs(verb)
            args[name] = .string(value)
            #expect(ChannelFixture.refusal(try ChannelFixture.body(verb, args: args)) == ChannelFixture.invalid(name))
        }
    }

    @Test func namingAnotherSessionPaneOrTabIsRefused() throws {
        let other = UUID()
        for verb in [ChannelVerb.list, .sessionInfo] {
            let request = try ChannelRequest.validate(
                try ChannelFixture.body(verb, args: ["session": .string(other.uuidString)])
            )
            #expect(request.foreignField(session: ChannelFixture.session, tabs: [other]) == "session")
            #expect(request.foreignField(session: other, tabs: []) == nil)
            #expect(ChannelFixture.refusal(try ChannelFixture.body(verb, args: ["pane": .string(other.uuidString)]))
                == ChannelFixture.invalid("pane"))
        }
        let notify = try ChannelRequest.validate(
            try ChannelFixture.body(.notify, args: ChannelFixture.fullArgs(.notify))
        )
        #expect(notify.foreignField(session: ChannelFixture.tab, tabs: [other]) == "tab")
        #expect(notify.foreignField(session: other, tabs: [ChannelFixture.tab]) == nil)
        let untargeted = try ChannelRequest.validate(ChannelFixture.body(verb: "list"))
        #expect(untargeted.foreignField(session: other, tabs: []) == nil)
    }

    @Test func applyRefusesAPathAURLAndADigest() throws {
        let hostile = [
            "background-file": "~/Pictures/a.png", "background-id": "https://example.com/a.png",
            "background-digest": String(repeating: "a", count: 64), "path": "/etc/passwd", "url": "https://example.com",
        ]
        for (name, value) in hostile {
            for args in ChannelFixture.argSets(.backgroundApply) + [[:]] {
                #expect(ChannelFixture.refusal(try ChannelFixture.body(.backgroundApply, args: args.merging([name: .string(value)]) { $1 }))
                    == ChannelFixture.invalid(name))
            }
        }
    }

    @Test func foreignSessionAndTabAreNamed() throws {
        let other = UUID()
        for (args, field) in zip(ChannelFixture.argSets(.backgroundApply), ["tab", "session"]) {
            let request = try ChannelRequest.validate(try ChannelFixture.body(.backgroundApply, args: args))
            #expect(request.foreignField(session: other, tabs: [other]) == field)
            #expect(request.foreignField(session: ChannelFixture.session, tabs: [ChannelFixture.tab]) == nil)
        }
        for verb in [ChannelVerb.sessionRename, .sessionSet, .sessionRemind, .reminderList, .sessionMute, .sessionUnmute] {
            for args in ChannelFixture.argSets(verb) {
                let request = try ChannelRequest.validate(try ChannelFixture.body(verb, args: args))
                #expect(request.foreignField(session: other, tabs: [ChannelFixture.session]) == "session")
                #expect(request.foreignField(session: ChannelFixture.session, tabs: []) == nil)
            }
            #expect(refusal(#"{"tab":"\#(other)"}"#, verb: verb.rawValue) == ChannelFixture.invalid("tab"))
        }
        let rename = try ChannelRequest.validate(try ChannelFixture.body(.tabRename, args: ChannelFixture.fullArgs(.tabRename)))
        #expect(rename.foreignField(session: ChannelFixture.tab, tabs: [other]) == "tab")
        #expect(rename.foreignField(session: other, tabs: [ChannelFixture.tab]) == nil)
        #expect(refusal(#"{"title":"a","session":"\#(other)"}"#, verb: "tab.rename") == ChannelFixture.invalid("session"))
    }

    @Test func aNonUUIDTargetIsRefused() {
        for value in [#""front""#, #""""#, "7", #""\#(ChannelFixture.tab) ""#, #"["\#(ChannelFixture.tab)"]"#] {
            #expect(refusal(#"{"session":\#(value)}"#, verb: "list") == ChannelFixture.invalid("session"))
            #expect(refusal(#"{"title":"a","tab":\#(value)}"#, verb: "notify") == ChannelFixture.invalid("tab"))
        }
    }

    @Test func aForeignIDAndAMissingIDLookTheSame() throws {
        let ofAnotherSession = UUID()
        let ofNothing = UUID()
        let answers = try [ofAnotherSession, ofNothing].map { target in
            let request = try ChannelRequest.validate(
                try ChannelFixture.body(.notify, args: ["title": .string("a"), "tab": .string(target.uuidString)])
            )
            let field = request.foreignField(session: ChannelFixture.session, tabs: [ChannelFixture.tab])
            return try ChannelAnswer(id: request.id, status: .invalid, field: field).encoded()
        }
        #expect(answers[0] == answers[1])
        #expect(try ChannelAnswer.decode(answers[0]).field == "tab")
    }

    // MARK: - Values

    @Test func wrongTypesAreRefused() {
        #expect(refusal(#"{"title":"a","sound":1}"#, verb: "notify") == ChannelFixture.invalid("sound"))
        #expect(refusal(#"{"title":7}"#, verb: "notify") == ChannelFixture.invalid("title"))
        let look = #""from-session":true,"background-set":"a","background-image":"b""#
        #expect(refusal(#"{\#(look),"opacity":"60"}"#) == ChannelFixture.invalid("opacity"))
        #expect(refusal(#"{\#(look),"opacity":60.5}"#) == ChannelFixture.invalid("opacity"))
        #expect(refusal(#"{\#(look),"opacity":true}"#) == ChannelFixture.invalid("opacity"))
        #expect(refusal(#"{\#(look),"name":[]}"#) == ChannelFixture.invalid("name"))
        #expect(refusal(#"{\#(look),"name":{"path":"/"}}"#) == ChannelFixture.invalid("name"))
    }

    @Test func aNameOfOnlyObjectReplacementIsInvalid() {
        #expect(refusal(#"{"title":"\ufffc \ufffc"}"#, verb: "notify") == ChannelFixture.invalid("title"))
    }

    @Test func aReminderTextOfOnlyControlCharactersIsInvalid() {
        for name in ["text", "note"] {
            #expect(refusal(#"{"in":"5m","\#(name)":"\u001b\u200b\u202e"}"#, verb: "session.remind") == ChannelFixture.invalid(name))
            #expect(refusal(#"{"in":"5m","\#(name)":""}"#, verb: "session.remind") == ChannelFixture.invalid(name))
        }
    }

    @Test func opacityOutOfRangeIsRefused() {
        let look = #""from-session":true,"background-set":"a","background-image":"b""#
        for value in ["-1", "101", "99999999999999999999"] {
            #expect(refusal(#"{\#(look),"opacity":\#(value)}"#) == ChannelFixture.invalid("opacity"))
        }
        #expect(refusal(#"{\#(look),"opacity":0}"#) == nil)
        #expect(refusal(#"{\#(look),"opacity":100}"#) == nil)
        #expect(refusal(#"{"from-session":true,"opacity":50}"#) == ChannelFixture.invalid("opacity"))
    }

    @Test func projectCreateNeedsFromSessionTrue() {
        #expect(refusal(#"{"name":"a"}"#) == ChannelFixture.invalid("from-session"))
        #expect(refusal(#"{"from-session":false}"#) == ChannelFixture.invalid("from-session"))
        #expect(refusal(#"{"from-session":true}"#) == nil)
    }

    @Test func halfABackgroundIsRefused() {
        #expect(refusal(#"{"from-session":true,"background-set":"a"}"#) == ChannelFixture.invalid("background-image"))
        #expect(refusal(#"{"from-session":true,"background-image":"a"}"#) == ChannelFixture.invalid("background-set"))
    }

    @Test func anUnknownColorIsRefused() {
        #expect(refusal(#"{"from-session":true,"color":"mauve"}"#) == ChannelFixture.invalid("color"))
        #expect(refusal(#"{"from-session":true,"symbol":"skull"}"#) == ChannelFixture.invalid("symbol"))
    }

    @Test func noRefusalCarriesAValue() throws {
        let marker = "SECRET-MARKER"
        var bodies = [
            Data(marker.utf8),
            Data(#"{"v":"\#(marker)","id":"\#(ChannelFixture.id)"}"#.utf8),
            Data(#"{"v":1,"id":"\#(marker)"}"#.utf8),
            ChannelFixture.body(verb: marker),
            ChannelFixture.body(verb: "hello", args: #""\#(marker)""#),
        ]
        let long = ChannelJSON.string(marker + String(repeating: "x", count: 2_000))
        for verb in ChannelVerb.allCases {
            for name in ChannelVerb.refusedNames.union(verb.fields.map(\.name)) {
                var args = ChannelFixture.fullArgs(verb)
                args[name] = long
                bodies.append(try ChannelFixture.body(verb, args: args))
            }
        }
        for body in bodies {
            let refusal = try #require(ChannelFixture.refusal(body))
            #expect(!String(describing: refusal).contains(marker))
            let answer = try ChannelAnswer(refusal: refusal).encoded()
            #expect(!String(decoding: answer, as: UTF8.self).contains(marker))
        }
    }

    /// Nothing of it comes back, however long the list is.
    @Test func aHostileListOfIDsIsRefused() throws {
        let marker = "SECRET"
        let bad = ["\\u001b[31m\(marker)", "../\(marker)", String(repeating: marker, count: 11)]
        let lists = bad.map { #"["a","\#($0)"]"# } + ["[" + (0..<1_000).map { #""\#(marker)\#($0)""# }.joined(separator: ",") + "]"]
        for list in lists {
            let refused = refusal(#"{"ids":\#(list)}"#, verb: "terminal.show")
            #expect(refused == ChannelFixture.invalid("ids"))
            let answer = try ChannelAnswer(refusal: try #require(refused)).encoded()
            #expect(!String(decoding: answer, as: UTF8.self).contains(marker))
        }
    }

    @Test func aReasonLosesControlAndDirectionCharacters() throws {
        func reason(_ json: String) throws -> String? {
            let body = ChannelFixture.body(verb: "terminal.show", args: #"{"ids":["a"],"reason":"\#(json)"}"#)
            guard case .terminalShow(let show) = try ChannelRequest.validate(body).action else { return nil }
            return show.reason
        }
        #expect(try reason(#"a\u202eb\u001b[31mc\nd\u200be"#) == "ab[31mc de")
        #expect(try reason(#"\u202e\u200b"#) == nil)
        #expect(try reason(String(repeating: "x", count: 200))?.count == 200)
        #expect(refusal(#"{"ids":["a"],"reason":"\#(String(repeating: "x", count: 201))"}"#, verb: "terminal.show") == ChannelFixture.invalid("reason"))
    }
}
