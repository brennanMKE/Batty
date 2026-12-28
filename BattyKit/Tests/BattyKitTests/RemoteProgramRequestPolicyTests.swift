// RemoteProgramRequestPolicyTests.swift

import BattyChannelCore
@testable import BattyKit
import Foundation
import Testing

struct RemoteProgramRequestPolicyTests {
    private typealias Store = RemoteHostRequestPolicyStore

    @Test func defaultsToAllow() {
        let d = TestDefaults()
        #expect(RemoteProgramRequestPolicy.default == .allow)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .allow)
    }

    @Test func allowPerformsEditsAndAsksForShowAndChange() {
        #expect(RemoteProgramRequestPolicy.allow.decision(for: .tell) == .answer)
        #expect(RemoteProgramRequestPolicy.allow.decision(for: .edit) == .perform)
        #expect(RemoteProgramRequestPolicy.allow.decision(for: .show) == .ask)
        #expect(RemoteProgramRequestPolicy.allow.decision(for: .change) == .ask)
    }

    @Test func neverRefusesEveryClass() {
        #expect(RemoteProgramRequestPolicy.never.decision(for: .tell) == .refuse)
        #expect(RemoteProgramRequestPolicy.never.decision(for: .edit) == .refuse)
        #expect(RemoteProgramRequestPolicy.never.decision(for: .show) == .refuse)
        #expect(RemoteProgramRequestPolicy.never.decision(for: .change) == .refuse)
    }

    @Test func noValueLetsAShowOrChangeVerbThroughWithoutAsking() {
        for policy in RemoteProgramRequestPolicy.allCases {
            for kind in [ChannelVerb.Kind.show, .change] {
                #expect(![.answer, .perform].contains(policy.decision(for: kind)), "\(policy) \(kind)")
            }
        }
    }

    /// Before 1.6.11 the choice was Ask First. The other versions on this Mac read the same value.
    @Test func theOldStoredValueIsAllow() {
        let d = TestDefaults()
        d.defaults.set(["aa": ["programRequests": "ask"], "bb": ["programRequests": "never"]], forKey: Store.key)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .allow)
        #expect(Store.programPolicy(pin: "bb", defaults: d.defaults) == .never)
        Store.setProgramPolicy(.allow, pin: "bb", defaults: d.defaults)
        #expect((d.defaults.dictionary(forKey: Store.key) as? [String: [String: String]])?["bb"] == ["programRequests": "ask"])
    }

    @Test func storesPerPin() {
        let d = TestDefaults()
        Store.setProgramPolicy(.never, pin: "aa", defaults: d.defaults)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .never)
        #expect(Store.programPolicy(pin: "bb", defaults: d.defaults) == .allow)
        Store.setProgramPolicy(.allow, pin: "aa", defaults: d.defaults)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .allow)
    }

    @Test func unknownStoredValueReadsAsAllow() {
        let d = TestDefaults()
        Store.setProgramPolicy(.never, pin: "aa", defaults: d.defaults)
        d.defaults.set(["aa": ["programRequests": "sometimes"]], forKey: Store.key)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .allow)
        d.defaults.set(["aa": ["programRequests": "never"]], forKey: Store.key)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .never)
    }

    @Test(arguments: [RemoteHostRequestPolicy.open, .never])
    func aServerWithOnlyALinksPolicyReadsAsAllow(links: RemoteHostRequestPolicy) {
        let d = TestDefaults()
        Store.setPolicy(links, kind: .openLink, pin: "aa", defaults: d.defaults)
        #expect(Store.programPolicy(pin: "aa", defaults: d.defaults) == .allow)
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
