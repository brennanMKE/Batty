// CloseTargetResolutionTests.swift

import Foundation
import Testing
@testable import BattyKit

struct CloseTargetResolutionTests {
    private let own = UUID()

    private func resolve(flag: String?, isSelf: Bool, key: BattyContextEnvironmentKey = .paneID, env: [String: String]) -> Result<UUID, BattyTargetResolver.CloseTargetError> {
        BattyTargetResolver.resolveCloseTarget(flag: flag, isSelf: isSelf, environmentKey: key, environment: env)
    }

    @Test func explicitFlagWinsAndIgnoresEnvironment() {
        let target = UUID()
        #expect(resolve(flag: target.uuidString, isSelf: false, env: ["BATTY_PANE_ID": own.uuidString]) == .success(target))
    }

    @Test func explicitFlagEqualToOwnPaneIDIsAccepted() {
        #expect(resolve(flag: own.uuidString, isSelf: false, env: ["BATTY_PANE_ID": own.uuidString]) == .success(own))
    }

    @Test func selfReadsPaneIDFromEnvironment() {
        #expect(resolve(flag: nil, isSelf: true, env: ["BATTY_PANE_ID": own.uuidString, "BATTY_SESSION_ID": UUID().uuidString]) == .success(own))
    }

    @Test func selfReadsSessionIDFromEnvironment() {
        #expect(resolve(flag: nil, isSelf: true, key: .sessionID, env: ["BATTY_PANE_ID": UUID().uuidString, "BATTY_SESSION_ID": own.uuidString]) == .success(own))
    }

    @Test func selfReadsTabIDFromEnvironment() {
        #expect(resolve(flag: nil, isSelf: true, key: .tabID, env: ["BATTY_TAB_ID": own.uuidString]) == .success(own))
    }

    @Test func selfWithoutEnvironmentIsSelfOutsideBatty() {
        #expect(resolve(flag: nil, isSelf: true, env: [:]) == .failure(.selfOutsideBatty))
    }

    @Test func selfWithMalformedEnvironmentIsSelfOutsideBatty() {
        #expect(resolve(flag: nil, isSelf: true, env: ["BATTY_PANE_ID": "not-a-uuid"]) == .failure(.selfOutsideBatty))
    }

    @Test func malformedFlagIsReported() {
        #expect(resolve(flag: "nope", isSelf: false, env: [:]) == .failure(.malformedFlag("nope")))
    }

    @Test func neitherFlagNorSelfIsMissingTarget() {
        #expect(resolve(flag: nil, isSelf: false, env: ["BATTY_PANE_ID": own.uuidString]) == .failure(.missingTarget))
    }

    @Test func flagAndSelfIsRejected() {
        #expect(resolve(flag: own.uuidString, isSelf: true, env: ["BATTY_PANE_ID": own.uuidString]) == .failure(.flagAndSelf))
    }
}
