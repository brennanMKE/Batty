// BattyCommandsTestsGuardTests.swift

import BattyTestSupport
import Testing

/// See `TestProcessGuards`.
@Suite struct BattyCommandsTestsGuardTests {
    @Test func theTestProcessIsGuarded() {
        #expect(TestProcessGuards.problems() == [])
    }
}
