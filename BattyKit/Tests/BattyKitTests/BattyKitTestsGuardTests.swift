// BattyKitTestsGuardTests.swift

@testable import BattyKitTestSupport
import Testing

/// See `KitTestProcessGuards`.
@Suite struct BattyKitTestsGuardTests {
    @Test func theTestProcessIsGuarded() {
        #expect(KitTestProcessGuards.problems() == [])
    }
}
