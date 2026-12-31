// BattyHostTerminalTestsGuardTests.swift

import BattyTestSupport
import Testing

/// See `TestProcessGuards`.
@Suite struct BattyHostTerminalTestsGuardTests {
    @Test func theTestProcessIsGuarded() {
        #expect(TestProcessGuards.problems() == [])
    }
}
