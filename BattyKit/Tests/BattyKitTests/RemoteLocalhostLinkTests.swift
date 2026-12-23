// RemoteLocalhostLinkTests.swift

@testable import BattyKit
import Foundation
import GhosttyTerminal
import Testing

/// Hands each lookup to the test, which answers it.
@MainActor
final class FakeLocalhostResolver: RemoteLocalhostResolving {
    struct Lookup: Sendable {
        let link: LoopbackLink
        let continuation: CheckedContinuation<RemoteLocalhostResult, Never>
        func finish(_ result: RemoteLocalhostResult) { continuation.resume(returning: result) }
    }

    var thisMacPins: Set<String> = []
    /// Set to answer every lookup at once.
    var immediate: RemoteLocalhostResult?
    private(set) var lookupCount = 0
    let lookups = AsyncMailbox<Lookup>()

    func isThisMac(pin: String) -> Bool { thisMacPins.contains(pin) }

    func resolve(_ link: LoopbackLink, server: RemoteServerRef) async -> RemoteLocalhostResult {
        lookupCount += 1
        if let immediate { return immediate }
        return await withCheckedContinuation { lookups.put(Lookup(link: link, continuation: $0)) }
    }
}

/// A localhost link in a remote Tab names the server, so it never opens this Mac's own.
@MainActor
struct RemoteLocalhostLinkTests {
    private static let page = URL(string: "https://gordon.tail1234.ts.net:3000/a?b#c")!
    private static let localhost = "http://localhost:3000/a?b#c"
    private static let notShared = "Not opened: localhost:3000 is on gordon, not this Mac. To share it, run there: batty server share --port 3000 --tailnet"

    private let clock = TestClock()
    private let testDefaults = TestDefaults()
    private let opener = FakeURLOpener()
    private let resolver = FakeLocalhostResolver()

    private final class Answers {
        var all: [RemoteLinkAnswer] = []
    }

    private let answers = Answers()

    private func makeModel(policy: RemoteHostRequestPolicy? = nil) -> RemoteTabModel {
        if let policy {
            RemoteHostRequestPolicyStore.setPolicy(policy, kind: .openLink, pin: "aa", defaults: testDefaults.defaults)
        }
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock,
                                   defaults: testDefaults.defaults, linkOpener: opener, localhostResolver: resolver)
        model.announceLinkNotice = { _ in }
        model.copyPath = { _ in }
        return model
    }

    private func makeTab() throws -> TabRuntime {
        var spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa", name: "gordon"),
                                 request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: clock)
        spec.linkOpener = opener
        spec.localhostResolver = resolver
        let tab = TabRuntime(remote: spec)
        try #require(tab.remote).announceLinkNotice = { _ in }
        return tab
    }

    private func ask(_ model: RemoteTabModel, _ url: String = localhost, id: String = "r1") throws {
        let answers = answers
        model.receiveLinkRequest(try #require(RemoteLinkRequest(id: id, urlString: url))) { answers.all.append($0) }
    }

    // MARK: Click

    @Test func clickOpensTheTailnetAddress() async throws {
        defer { testDefaults.tearDown() }
        let tab = try makeTab()
        let model = try #require(tab.remote)
        tab.terminalDelegate.terminalDidRequestOpenURL(Self.localhost, kind: .unknown)
        #expect(model.linkNotice == "Looking for localhost:3000 on gordon\u{2026}")
        #expect(opener.opened.isEmpty)
        try #require(await resolver.lookups.next()).finish(.open(Self.page))
        await model.linkCheckTask?.value
        #expect(opener.opened == [Self.page])
        #expect(model.linkNotice == "Opened localhost:3000 on gordon at its tailnet address")
    }

    @Test func clickNotSharedOpensNothingAndSaysHowToShare() async {
        defer { testDefaults.tearDown() }
        resolver.immediate = .notShared
        let model = makeModel()
        model.openLink(Self.localhost, kind: .osc8)
        await model.linkCheckTask?.value
        #expect(opener.opened.isEmpty)
        #expect(model.linkNotice == Self.notShared)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(9)) == 0)
        #expect(await clock.advance(by: .seconds(1)) == 1)
        await model.linkNoticeTask?.value
        #expect(model.linkNotice == nil)
    }

    @Test func clickOnASharedPortWithoutAnAnswerSaysSo() async {
        defer { testDefaults.tearDown() }
        resolver.immediate = .noAnswer
        let model = makeModel()
        model.openLink(Self.localhost, kind: .unknown)
        await model.linkCheckTask?.value
        #expect(opener.opened.isEmpty)
        #expect(model.linkNotice == "Not opened: gordon shares port 3000, but nothing usable answers there")
    }

    @Test func httpsLinkThatIsNotSharedNamesNoCommand() async {
        defer { testDefaults.tearDown() }
        resolver.immediate = .notShared
        let model = makeModel()
        model.openLink("https://localhost:3000/", kind: .unknown)
        await model.linkCheckTask?.value
        #expect(model.linkNotice == "Not opened: localhost:3000 is on gordon, not this Mac")
    }

    @Test(arguments: ["http://app.localhost:3000/", "ftp://localhost/a", "http://u@localhost:3000/", "http://[::1]:3000/", "http://127.0.0.2:3000/"])
    func noticeOnlyFormsAreNotLookedUp(text: String) {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        model.openLink(text, kind: .unknown)
        #expect(resolver.lookupCount == 0)
        #expect(opener.opened.isEmpty)
        #expect(model.linkNotice?.hasPrefix("Not opened: ") == true)
        #expect(model.linkNotice?.hasSuffix(" is on gordon, not this Mac") == true)
    }

    @Test(arguments: LoopbackLinkTests.loopbackHosts)
    func noFormReachesTheOpenerAsWritten(host: String) async throws {
        defer { testDefaults.tearDown() }
        resolver.immediate = .notShared
        let model = makeModel(policy: .open)
        for text in ["http://\(host)/", "http://\(host):3000/", "https://\(host)"] {
            model.openLink(text, kind: .unknown)
            await model.linkCheckTask?.value
            if let request = RemoteLinkRequest(id: "r", urlString: text) {
                let answers = answers
                model.receiveLinkRequest(request) { answers.all.append($0) }
                await model.linkRequestCheckTask?.value
            }
        }
        #expect(opener.opened.isEmpty)
        #expect(!answers.all.isEmpty)
        #expect(answers.all.allSatisfy { $0 == .declined })
    }

    @Test func clickOnThisMacsServerOpensUnchanged() {
        defer { testDefaults.tearDown() }
        resolver.thisMacPins = ["aa"]
        let model = makeModel()
        model.openLink(Self.localhost, kind: .unknown)
        model.openLink("http://app.localhost/", kind: .unknown)
        #expect(opener.opened.map(\.absoluteString) == [Self.localhost, "http://app.localhost/"])
        #expect(resolver.lookupCount == 0)
        #expect(model.linkNotice == nil)
    }

    @Test func secondClickReplacesTheFirst() async throws {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        model.openLink("http://localhost:3000/", kind: .unknown)
        let first = model.linkCheckTask
        let firstLookup = try #require(await resolver.lookups.next())
        model.openLink("http://localhost:4000/", kind: .unknown)
        #expect(model.linkNotice == "Looking for localhost:4000 on gordon\u{2026}")
        firstLookup.finish(.open(URL(string: "https://g.ts.net:3000/")!))
        await first?.value
        #expect(opener.opened.isEmpty)
        #expect(model.linkNotice == "Looking for localhost:4000 on gordon\u{2026}")
        let page = URL(string: "https://g.ts.net:4000/")!
        try #require(await resolver.lookups.next()).finish(.open(page))
        await model.linkCheckTask?.value
        #expect(opener.opened == [page])
    }

    @Test func anotherLinkReplacesALookup() async throws {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        model.openLink(Self.localhost, kind: .unknown)
        let lookup = try #require(await resolver.lookups.next())
        model.openLink("https://example.com/", kind: .unknown)
        #expect(model.linkNotice == nil)
        lookup.finish(.open(Self.page))
        await model.linkCheckTask?.value
        #expect(opener.opened == [URL(string: "https://example.com/")!])
        #expect(model.linkNotice == nil)
    }

    // MARK: Request

    @Test func requestOpensTheTailnetAddressAndAnswersOpenedOnce() async throws {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        try ask(model)
        #expect(answers.all.isEmpty)
        try #require(await resolver.lookups.next()).finish(.open(Self.page))
        await model.linkRequestCheckTask?.value
        model.cancelLinkOffer()
        #expect(answers.all == [.opened])
        #expect(opener.opened == [Self.page])
        #expect(model.linkNotice == "Opened localhost:3000 on gordon at its tailnet address")
    }

    @Test func requestAnswersDeclinedWhenTheOpenerFails() async throws {
        defer { testDefaults.tearDown() }
        opener.result = false
        resolver.immediate = .open(Self.page)
        let model = makeModel()
        try ask(model)
        await model.linkRequestCheckTask?.value
        #expect(answers.all == [.declined])
        #expect(model.linkNotice == nil)
    }

    @Test(arguments: [RemoteLocalhostResult.notShared, .noAnswer])
    func requestNotSharedAnswersDeclinedOnce(result: RemoteLocalhostResult) async throws {
        defer { testDefaults.tearDown() }
        resolver.immediate = result
        let model = makeModel()
        try ask(model)
        await model.linkRequestCheckTask?.value
        model.cancelLinkOffer()
        #expect(answers.all == [.declined])
        #expect(opener.opened.isEmpty)
        #expect(model.linkNotice?.hasPrefix("Not opened: ") == true)
    }

    @Test func requestOnThisMacsServerOpensUnchanged() throws {
        defer { testDefaults.tearDown() }
        resolver.thisMacPins = ["aa"]
        try ask(makeModel())
        #expect(answers.all == [.opened])
        #expect(opener.opened.map(\.absoluteString) == [Self.localhost])
        #expect(resolver.lookupCount == 0)
    }

    @Test func aClickLeavesARequestsLookupRunning() async throws {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        try ask(model)
        let lookup = try #require(await resolver.lookups.next())
        model.openLink("https://example.com/", kind: .unknown)
        lookup.finish(.open(Self.page))
        await model.linkRequestCheckTask?.value
        #expect(answers.all == [.opened])
        #expect(opener.opened == [URL(string: "https://example.com/")!, Self.page])
    }

    @Test func neverDeclinesWithoutALookupOrNotice() throws {
        defer { testDefaults.tearDown() }
        let model = makeModel(policy: .never)
        try ask(model)
        #expect(answers.all == [.declined])
        #expect(resolver.lookupCount == 0)
        #expect(model.linkNotice == nil)
        #expect(opener.opened.isEmpty)
    }

    @Test func askShowsTheTailnetAddress() async throws {
        defer { testDefaults.tearDown() }
        resolver.immediate = .open(Self.page)
        let model = makeModel(policy: .ask)
        try ask(model)
        #expect(model.pendingLinkOffer == nil)
        await model.linkRequestCheckTask?.value
        let offer = try #require(model.pendingLinkOffer)
        #expect(offer.url == Self.page)
        #expect(model.linkNotice == nil)
        #expect(answers.all.isEmpty)
        #expect(opener.opened.isEmpty)
        model.resolveLinkOffer(open: true)
        #expect(answers.all == [.opened])
        #expect(opener.opened == [Self.page])
        #expect(model.linkNotice == "Opened localhost:3000 on gordon at its tailnet address")
    }

    @Test func askWithNothingToOpenShowsNoQuestion() async throws {
        defer { testDefaults.tearDown() }
        resolver.immediate = .notShared
        let model = makeModel(policy: .ask)
        try ask(model)
        await model.linkRequestCheckTask?.value
        #expect(model.pendingLinkOffer == nil)
        #expect(answers.all == [.declined])
        #expect(model.linkNotice == Self.notShared)
    }

    @Test func askTimeIncludesTheLookup() async throws {
        defer { testDefaults.tearDown() }
        let model = makeModel(policy: .ask)
        try ask(model)
        let lookup = try #require(await resolver.lookups.next())
        await clock.advance(by: .seconds(2))
        lookup.finish(.open(Self.page))
        await model.linkRequestCheckTask?.value
        #expect(model.pendingLinkOffer != nil)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(5900)) == 0)
        #expect(await clock.advance(by: .milliseconds(100)) == 1)
        await model.linkOfferTask?.value
        #expect(model.pendingLinkOffer == nil)
        #expect(answers.all == [.declined])
    }

    @Test(arguments: [RemoteHostRequestPolicy.open, .ask])
    func localhostRequestsCountTowardTheRateLimit(policy: RemoteHostRequestPolicy) async throws {
        defer { testDefaults.tearDown() }
        resolver.immediate = .notShared
        let model = makeModel(policy: policy)
        for i in 0..<6 {
            try ask(model, id: "r\(i)")
            await model.linkRequestCheckTask?.value
        }
        #expect(answers.all == Array(repeating: .declined, count: 6))
        #expect(resolver.lookupCount == 5)
    }

    @Test func streamDropWhileLookingAnswersDeclinedAndOpensNothing() async throws {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller)))
        try ask(model)
        let requested = try #require(await resolver.lookups.next())
        model.openLink("http://localhost:4000/", kind: .unknown)
        let clicked = try #require(await resolver.lookups.next())
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .reconnecting(attempt: 1)))
        #expect(answers.all == [.declined])
        #expect(model.linkNotice == nil)
        requested.finish(.open(Self.page))
        clicked.finish(.open(Self.page))
        await model.linkRequestCheckTask?.value
        await model.linkCheckTask?.value
        #expect(answers.all == [.declined])
        #expect(opener.opened.isEmpty)
        #expect(model.linkNotice == nil)
    }

    @Test func closingTheTabStopsALookup() async throws {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        model.openLink(Self.localhost, kind: .unknown)
        let lookup = try #require(await resolver.lookups.next())
        model.cancelLinkChecks()
        lookup.finish(.open(Self.page))
        await model.linkCheckTask?.value
        #expect(opener.opened.isEmpty)
    }

    @Test func closingATabWithoutAViewStopsItsLookups() async throws {
        defer { testDefaults.tearDown() }
        let tab = try makeTab()
        let model = try #require(tab.remote)
        try ask(model)
        let requested = try #require(await resolver.lookups.next())
        model.openLink(Self.localhost, kind: .unknown)
        let clicked = try #require(await resolver.lookups.next())
        #expect(!TerminalHostStore.shared.hasTerminalView(forTabID: tab.id))
        TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id)
        #expect(answers.all == [.declined])
        requested.finish(.open(Self.page))
        clicked.finish(.open(Self.page))
        await model.linkRequestCheckTask?.value
        await model.linkCheckTask?.value
        #expect(opener.opened.isEmpty)
        #expect(answers.all == [.declined])
    }

    // MARK: Sign-in

    @Test func signInPageOpensWithAWarning() async throws {
        defer { testDefaults.tearDown() }
        let text = "https://example.com/auth?redirect_uri=http://localhost:8085/cb"
        let warning = "This sign-in returns to localhost on gordon, so it may not finish here. Use a code if it offers one."
        let requested = makeModel()
        try ask(requested, text)
        #expect(answers.all == [.opened])
        #expect(requested.linkNotice == warning)

        let clicked = makeModel()
        clicked.openLink(text, kind: .unknown)
        #expect(clicked.linkNotice == warning)
        #expect(opener.opened == [URL(string: text)!, URL(string: text)!])
        #expect(resolver.lookupCount == 0)
        #expect(await clock.waitForSleepers(2))
        #expect(await clock.advance(by: .seconds(29)) == 0)
        #expect(await clock.advance(by: .seconds(1)) == 2)

        resolver.thisMacPins = ["aa"]
        let here = makeModel()
        here.openLink(text, kind: .unknown)
        #expect(here.linkNotice == nil)
    }
}
