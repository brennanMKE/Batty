// BattyHostTestsGuardTests.swift

import BattyTestSupport
import Testing

/// See `TestProcessGuards`.
@Suite struct BattyHostTestsGuardTests {
    @Test func theTestProcessIsGuarded() {
        #expect(TestProcessGuards.problems() == [])
    }
}
