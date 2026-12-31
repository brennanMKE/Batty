// BattyProjectRunTestsGuardTests.swift

@testable import BattyKitTestSupport
import Testing

/// See `KitTestProcessGuards`.
@Suite struct BattyProjectRunTestsGuardTests {
    @Test func theTestProcessIsGuarded() {
        #expect(KitTestProcessGuards.problems() == [])
    }
}
