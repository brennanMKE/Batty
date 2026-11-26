// CloseTargetResolutionTests.swift

import BattyXPCCore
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

private enum CloseForeignFixture {
    static let session = "11111111-1111-1111-1111-111111111111"
    static let tab = "22222222-2222-2222-2222-222222222222"
    static let pane = "33333333-3333-3333-3333-333333333333"
    static func env(bundleID: String?) -> [String: String] {
        var env = [
            BattyContextEnvironmentKey.sessionID.rawValue: session,
            BattyContextEnvironmentKey.tabID.rawValue: tab,
            BattyContextEnvironmentKey.paneID.rawValue: pane,
        ]
        if let bundleID { env[BattyContextEnvironment.bundleIDKey] = bundleID }
        return env
    }
}

extension CloseTargetResolutionTests {
    @Test func selfInAForeignPaneIsSelfOutsideBatty() {
        let env = CloseForeignFixture.env(bundleID: ServiceNames.Variant.beta.appBundleIdentifier)
        let result = BattyTargetResolver.resolveCloseTarget(flag: nil, isSelf: true, environmentKey: .paneID, environment: env, own: .prod)
        #expect(result == .failure(.selfOutsideBatty))
    }
}
