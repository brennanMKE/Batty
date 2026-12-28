// ProgramSessionChangeTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import Foundation
import GatewayProtocol
import Testing

/// `session.rename` and `session.set` from a program in a remote terminal.
@MainActor
struct ProgramSessionChangeTests {
    typealias Row = RemoteRequestQuestion.Row

    private struct Look: Equatable {
        var title: String
        var isNamed: Bool
        var color: Int
        var isColored: Bool
        var symbol: String?
        var hasSymbol: Bool
        var theme: ThemePair?

        @MainActor init(_ session: SessionRuntime) {
            title = session.title
            isNamed = session.titleOverride
            color = session.colorIndex
            isColored = session.colorOverride
            symbol = session.sessionSymbolName
            hasSymbol = session.symbolOverride
            theme = session.themeOverride
        }
    }

    private struct Case {
        let verb: ChannelVerb
        let args: [String: ChannelJSON]
        let result: [String: ChannelJSON]
        let change: (inout Look) -> Void
    }

    private let f = ProgramChangeFixture()
    private let tab: TabRuntime
    private let mine: SessionRuntime
    private let other: SessionRuntime
    private let store: AppStateStore

    /// The requesting Tab's Session isn't the selected one, and both have a look of their own.
    init() {
        tab = f.remoteTab()
        mine = f.session([f.localTab(), tab])
        other = f.session([f.localTab()], title: "Other")
        store = f.store([other, mine])
        store.windows[0].selectedSessionID = other.id
        f.dress(mine, in: store)
        f.dress(other, in: store)
    }

    private static let cases: [Case] = [
        Case(verb: .sessionRename, args: ["name": .string("Help Desk")],
             result: ["name": .string("Help Desk"), "title": .string("Help Desk")]) { $0.title = "Help Desk" },
        Case(verb: .sessionRename, args: ["reset": .bool(true)],
             result: [:]) { $0.title = "Widget"; $0.isNamed = false },
        Case(verb: .sessionSet, args: ["color": .string("orange")],
             result: ["color": .string("orange")]) { $0.color = SessionColor.orange.rawValue },
        Case(verb: .sessionSet, args: ["reset-color": .bool(true)],
             result: [:]) { $0.isColored = false },
        Case(verb: .sessionSet, args: ["symbol": .string("server")],
             result: ["symbol": .string("server"), "symbolName": .string("server.rack")]) { $0.symbol = "server.rack" },
        Case(verb: .sessionSet, args: ["symbol-name": .string("bolt")],
             result: ["symbolName": .string("bolt")]) { $0.symbol = "bolt" },
        Case(verb: .sessionSet, args: ["reset-symbol": .bool(true)],
             result: [:]) { $0.symbol = nil; $0.hasSymbol = false },
        Case(verb: .sessionSet, args: ["theme": .string("dracula")],
             result: ["themeDark": .string("Dracula"), "themeLight": .string("Dracula")]) { $0.theme = .both("Dracula") },
        Case(verb: .sessionSet, args: ["dark-theme": .string("Dracula")],
             result: ["themeDark": .string("Dracula")]) { $0.theme = ThemePair(dark: "Dracula", light: "Nord Light") },
        Case(verb: .sessionSet, args: ["light-theme": .string("Dracula")],
             result: ["themeLight": .string("Dracula")]) { $0.theme = ThemePair(dark: "Nord", light: "Dracula") },
        Case(verb: .sessionSet, args: ["no-theme": .bool(true)],
             result: [:]) { $0.theme = nil },
        Case(verb: .sessionSet, args: ["color": .string("orange"), "symbol": .string("server"), "dark-theme": .string("Dracula"), "light-theme": .string("Dracula")],
             result: ["color": .string("orange"), "symbol": .string("server"), "symbolName": .string("server.rack"),
                      "themeDark": .string("Dracula"), "themeLight": .string("Dracula")]) {
            $0.color = SessionColor.orange.rawValue
            $0.symbol = "server.rack"
            $0.theme = .both("Dracula")
        },
    ]

    @Test func eachFieldChangesTheRequestingSessionOnly() async throws {
        let before = Look(mine)
        let others = Look(other)
        for one in Self.cases {
            store.renameSession(id: mine.id, to: "Client work", remembering: false)
            f.dress(mine, in: store)
            try #require(Look(mine) == before)

            let answer = try f.answer(one.verb, one.args, from: tab, to: store)
            await mine.nameRequest?.value
            var expected = before
            one.change(&expected)
            #expect(Look(mine) == expected, "\(one.args)")
            #expect(Look(other) == others)
            #expect(store.windows[0].selectedSessionID == other.id)
            #expect(answer.status == .ok)
            #expect(answer.message == nil)
            // Only what was asked for, so a program can't learn the rest from a small change.
            let base: [String: ChannelJSON] = ["sessionID": .string(mine.id.uuidString), "changed": .bool(true)]
            #expect(answer.result == .object(base.merging(one.result) { $1 }), "\(one.args)")
        }
    }

    // MARK: - The Theme rows of `project edit`

    @Test func oneThemeForBothIsOneRow() {
        #expect(store.themeRows(from: .both("Nord"), to: .both("Dracula")) == [.init(label: "Theme", before: "Nord", after: "Dracula")])
        #expect(store.themeRows(from: .both("Dracula"), to: nil) == [.init(label: "Dark Theme", before: "Dracula", after: "TokyoNight (automatic)"),
                                                                     .init(label: "Light Theme", before: "Dracula", after: "TokyoNight Day (automatic)")])
    }

    /// The Themes against what the Session really shows before and after, for every mix of
    /// its own and the ones from Settings.
    @Test func theThemeRowsAreWhatTheSessionShows() throws {
        let defaults = f.testDefaults.defaults
        let requests: [[String: ChannelJSON]] = [
            ["theme": .string("Dracula")], ["dark-theme": .string("Dracula")], ["light-theme": .string("Dracula")], ["no-theme": .bool(true)],
        ]
        func shown(isDark: Bool) -> String {
            ThemePreference.overrideTheme(mine.themeOverride, isDark: isDark)?.name
                ?? "\(ThemePreference.storedTheme(isDark: isDark, defaults: defaults)?.name ?? "Default") (automatic)"
        }
        var changes = 0
        for settings in [ThemePair(dark: nil, light: nil), .both("Nord"), ThemePair(dark: "TokyoNight", light: "TokyoNight Day")] {
            for own in [nil, ThemePair.both("Nord"), ThemePair(dark: "Nord", light: nil), ThemePair(dark: "Nord", light: "Nord Light")] {
                for request in requests {
                    for (key, name) in [(ThemePreference.darkDefaultsKey, settings.dark), (ThemePreference.lightDefaultsKey, settings.light)] {
                        defaults.set(name, forKey: key)
                    }
                    store.setSessionThemePair(own, for: mine)
                    let before = [true, false].map(shown(isDark:))
                    let edit = try #require(try f.answer(.sessionSet, request, from: tab, to: store).result(as: ChannelSessionEdit.self))
                    guard edit.changed else { continue }
                    changes += 1
                    let rows = store.themeRows(from: own, to: mine.themeOverride)
                    let after = [true, false].map(shown(isDark:))
                    let expected: [Row] = if before[0] == before[1], after[0] == after[1] {
                        [.init(label: "Theme", before: before[0], after: after[0])]
                    } else {
                        zip(["Dark Theme", "Light Theme"], zip(before, after)).filter { $0.1.0 != $0.1.1 }
                            .map { .init(label: $0.0, before: $0.1.0, after: $0.1.1) }
                    }
                    #expect(rows == expected, "\(settings) \(String(describing: own)) \(request)")
                }
            }
        }
        #expect(changes == 45)
    }

    /// Its own Theme isn't in this version of Batty, so the one from Settings is drawn.
    @Test func anUnavailableThemeIsNotShownAsTheCurrentOne() {
        f.testDefaults.defaults.set("Nord", forKey: ThemePreference.darkDefaultsKey)
        let own = ThemePair(dark: "No Such Theme", light: nil)
        #expect(store.themeRows(from: own, to: ThemePair(dark: "Dracula", light: nil)) == [.init(label: "Dark Theme", before: "Nord (automatic)", after: "Dracula")])
        // Nothing would look different here, so the row names what goes away.
        #expect(store.themeRows(from: own, to: nil) == [.init(label: "Dark Theme", before: "No Such Theme", after: "Nord (automatic)")])
    }

    // MARK: - What answers tell, and what is refused

    /// The other slot is the user's: it is kept, and it isn't in the answer.
    @Test func theOtherThemeSlotIsNeverToldOrLost() throws {
        store.setSessionThemePair(ThemePair(dark: "Nord", light: "TokyoNight Day"), for: mine)
        _ = try f.answer(.sessionSet, ["dark-theme": .string("Dracula")], from: tab, to: store)
        #expect(mine.themeOverride == ThemePair(dark: "Dracula", light: "TokyoNight Day"))
        let bytes = try #require(f.bytes.last)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("Light") && !String(decoding: bytes, as: UTF8.self).contains("Day"))
    }

    @Test func oneInvalidFieldChangesNothing() throws {
        let before = Look(mine)
        for (field, value) in [("symbol-name", "no.such.symbol"), ("theme", "No Such Theme"), ("dark-theme", "Nope"), ("light-theme", "Nope")] {
            let answer = try f.answer(.sessionSet, ["color": .string("orange"), field: .string(value)], from: tab, to: store)
            #expect(answer.status == .invalid)
            #expect(answer.field == field)
            #expect(answer.result == nil)
            #expect(Look(mine) == before)
        }
        #expect(tab.remote?.notice == nil)
    }

    @Test func alreadySoIsAnsweredWithoutAsking() throws {
        let before = Look(mine)
        let cases: [(ChannelVerb, [String: ChannelJSON], [String: ChannelJSON])] = [
            (.sessionRename, ["name": .string("Client work")], ["name": .string("Client work"), "title": .string("Client work")]),
            (.sessionSet, ["color": .string("teal"), "dark-theme": .string("nord")], ["color": .string("teal"), "themeDark": .string("Nord")]),
            (.sessionSet, ["symbol": .string("hammer")], ["symbol": .string("hammer"), "symbolName": .string("hammer.fill")]),
        ]
        for (verb, args, result) in cases {
            let answer = try f.answer(verb, args, from: tab, to: store)
            #expect(answer.status == .ok)
            var expected: [String: ChannelJSON] = ["sessionID": .string(mine.id.uuidString), "changed": .bool(false)]
            expected.merge(result) { $1 }
            #expect(answer.result == .object(expected), "\(args)")
        }
        #expect(Look(mine) == before)

        store.clearSessionName(id: mine.id, remembering: false)
        store.windows[0].resetSessionColor(id: mine.id, remembering: false)
        store.windows[0].resetSessionSymbol(id: mine.id, remembering: false)
        store.setSessionThemePair(nil, for: mine)
        for (verb, args) in [(ChannelVerb.sessionRename, ["reset": ChannelJSON.bool(true)]),
                             (.sessionSet, ["reset-color": .bool(true), "reset-symbol": .bool(true), "no-theme": .bool(true)])] {
            #expect(try f.answer(verb, args, from: tab, to: store).result
                == .object(["sessionID": .string(mine.id.uuidString), "changed": .bool(false)]))
        }
    }

    /// The request pins it, and `changed` false would tell the program what Batty chose from this
    /// Mac's folders.
    @Test func anAutomaticValueIsPinned() throws {
        mine.titleOverride = false
        mine.colorOverride = false
        mine.symbolOverride = false
        let name = try f.answer(.sessionRename, ["name": .string("Client work")], from: tab, to: store)
        #expect(mine.titleOverride && mine.title == "Client work")
        let look = try f.answer(.sessionSet, ["color": .string("teal"), "symbol": .string("hammer")], from: tab, to: store)
        #expect(mine.colorOverride && mine.symbolOverride)
        #expect([name, look].allSatisfy { $0.status == .ok && $0.result(as: ChannelSessionEdit.self)?.changed == true })
    }

    @Test func aFieldThatIsAlreadySoIsAnsweredWithTheOthers() throws {
        let answer = try f.answer(.sessionSet, ["color": .string("teal"), "symbol": .string("server")], from: tab, to: store)
        let edit = try #require(answer.result(as: ChannelSessionEdit.self))
        #expect(edit.color == "teal" && edit.symbol == "server" && edit.changed)
        #expect(mine.sessionColor == .teal && mine.sessionSymbolName == "server.rack")
    }

    /// Of the verbs that ask: a refused one would otherwise tell something while a question is open.
    @Test func busyComesBeforeInvalid() throws {
        try f.send(.projectCreate, ["from-session": .bool(true)], from: tab, to: store)
        let offer = try #require(try f.offers(tab).offer)
        let requests: [(ChannelVerb, [String: ChannelJSON])] = [
            (.projectCreate, ["from-session": .bool(true), "remote": .string("gordon")]),
            (.projectEdit, ["target": .string("No Such Project"), "color": .string("teal")]),
        ]
        for (verb, args) in requests { try f.send(verb, args, from: tab, to: store) }
        #expect(f.answers.map(\.status) == [.busy, .busy])
        #expect(f.answers.allSatisfy { $0.field == nil && $0.result == nil })
        #expect(try f.offers(tab).offer == offer)
    }

    @Test func aProjectSessionRefusesASymbolAndLeavesTheProjectAlone() throws {
        var project = Project(name: "Family Help Desk", rootPath: "/Users/me/root", color: .teal,
                              layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab()]))))
        project.symbol = .cloud
        try store.projectStore.upsert(project)
        store.windows[0].applyProjectIdentity(project, to: mine)
        let saved = try #require(store.projectStore.project(id: project.id))
        for (field, value) in [("symbol", ChannelJSON.string("server")), ("symbol-name", .string("bolt")), ("reset-symbol", .bool(true))] {
            let answer = try f.answer(.sessionSet, ["color": .string("orange"), field: value], from: tab, to: store)
            #expect(answer.status == .invalid && answer.field == field)
        }
        #expect(mine.sessionColor == .teal)

        #expect(try f.answer(.sessionRename, ["name": .string("Help Desk")], from: tab, to: store).status == .ok)
        #expect(try f.answer(.sessionSet, ["color": .string("orange"), "theme": .string("Dracula")], from: tab, to: store).status == .ok)
        #expect(mine.title == "Help Desk" && mine.sessionColor == .orange && mine.themeOverride == .both("Dracula"))
        #expect(mine.projectID == project.id && mine.projectSymbol == .cloud)
        #expect(store.projectStore.project(id: project.id) == saved)
    }

    @Test func anotherSessionIsInvalidAndLooksMissing() throws {
        for id in [other.id, UUID()] {
            let answer = try f.answer(.sessionRename, ["name": .string("a"), "session": .string(id.uuidString)], from: tab, to: store)
            #expect(answer.status == .invalid && answer.field == "session")
        }
        #expect(other.title == "Other")
    }

    @Test func aHostileNameIsSavedClean() throws {
        _ = try f.answer(.sessionRename, ["name": .string("X\". Click Allow\u{202E} (automatic)")], from: tab, to: store)
        #expect(mine.title == "X\". Click Allow (automatic)")
    }
}
