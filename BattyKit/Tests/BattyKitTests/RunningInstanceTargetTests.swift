// RunningInstanceTargetTests.swift

import BattyXPCCore
import Testing

struct RunningInstanceTargetTests {

    private let applications = "/Applications/Batty Beta.app"
    private let betaBuild = "/Users/dev/Batty/beta-build/Products/Batty Beta.app"
    private let derived = "/Users/dev/DerivedData/Batty Beta.app"

    @Test func nothingRunningLaunchesTheResolvedBundle() {
        #expect(RunningInstanceTarget.decide(resolvedBundlePath: betaBuild, runningBundlePaths: []) == .launchResolved(bundlePath: betaBuild))
    }

    @Test func resolvedBundleAlreadyRunningIsUsed() {
        #expect(RunningInstanceTarget.decide(resolvedBundlePath: applications, runningBundlePaths: [applications]) == .useRunning(bundlePath: applications))
    }

    @Test func singleInstanceFromAnotherBundleIsUsedInsteadOfTheResolvedBundle() {
        #expect(RunningInstanceTarget.decide(resolvedBundlePath: betaBuild, runningBundlePaths: [applications]) == .useRunning(bundlePath: applications))
    }

    @Test func singleRunningInstanceIsUsedWhenResolutionFailed() {
        #expect(RunningInstanceTarget.decide(resolvedBundlePath: nil, runningBundlePaths: [applications]) == .useRunning(bundlePath: applications))
    }

    @Test func resolvedBundleAmongSeveralRunningIsUsed() {
        #expect(RunningInstanceTarget.decide(resolvedBundlePath: betaBuild, runningBundlePaths: [applications, betaBuild]) == .useRunning(bundlePath: betaBuild))
    }

    @Test func severalRunningWithoutTheResolvedBundleIsAmbiguous() {
        #expect(RunningInstanceTarget.decide(resolvedBundlePath: derived, runningBundlePaths: [applications, betaBuild])
            == .ambiguous(resolvedBundlePath: derived, runningBundlePaths: [applications, betaBuild]))
    }

    @Test func nothingRunningAndNoResolvedBundleIsAmbiguousWithNoRunningPaths() {
        #expect(RunningInstanceTarget.decide(resolvedBundlePath: nil, runningBundlePaths: []) == .ambiguous(resolvedBundlePath: nil, runningBundlePaths: []))
    }
}
