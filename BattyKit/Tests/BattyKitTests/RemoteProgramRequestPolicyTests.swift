// RemoteProgramRequestPolicyTests.swift

import BattyChannelCore
@testable import BattyKit
import Foundation
import Testing

struct RemoteProgramRequestPolicyTests {
    private typealias Store = RemoteHostRequestPolicyStore

    @Test func defaultsToAskFirst() {
        let d = TestDefaults()
        #expect(RemoteProgramRequestPolicy.default == .ask)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .ask)
    }

    @Test func askAnswersTellAndAsksForShowAndChange() {
        #expect(RemoteProgramRequestPolicy.ask.decision(for: .tell) == .answer)
        #expect(RemoteProgramRequestPolicy.ask.decision(for: .show) == .ask)
        #expect(RemoteProgramRequestPolicy.ask.decision(for: .change) == .ask)
    }

    @Test func neverRefusesEveryClass() {
        #expect(RemoteProgramRequestPolicy.never.decision(for: .tell) == .refuse)
        #expect(RemoteProgramRequestPolicy.never.decision(for: .show) == .refuse)
        #expect(RemoteProgramRequestPolicy.never.decision(for: .change) == .refuse)
    }

    @Test func noValueLetsAShowOrChangeVerbThroughWithoutAsking() {
        for policy in RemoteProgramRequestPolicy.allCases {
            for verb in ChannelVerb.allCases where verb.kind != .tell {
                #expect(policy.decision(for: verb.kind) != .answer, "\(policy) \(verb)")
            }
            #expect(policy.decision(for: .show) != .answer)
            #expect(policy.decision(for: .change) != .answer)
        }
    }

    @Test func storesPerPin() {
        let d = TestDefaults()
        Store.setProgramPolicy(.never, pin: "aa", defaults: d.defaults)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .never)
        #expect(Store.programPolicy(pin: "bb", defaults: d.defaults) == .ask)
        Store.setProgramPolicy(.ask, pin: "aa", defaults: d.defaults)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .ask)
    }

    @Test func unknownStoredValueReadsAsAskFirst() {
        let d = TestDefaults()
        Store.setProgramPolicy(.never, pin: "aa", defaults: d.defaults)
        d.defaults.set(["aa": ["programRequests": "sometimes"]], forKey: Store.key)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .ask)
        d.defaults.set(["aa": ["programRequests": "never"]], forKey: Store.key)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .never)
    }

    @Test(arguments: [RemoteHostRequestPolicy.open, .never])
    func aServerWithOnlyALinksPolicyReadsAsAskFirst(links: RemoteHostRequestPolicy) {
        let d = TestDefaults()
        Store.setPolicy(links, kind: .openLink, pin: "aa", defaults: d.defaults)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .ask)
    }

    @Test(arguments: [true, false])
    func settingOnePolicyKeepsTheOther(linksFirst: Bool) {
        let d = TestDefaults()
        if linksFirst { Store.setPolicy(.never, kind: .openLink, pin: "aa", defaults: d.defaults) }
        Store.setProgramPolicy(.never, pin: "aa", defaults: d.defaults)
        if !linksFirst { Store.setPolicy(.never, kind: .openLink, pin: "aa", defaults: d.defaults) }
        #expect(Store.policy(.openLink, pin: "aa", defaults: d.defaults) == .never)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .never)
    }

    @Test func readingWritesNothing() {
        let d = TestDefaults()
        _ = Store.programPolicy(pin: "aa", defaults: d.defaults)
        #expect(d.defaults.object(forKey: Store.key) == nil)
    }
}
