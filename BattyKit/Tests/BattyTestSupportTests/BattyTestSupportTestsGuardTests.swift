// BattyTestSupportTestsGuardTests.swift

import BattyTestSupport
import Testing

/// See `TestProcessGuards`.
@Suite struct BattyTestSupportTestsGuardTests {
    @Test func theTestProcessIsGuarded() {
        #expect(TestProcessGuards.problems() == [])
    }
}
