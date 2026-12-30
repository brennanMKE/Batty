// BattyGatewayTestsGuardTests.swift

import BattyTestSupport
import Testing

/// See `TestProcessGuards`.
@Suite struct BattyGatewayTestsGuardTests {
    @Test func theTestProcessIsGuarded() {
        #expect(TestProcessGuards.problems() == [])
    }
}
