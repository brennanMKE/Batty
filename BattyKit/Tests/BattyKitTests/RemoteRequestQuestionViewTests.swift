// RemoteRequestQuestionViewTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit

/// What the question shows and where, in a window that is never ordered in or made key.
@MainActor
struct RemoteRequestQuestionViewTests {
    typealias Row = RemoteRequestQuestion.Row

    @MainActor
    private final class Drawn {
        var texts: [(text: String, frame: CGRect)] = []
    }

    private struct Probe: View {
        let question: RemoteRequestQuestionView
        let drawn: Drawn

        private func record(_ entries: [RemoteRequestQuestionTexts.Entry], _ proxy: GeometryProxy) -> Color {
            drawn.texts = entries.map { ($0.text, proxy[$0.bounds]) }
            return .clear
        }

        var body: some View {
            question.overlayPreferenceValue(RemoteRequestQuestionTexts.self) { entries in
                GeometryReader { proxy in
                    record(entries, proxy)
                }
            }
        }
    }

    @MainActor
    private final class Hosted {
        let window: OffscreenTestWindow
        let host: NSHostingView<Probe>
        private let drawn = Drawn()

        init(_ rows: [Row], requester: String? = "claude", action: RemoteRequestQuestion.Action = .allow, tabTitle: String? = nil, note: String? = nil,
             title: String = "A program on cameron wants to change this Session", groups: [RemoteRequestQuestion.Group] = [],
             kind: RemoteRequestQuestion.Kind = .change) {
            let offer = RemoteRequestOffer(
                id: UUID(), serverName: "cameron", requester: requester,
                question: RemoteRequestQuestion(sessionID: UUID(), tabTitle: tabTitle, title: title,
                                                rows: rows, groups: groups, note: note, action: action, kind: kind).cleaned)
            host = NSHostingView(rootView: Probe(question: RemoteRequestQuestionView(offer: offer, paneID: UUID()) { _ in }, drawn: drawn))
            window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                                         styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
        }

        var scrollView: NSScrollView? { Self.scrollView(in: host) }

        private static func scrollView(in view: NSView) -> NSScrollView? {
            if let found = view as? NSScrollView { return found }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }

        /// Every text drawn, with its frame from the top left, also where scrolling hides it.
        var texts: [(text: String, frame: CGRect)] { drawn.texts }

        func frame(of text: String) -> CGRect? { texts.first { $0.text == text }?.frame }
        func shows(_ text: String) -> Bool {
            guard let frame = frame(of: text) else { return false }
            return !frame.isEmpty && host.bounds.contains(frame)
        }
    }

    /// Every field that `project.create` (#1047) can send; more than `session.set` (#1048) has.
    private static let everyField: [Row] = [
        .init(label: "Name", before: "Client work", after: "Help Desk"),
        .init(label: "Color", before: "blue", after: "teal"),
        .init(label: "Symbol", before: "terminal", after: "lifepreserver"),
        .init(label: "Theme", before: "Nord", after: "Solarized Dark"),
        .init(label: "Background", before: "None", after: "Mountains, Half Dome"),
        .init(label: "Opacity", before: "20%", after: "35%"),
        .init(label: "Shared", before: "No", after: "Yes"),
    ]

    @Test func everyOrdinaryChangeIsVisibleWithoutScrolling() {
        let hosted = Hosted(Self.everyField, action: .review)
        #expect(hosted.scrollView == nil)
        #expect(!hosted.texts.contains { $0.text.contains("Scroll to see") })
        for row in Self.everyField {
            #expect(hosted.shows(row.label), "\(row.label)")
            #expect(hosted.shows(row.after), "\(row.label)")
        }
    }

    /// Wherever the program puts the cut, the count and its own name stay in view, above the buttons.
    @Test(arguments: [40, 100, 128, 300], [false, true])
    func changesThatDoNotFitAreCounted(length: Int, isLongLast: Bool) throws {
        let long = String(repeating: "W", count: length)
        let filler = (0..<8).map { Row(label: "Field \($0)", before: long, after: long) }
        let theme = Row(label: "Theme", before: "Nord", after: "Dracula")
        let hosted = Hosted(isLongLast ? [theme] + filler : filler + [theme])
        #expect(hosted.scrollView != nil)
        let bounds = hosted.host.bounds
        let note = try #require(hosted.frame(of: "9 changes. Scroll to see all of them."))
        let requester = try #require(hosted.frame(of: "claude"))
        let allow = try #require(hosted.frame(of: "Allow"))
        let decline = try #require(hosted.frame(of: "Don't Allow"))
        let scroll = try #require(hosted.scrollView)
        let scrollFrame = scroll.convert(scroll.bounds, to: nil)
        let scrollBottom = bounds.height - scrollFrame.minY
        for frame in [note, requester, allow, decline] {
            #expect(!frame.isEmpty)
            #expect(bounds.contains(frame))
        }
        #expect(note.minY >= scrollBottom - 0.5)
        #expect(requester.minY >= note.maxY)
        #expect(allow.minY >= requester.maxY)
        #expect(decline.minY >= requester.maxY)
    }

    /// The program picks the lengths, so every one near the cut is tried: either each change is in
    /// view, or the count is.
    @Test func noLengthHidesAChangeWithoutSayingSo() throws {
        var scrolled = 0
        for before in ["", "Client work", String(repeating: "M", count: 100)] {
            for length in stride(from: 1, through: 100, by: 3) {
                let long = String(repeating: "W", count: length)
                let rows = [Row(label: "Name", before: before, after: long), Row(label: "Tab title", before: "zsh", after: long),
                            Row(label: "Background", before: "", after: "Half Dome"), Row(label: "Theme", before: "Nord", after: "Dracula")]
                let hosted = Hosted(rows)
                let comment: Comment = "\(length) after \(before.count)"
                let requester = try #require(hosted.frame(of: RemoteRequestQuestionView.requesterLabel))
                if hosted.scrollView == nil {
                    for (text, frame) in hosted.texts.prefix(while: { $0.text != RemoteRequestQuestionView.requesterLabel }) {
                        #expect(!frame.isEmpty && frame.maxY <= requester.minY, comment)
                        #expect(hosted.host.bounds.contains(frame), "\(text), \(comment)")
                    }
                    #expect(hosted.shows("Dracula"), comment)
                } else {
                    scrolled += 1
                    #expect(hosted.shows("4 changes. Scroll to see all of them."), comment)
                }
            }
        }
        #expect(scrolled > 0 && scrolled < 102)
    }

    @Test func oneChangeThatDoesNotFitSaysSo() {
        let hosted = Hosted([.init(label: "Name", before: nil, after: String(repeating: "W", count: 2_000))])
        #expect(hosted.shows("1 change. Scroll to see all of it."))
    }

    @Test func anEmptyValueIsShownAsNone() {
        let hosted = Hosted([.init(label: "Color", before: "blue", after: ""), .init(label: "Theme", before: "", after: "Nord")])
        #expect(hosted.texts.map(\.text).filter { $0 == "None" }.count == 2)
        #expect(hosted.shows("None"))
    }

    @Test func automaticIsBattysWord() {
        let hosted = Hosted([.init(label: "Color", before: "Teal", after: "", isAutomatic: true),
                             .init(label: "Symbol", before: "Tools", after: "")])
        #expect(hosted.shows("Automatic"))
        #expect(hosted.shows("None"))
        #expect(RemoteRequestQuestionView.spokenRow(.init(label: "Color", before: "Teal", after: "", isAutomatic: true))
            == "Color: Teal changes to Automatic")
    }

    /// Outside the rows, so that it isn't counted as a change and can't be scrolled away.
    @Test func anotherTabIsNamedAboveTheChanges() throws {
        let long = String(repeating: "W", count: 300)
        let hosted = Hosted((0..<8).map { .init(label: "Field \($0)", before: long, after: long) }, tabTitle: "logs")
        #expect(hosted.scrollView != nil)
        #expect(hosted.shows("Tab") && hosted.shows("logs"))
        #expect(hosted.shows("8 changes. Scroll to see all of them."))
        #expect(try #require(hosted.frame(of: "logs")).maxY <= (try #require(hosted.frame(of: "Field 0"))).minY)
    }

    /// Below the rows, so that it isn't scrolled away with them.
    @Test func theNoteIsOutsideTheScrollArea() throws {
        let note = "It notifies you even if this Session is muted."
        let long = String(repeating: "W", count: 300)
        let hosted = Hosted((0..<8).map { .init(label: "Field \($0)", before: long, after: long) }, note: note)
        let scroll = try #require(hosted.scrollView)
        let scrollBottom = hosted.host.bounds.height - scroll.convert(scroll.bounds, to: nil).minY
        #expect(hosted.shows(note))
        #expect(try #require(hosted.frame(of: note)).minY >= scrollBottom - 0.5)
        #expect(try #require(hosted.frame(of: note)).maxY <= (try #require(hosted.frame(of: "Allow"))).minY)
        #expect(!Hosted([.init(label: "Name", before: "a", after: "b")]).texts.contains { $0.text == note })
    }

    @Test func theDownloadNoteIsShownInFull() {
        let note = "Batty doesn't have this background image on this Mac yet. If you click Allow, it downloads the image from batty.sstools.co and then sets it."
        let hosted = Hosted([.init(label: "Background", before: "", after: "Blue Waves (Abstract)"),
                             .init(label: "Image Opacity", before: "", after: "30%")], note: note)
        #expect(hosted.scrollView == nil)
        for shown in [note, "Blue Waves (Abstract)", "30%", "Allow", "Don't Allow"] { #expect(hosted.shows(shown), "\(shown)") }
    }

    /// The most text a Reminder can have, old and new.
    @Test(arguments: ["W", "lorem "])
    func theLongestReminderFits(_ word: String) {
        func text(_ last: String) -> String { String(repeating: word, count: 500 / word.count - 1) + last }
        let note = "It notifies you even if this Session is muted."
        let hosted = Hosted([.init(label: "Reminder", before: text("old"), after: text("new")),
                             .init(label: "When", before: "Thu, Oct 15 at 9:00 AM", after: "30 min after you click Allow")], note: note)
        #expect(hosted.scrollView != nil)
        for shown in ["2 changes. Scroll to see all of them.", note, "claude", "Allow", "Don't Allow"] {
            #expect(hosted.shows(shown), "\(shown)")
        }
    }

    /// The most that one `session.set` changes.
    @Test func fourRowsFit() {
        let rows: [Row] = [
            .init(label: "Color", before: "Teal (automatic)", after: "Orange"),
            .init(label: "Symbol", before: "Server Rack (automatic)", after: "Mac App"),
            .init(label: "Dark Theme", before: "Catppuccin Macchiato", after: "Solarized Dark Higher Contrast"),
            .init(label: "Light Theme", before: "", after: "Catppuccin Latte"),
        ]
        let hosted = Hosted(rows)
        #expect(hosted.scrollView == nil)
        for row in rows {
            #expect(hosted.shows(row.label), "\(row.label)")
            #expect(hosted.shows(row.after), "\(row.label)")
        }
    }

    @Test func voiceOverReadsEachRowAsOneChange() {
        #expect(RemoteRequestQuestionView.spokenRow(.init(label: "Color", before: "blue", after: "")) == "Color: blue changes to None")
        #expect(RemoteRequestQuestionView.spokenRow(.init(label: "Theme", before: "", after: "Nord")) == "Theme: None changes to Nord")
        #expect(RemoteRequestQuestionView.spokenRow(.init(label: "Name", before: nil, after: "Help Desk")) == "Name: Help Desk")
    }

    // MARK: - Showing a terminal

    private func showQuestion(command: String = "/bin/zsh -lic claude", reason: String? = "wants to edit files outside its folder") async throws -> RemoteRequestQuestion {
        let fixture = ProgramShowFixture(asksTheUser: true)
        fixture.serve([ProgramShowFixture.terminal(command: command)])
        try await fixture.ask(reason.map { ["reason": .string($0)] } ?? [:])
        return try #require(fixture.question)
    }

    private func hosted(_ question: RemoteRequestQuestion) -> Hosted {
        Hosted(question.rows, note: question.note, title: question.title, groups: question.groups, kind: question.kind)
    }

    @Test func aShowQuestionDrawsEveryFact() async throws {
        let question = try await showQuestion()
        let hosted = hosted(question)
        #expect(hosted.scrollView == nil)
        #expect(question.rows.count == 7)
        for row in question.rows {
            #expect(hosted.shows(row.label), "\(row.label)")
            #expect(hosted.shows(row.after), "\(row.label)")
        }
        #expect(hosted.shows(try #require(question.note)))
        #expect(hosted.shows("Allow") && hosted.shows("Don't Allow"))
    }

    @Test func theReasonIsLastAndLabeled() async throws {
        let question = try await showQuestion()
        let hosted = hosted(question)
        #expect(question.rows.last?.label == "The program says")
        let label = try #require(hosted.frame(of: "The program says"))
        let reason = try #require(hosted.frame(of: "wants to edit files outside its folder"))
        #expect(abs(label.minY - reason.minY) < 4)
        #expect(label.maxX <= reason.minX)
        for row in question.rows.dropLast() {
            let frame = try #require(hosted.frame(of: row.after))
            #expect(frame.maxY <= reason.minY)
        }
        #expect(!hosted.texts.contains { $0.text != "wants to edit files outside its folder" && $0.text.contains("wants to edit") })
    }

    /// The most that the server and the program can fill it with.
    @Test func aShowQuestionThatDoesNotFitCountsLines() async throws {
        let question = try await showQuestion(command: String(repeating: "W", count: 9_000), reason: String(repeating: "W", count: 200))
        let hosted = hosted(question)
        #expect(hosted.scrollView != nil)
        for shown in ["7 lines. Scroll to see all of them.", try #require(question.note), "Allow", "Don't Allow"] {
            #expect(hosted.shows(shown), "\(shown)")
        }
        #expect(RemoteRequestQuestionView.moreNote(count: 7) == "7 changes. Scroll to see all of them.")
    }

    // MARK: - Showing several terminals

    /// Terminals named `names`, each with its number in its folder.
    private func severalQuestion(_ names: [String], reason: String = "they wait for your approval") async throws -> RemoteRequestQuestion {
        let fixture = ProgramShowFixture(asksTheUser: true)
        let ids = names.indices.map { "t\($0)" }
        fixture.serve(zip(ids, names).map { id, name in
            ProgramShowFixture.terminal(id, folder: "/srv/\(id)", command: "run \(id)", description: name, parent: "asking")
        })
        try await fixture.ask(["ids": .array(ids.map { .string($0) }), "placement": .string("right"), "reason": .string(reason)])
        return try #require(fixture.question)
    }

    @Test func eachTerminalsFactsAreInItsBlock() async throws {
        let hosted = hosted(try await severalQuestion(["Claude", "Claude"]))
        let titles = hosted.texts.filter { $0.text == "Claude" }.map(\.frame)
        try #require(titles.count == 2)
        for (index, title) in titles.enumerated() {
            let number = try #require(hosted.frame(of: "\(index + 1)"))
            #expect(abs(number.midY - title.midY) < 4 && number.maxX <= title.minX)
            for fact in ["run t\(index)", "/srv/t\(index)"] {
                let frame = try #require(hosted.frame(of: fact))
                #expect(frame.minY >= title.maxY - 1, "\(fact)")
                if index == 0 { #expect(frame.maxY <= titles[1].minY, "\(fact)") }
            }
        }
        #expect(RemoteRequestQuestionView.spokenRow(.init(label: "You can", before: nil, after: "Type in it"), of: "Claude: api") == "Claude: api, You can: Type in it")
    }

    @Test(arguments: [2, 5, 8])
    func fiveAndEightFitOrSayThatThereIsMore(count: Int) async throws {
        let question = try await severalQuestion((0..<count).map { "Claude: \($0)" })
        let hosted = hosted(question)
        let note = "\(count) terminals. Scroll to see all of them."
        if hosted.scrollView == nil {
            #expect(!hosted.texts.contains { $0.text == note })
            for index in 0..<count { #expect(hosted.shows("Claude: \(index)") && hosted.shows("/srv/t\(index)")) }
        } else {
            #expect(hosted.shows(note))
        }
        #expect((hosted.scrollView == nil) == (count == 2))
        #expect(hosted.host.bounds.height < 760)
    }

    @Test func opensAndReasonAreOutsideTheScrollArea() async throws {
        let reason = String(repeating: "W", count: 200)
        let hosted = hosted(try await severalQuestion((0..<8).map { "Claude: \($0)" }, reason: reason))
        let scroll = try #require(hosted.scrollView)
        let scrollBottom = hosted.host.bounds.height - scroll.convert(scroll.bounds, to: nil).minY
        for text in ["8 terminals. Scroll to see all of them.", "Opens", "In 8 new Panes to the right, one below the other", "The program says", reason, "Allow"] {
            #expect(hosted.shows(text), "\(text)")
            #expect(try #require(hosted.frame(of: text)).minY >= scrollBottom - 1, "\(text)")
        }
    }

    @Test func aLongNameHidesNoOtherTerminal() async throws {
        let hosted = hosted(try await severalQuestion([String(repeating: "W", count: 9_000), "Claude: api"]))
        let second = try #require(hosted.frame(of: "Claude: api"))
        #expect(!second.isEmpty)
        if hosted.scrollView != nil { #expect(hosted.shows("2 terminals. Scroll to see all of them.")) }
        let long = try #require(hosted.texts.first { $0.text.hasPrefix("WWW") })
        #expect(long.text.unicodeScalars.count <= 120 && long.frame.maxY <= second.minY)
        #expect(hosted.shows("In 2 new Panes to the right, one below the other") && hosted.shows("Don't Allow"))
    }

    @Test func oneTerminalLooksAsBefore() async throws {
        let question = try await showQuestion()
        #expect(question.groups.isEmpty)
        #expect(question.rows.map(\.label) == ["Terminal", "Runs", "Folder", "Started", "Opens", "You can", "The program says"])
        #expect(hosted(question).host.fittingSize.width == RemoteRequestQuestionView.width)
        #expect(hosted(try await severalQuestion(["a", "b"])).host.fittingSize.width == RemoteRequestQuestionView.groupsWidth)
    }
}
