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
        #expect(model.pendingLinkOffer == RemoteLinkOffer(id: "r1", url: URL(string: "https://example.com/a")!, serverName: "gordon"))
        #expect(answers.isEmpty)
        #expect(opener.opened.isEmpty)
    }

    @Test func askOpenAnswersOpenedOnce() {
        let model = model(policy: .ask)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        model.resolveLinkOffer(open: true)
        #expect(answers == [.opened])
        #expect(opener.opened.count == 1)
        #expect(model.pendingLinkOffer == nil)
    }

    @Test func askDontOpenAnswersDeclined() {
        let model = model(policy: .ask)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        model.resolveLinkOffer(open: false)
        #expect(answers == [.declined])
        #expect(opener.opened.isEmpty)
    }

    @Test func askSecondRequestWhileAskingIsDeclined() {
        let model = model(policy: .ask)
        var answers: [String: RemoteLinkAnswer] = [:]
        model.receiveLinkRequest(request("r1")) { answers["r1"] = $0 }
        model.receiveLinkRequest(request("r2")) { answers["r2"] = $0 }
        #expect(answers == ["r2": .declined])
        #expect(model.pendingLinkOffer?.id == "r1")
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

    @Test func resolvingTwiceAnswersOnce() {
        let model = model(policy: .ask)
        var answers: [RemoteLinkAnswer] = []
        model.receiveLinkRequest(request()) { answers.append($0) }
        model.resolveLinkOffer(open: false)
        model.resolveLinkOffer(open: true)
        #expect(answers == [.declined])
        #expect(opener.opened.isEmpty)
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
