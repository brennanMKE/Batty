// BattyContextEnvironmentTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

struct BattyContextEnvironmentTests {

    @Test func lookupReturnsAbsentWhenKeyMissing() {
        let result = BattyContextEnvironment.lookup(.sessionID, in: [:])
        #expect(result == .absent)
    }

    @Test func lookupReturnsAbsentWhenValueIsEmptyString() {
        let result = BattyContextEnvironment.lookup(.sessionID, in: ["BATTY_SESSION_ID": ""])
        #expect(result == .absent)
    }

    @Test func lookupReturnsMalformedForNonUUIDValue() {
        let result = BattyContextEnvironment.lookup(.paneID, in: ["BATTY_PANE_ID": "not-a-uuid"])
        #expect(result == .malformed("not-a-uuid"))
    }

    @Test func lookupReturnsValueForWellFormedUUID() {
        let uuid = UUID()
        let result = BattyContextEnvironment.lookup(.tabID, in: ["BATTY_TAB_ID": uuid.uuidString])
        #expect(result == .value(uuid))
    }

    @Test func lookupIgnoresOtherKeysInEnvironment() {
        let uuid = UUID()
        let env = ["BATTY_PANE_ID": uuid.uuidString, "BATTY_SESSION_ID": "garbage", "PATH": "/usr/bin"]
        #expect(BattyContextEnvironment.lookup(.paneID, in: env) == .value(uuid))
        #expect(BattyContextEnvironment.lookup(.sessionID, in: env) == .malformed("garbage"))
        #expect(BattyContextEnvironment.lookup(.tabID, in: env) == .absent)
    }
}

private enum EnvForeignFixture {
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

extension BattyContextEnvironmentTests {
    @Test func ownershipIsUnmarkedWithoutTheMarker() {
        #expect(BattyContextEnvironment.ownership(in: EnvForeignFixture.env(bundleID: nil), own: .beta) == .unmarked)
        #expect(BattyContextEnvironment.ownership(in: EnvForeignFixture.env(bundleID: ""), own: .beta) == .unmarked)
    }

    @Test(arguments: [ServiceNames.Variant.prod, .beta])
    func ownershipIsOwnWhenTheMarkerMatches(variant: ServiceNames.Variant) {
        let env = EnvForeignFixture.env(bundleID: variant.appBundleIdentifier)
        #expect(BattyContextEnvironment.ownership(in: env, own: variant) == .own)
    }

    @Test(arguments: [(ServiceNames.Variant.prod, ServiceNames.Variant.beta), (.beta, .prod)])
    func ownershipIsOtherForTheOtherVariant(marker: ServiceNames.Variant, own: ServiceNames.Variant) {
        let env = EnvForeignFixture.env(bundleID: marker.appBundleIdentifier)
        #expect(BattyContextEnvironment.ownership(in: env, own: own) == .other(bundleID: marker.appBundleIdentifier))
    }

    @Test func ownershipIsOtherForAnUnknownBundleID() {
        let env = EnvForeignFixture.env(bundleID: "com.example.Other")
        #expect(BattyContextEnvironment.ownership(in: env, own: .prod) == .other(bundleID: "com.example.Other"))
    }

    @Test(arguments: [(ServiceNames.Variant.prod, ServiceNames.Variant.beta), (.beta, .prod)])
    func lookupIgnoresIDsFromTheOtherApp(marker: ServiceNames.Variant, own: ServiceNames.Variant) {
        let env = EnvForeignFixture.env(bundleID: marker.appBundleIdentifier)
        for key in BattyContextEnvironmentKey.allCases {
            #expect(BattyContextEnvironment.lookup(key, in: env, own: own) == .absent)
        }
    }

    @Test func lookupKeepsIDsWhenUnmarked() {
        let env = EnvForeignFixture.env(bundleID: nil)
        #expect(BattyContextEnvironment.lookup(.paneID, in: env, own: .beta) == .value(UUID(uuidString: EnvForeignFixture.pane)!))
    }

    @Test func lookupKeepsIDsWhenTheMarkerIsOwn() {
        let env = EnvForeignFixture.env(bundleID: ServiceNames.Variant.beta.appBundleIdentifier)
        #expect(BattyContextEnvironment.lookup(.sessionID, in: env, own: .beta) == .value(UUID(uuidString: EnvForeignFixture.session)!))
    }

    @Test func bundleIDEntryOmitsNilAndEmpty() {
        #expect(BattyContextEnvironment.bundleIDEntry(nil) == nil)
        #expect(BattyContextEnvironment.bundleIDEntry("") == nil)
        #expect(BattyContextEnvironment.bundleIDEntry("co.sstools.Batty") == "BATTY_BUNDLE_ID=co.sstools.Batty")
    }
}
