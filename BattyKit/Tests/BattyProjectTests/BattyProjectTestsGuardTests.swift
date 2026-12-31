// BattyProjectTestsGuardTests.swift

@testable import BattyKitTestSupport
import Testing

/// See `KitTestProcessGuards`.
@Suite struct BattyProjectTestsGuardTests {
    @Test func theTestProcessIsGuarded() {
        #expect(KitTestProcessGuards.problems() == [])
    }
}
