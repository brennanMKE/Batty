// BattyRemoteTerminalTestsGuardTests.swift

@testable import BattyKitTestSupport
import Testing

/// See `KitTestProcessGuards`.
@Suite struct BattyRemoteTerminalTestsGuardTests {
    @Test func theTestProcessIsGuarded() {
        #expect(KitTestProcessGuards.problems() == [])
    }
}
