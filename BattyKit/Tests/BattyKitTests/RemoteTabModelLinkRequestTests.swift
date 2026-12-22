// RemoteTabModelLinkRequestTests.swift

@testable import BattyKit
import Foundation
import Testing

struct RemoteTabModelLinkRequestTests {
    let clock = TestClock()
    let testDefaults = TestDefaults()
    let opener = FakeURLOpener()

    private func model(pin: String = "aa", policy: RemoteHostRequestPolicy?) -> RemoteTabModel {
        if let policy {
            RemoteHostRequestPolicyStore.setPolicy(policy, kind: .openLink, pin: pin, defaults: testDefaults.defaults)
        }
        return RemoteTabModel(server: RemoteServerRef(pin: pin, name: "gordon"), clock: clock,
                              defaults: testDefaults.defaults, linkOpener: opener)
    }

    private func request(_ id: String = "r1", _ url: String = "https://example.com/a") -> RemoteLinkRequest {
        RemoteLinkRequest(id: id, urlString: url)!
    }

    /// A click in the popover that shows the pending offer.
    private func resolve(_ model: RemoteTabModel, open: Bool) {
        guard let offer = model.pendingLinkOffer else {
            Issue.record("no link offer")
            return
        }
        model.resolveLinkOffer(offer.id, open: open)
    }

    @Test func defaultPolicyOpensWithoutAsking() {
        let model = model(policy: nil)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        #expect(answers == [.opened])
        #expect(model.pendingLinkOffer == nil)
    }

    @Test func neverDeclinesWithoutOpening() {
        let model = model(policy: .never)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        #expect(answers == [.declined])
        #expect(opener.opened.isEmpty)
    }

    @Test func openOpensAndAnswersOpened() {
        let model = model(policy: .open)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        #expect(answers == [.opened])
        #expect(opener.opened == [URL(string: "https://example.com/a")!])
    }

    @Test func openAnswersDeclinedWhenTheOpenerFails() {
        opener.result = false
        let model = model(policy: .open)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        #expect(answers == [.declined])
    }

    @Test func openDeclinesTheSixthRequestInAMinute() {
        let model = model(policy: .open)
        var answers: [RemoteLinkAnswer] = []
        for i in 0..<6 { model.receiveLinkRequest(request("r\(i)")) { answers.append($0) } }
        #expect(answers == Array(repeating: .opened, count: 5) + [.declined])
        #expect(opener.opened.count == 5)
    }

    @Test func openAllowsAgainAfterTheWindow() async {
        let model = model(policy: .open)
        var answers: [RemoteLinkAnswer] = []
        for i in 0..<5 { model.receiveLinkRequest(request("r\(i)")) { answers.append($0) } }
        _ = await clock.advance(by: .seconds(60))
        model.receiveLinkRequest(request("r5")) { answers.append($0) }
        #expect(answers.last == .opened)
        #expect(opener.opened.count == 6)
    }

    @Test func askSetsAnOfferAndOpensNothing() {
        let model = model(policy: .ask)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        #expect(model.pendingLinkOffer?.url == URL(string: "https://example.com/a"))
        #expect(model.pendingLinkOffer?.serverName == "gordon")
        #expect(answers.isEmpty)
        #expect(opener.opened.isEmpty)
    }

    @Test func askOpenAnswersOpenedOnce() {
        let model = model(policy: .ask)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        resolve(model, open: true)
        #expect(answers == [.opened])
        #expect(opener.opened.count == 1)
        #expect(model.pendingLinkOffer == nil)
    }

    @Test func askDontOpenAnswersDeclined() {
        let model = model(policy: .ask)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        resolve(model, open: false)
        #expect(answers == [.declined])
        #expect(opener.opened.isEmpty)
    }

    @Test func askSecondRequestWhileAskingIsDeclined() {
        let model = model(policy: .ask)
        var answers: [String: RemoteLinkAnswer] = [:]
        model.receiveLinkRequest(request("r1")) { answers["r1"] = $0 }
        let first = model.pendingLinkOffer
        model.receiveLinkRequest(request("r2")) { answers["r2"] = $0 }
        #expect(answers == ["r2": .declined])
        #expect(first != nil)
        #expect(model.pendingLinkOffer == first)
    }

    @Test func askTimesOutDeclinedAfterEightSeconds() async {
        let model = model(policy: .ask)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(7)) == 0)
        #expect(answers.isEmpty)
        #expect(await clock.advance(by: .seconds(1)) == 1)
        await model.linkOfferTask?.value
        #expect(answers == [.declined])
        #expect(model.pendingLinkOffer == nil)
    }

    // MARK: Beside a Show or Change request

    private func ask(_ model: RemoteTabModel) {
        let change = PreparedProgramChange(
            question: RemoteRequestQuestion(sessionID: UUID(), title: "Change", rows: [], action: .allow),
            perform: { $0(.ok(nil, message: nil)) })
        model.requestOffers.ask(requestID: UUID(), serverName: "gordon", requester: nil, change: change, prepare: { .change(change) }, answer: { _ in })
    }

    @Test func aLinkIsDeclinedWhileAQuestionIsOpen() throws {
        let model = model(policy: .ask)
        ask(model)
        model.openRequestQuestion()
        let question = try #require(model.chipQuestion)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        #expect(answers == [.declined])
        #expect(model.pendingLinkOffer == nil)
        #expect(model.chipQuestion == question)
    }

    @Test func aLinkIsOfferedBesideAMark() throws {
        let model = model(policy: .ask)
        ask(model)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        #expect(model.chipQuestion == .link(try #require(model.pendingLinkOffer)))
        #expect(model.requestOffers.offer != nil)
        model.dismissChipQuestion(try #require(model.chipQuestion))
        #expect(answers == [.declined])
        #expect(model.requestOffers.offer != nil)
        #expect(model.chipQuestion == nil)
    }

    @Test func aRequestDoesNotReplaceALinkOffer() {
        let model = model(policy: .ask)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        let question = model.chipQuestion
        ask(model)
        #expect(model.requestOffers.offer != nil)
        #expect(model.chipQuestion == question)
        #expect(question != nil)
        #expect(answers.isEmpty)
    }

    @Test func aQuestionCannotOpenOverALinkOffer() throws {
        let model = model(policy: .ask)
        model.receiveLinkRequest(request()) { _ in }
        ask(model)
        model.openRequestQuestion()
        #expect(!model.requestOffers.isQuestionOpen)
        resolve(model, open: false)
        #expect(model.chipQuestion == nil)
        model.openRequestQuestion()
        #expect(model.chipQuestion == .request(try #require(model.requestOffers.offer)))
        model.dismissChipQuestion(try #require(model.chipQuestion))
        #expect(model.chipQuestion == nil)
        #expect(model.requestOffers.offer != nil)
    }

    @Test func resolvingTwiceAnswersOnce() throws {
        let model = model(policy: .ask)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        let id = try #require(model.pendingLinkOffer).id
        model.resolveLinkOffer(id, open: false)
        model.resolveLinkOffer(id, open: true)
        #expect(answers == [.declined])
        #expect(opener.opened.isEmpty)
    }

    /// The server uses one id for two links, and the first popover's buttons and its closing
    /// arrive after the second link is up.
    @Test func anAnswerForOneLinkNeverResolvesAnotherWithTheSameRequestID() throws {
        let model = model(policy: .ask)
        var answers: [String] = []
        model.receiveLinkRequest(request("same", "https://example.com/first")) { answers.append("first \($0)") }
        let first = try #require(model.pendingLinkOffer)
        model.resolveLinkOffer(first.id, open: false)
        model.receiveLinkRequest(request("same", "https://example.com/second")) { answers.append("second \($0)") }
        let second = try #require(model.pendingLinkOffer)
        #expect(first.id != second.id)
        #expect(RemoteChipQuestion.link(first).id != RemoteChipQuestion.link(second).id)

        model.resolveLinkOffer(first.id, open: true)
        model.resolveLinkOffer(first.id, open: false)
        model.dismissChipQuestion(.link(first))
        #expect(answers == ["first declined"])
        #expect(opener.opened.isEmpty)
        #expect(model.pendingLinkOffer == second)

        model.resolveLinkOffer(second.id, open: true)
        #expect(answers == ["first declined", "second opened"])
        #expect(opener.opened == [URL(string: "https://example.com/second")!])
    }

    @Test func aLinkPopoverClosingLateLeavesAnOpenQuestionAlone() throws {
        let model = model(policy: .ask)
        model.receiveLinkRequest(request()) { _ in }
        let link = try #require(model.chipQuestion)
        ask(model)
        resolve(model, open: false)
        model.openRequestQuestion()
        let question = try #require(model.chipQuestion)
        model.dismissChipQuestion(link)
        #expect(model.chipQuestion == question)
    }

    @Test func closingTheTabWhileAskingDeclines() async {
        let model = model(policy: .ask)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        model.cancelLinkOffer()
        await model.linkOfferTask?.value
        #expect(answers == [.declined])
        #expect(model.pendingLinkOffer == nil)
    }

    @Test func policyIsReadForTheTabsServerPin() {
        RemoteHostRequestPolicyStore.setPolicy(.never, kind: .openLink, pin: "other", defaults: testDefaults.defaults)
        let model = model(pin: "aa", policy: .ask)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        #expect(answers.isEmpty)
        #expect(model.pendingLinkOffer != nil)
    }

    @Test func askTimeoutStaysUnderBelfrysTenSecondWait() {
        // Belfry answers noAnswer after 10 s; see linkAskTimeout.
        #expect(RemoteTabModel.linkAskTimeout < .seconds(10))
    }
}
