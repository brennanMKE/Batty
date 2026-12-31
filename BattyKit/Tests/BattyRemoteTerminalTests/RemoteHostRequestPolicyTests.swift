// RemoteHostRequestPolicyTests.swift

@testable import BattyKit
import Foundation
import Testing

struct RemoteHostRequestPolicyTests {
    @Test func defaultsToOpen() {
        let d = TestDefaults()
        #expect(RemoteHostRequestPolicy.default == .open)
        #expect(RemoteHostRequestPolicyStore.policy(.openLink, pin: "aa", defaults: d.defaults) == .open)
    }

    @Test func storesPerPin() {
        let d = TestDefaults()
        RemoteHostRequestPolicyStore.setPolicy(.ask, kind: .openLink, pin: "aa", defaults: d.defaults)
        RemoteHostRequestPolicyStore.setPolicy(.never, kind: .openLink, pin: "bb", defaults: d.defaults)
        #expect(RemoteHostRequestPolicyStore.policy(.openLink, pin: "aa", defaults: d.defaults) == .ask)
        #expect(RemoteHostRequestPolicyStore.policy(.openLink, pin: "bb", defaults: d.defaults) == .never)
    }

    @Test func unknownStoredValueReadsAsDefault() {
        let d = TestDefaults()
        d.defaults.set(["aa": ["openLink": "sometimes"]], forKey: RemoteHostRequestPolicyStore.key)
        #expect(RemoteHostRequestPolicyStore.policy(.openLink, pin: "aa", defaults: d.defaults) == .default)
    }

    @Test func removeAllForgetsOnlyThatPin() {
        let d = TestDefaults()
        RemoteHostRequestPolicyStore.setPolicy(.never, kind: .openLink, pin: "aa", defaults: d.defaults)
        RemoteHostRequestPolicyStore.setPolicy(.ask, kind: .openLink, pin: "bb", defaults: d.defaults)
        RemoteHostRequestPolicyStore.removeAll(pin: "aa", defaults: d.defaults)
        #expect(RemoteHostRequestPolicyStore.policy(.openLink, pin: "aa", defaults: d.defaults) == .default)
        #expect(RemoteHostRequestPolicyStore.policy(.openLink, pin: "bb", defaults: d.defaults) == .ask)
    }
}
