// TabRuntimeSpawnBaselineTests.swift

import Testing
@testable import BattyKit
@testable import BattySystemSupport

@MainActor
struct TabRuntimeSpawnBaselineTests {
    @Test func aTabsSpawnBaselineIsTakenWhenTheTabIsCreated() {
        let before = ShellSpawnBaseline.now()
        let tab = TabRuntime()
        let after = ShellSpawnBaseline.now()
        let taken = (tab.spawnBaseline.seconds, tab.spawnBaseline.microseconds)
        #expect((before.seconds, before.microseconds) <= taken)
        #expect(taken <= (after.seconds, after.microseconds))
    }
}
