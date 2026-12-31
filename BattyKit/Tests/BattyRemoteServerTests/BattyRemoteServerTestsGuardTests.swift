// BattyRemoteServerTestsGuardTests.swift

@testable import BattyKitTestSupport
import Testing

/// See `KitTestProcessGuards`.
@Suite struct BattyRemoteServerTestsGuardTests {
    @Test func theTestProcessIsGuarded() {
        #expect(KitTestProcessGuards.problems() == [])
    }
}
