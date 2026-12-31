// GhosttyRuntimeInitOrderTests.swift

import BattyKit
import Foundation
import GhosttyKit
import GhosttyTerminal
import Testing

@Suite(.enabled(
    if: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil,
    "the bundle-start hook runs only under xcodebuild"
))
struct GhosttyRuntimeInitOrderTests {
    @Test func runtimeInitRanOnceOnTheMainThreadBeforeAnyTest() throws {
        let record = try #require(GhosttyRuntimeBootstrap.record)
        #expect(record.onMainThread)
        #expect(!record.wasAlreadyInitialized)
        #expect(record.result == Int32(GHOSTTY_SUCCESS))
    }

    @Test func laterInitCallsReturnTheFirstRecord() throws {
        let record = try #require(GhosttyRuntimeBootstrap.record)
        #expect(GhosttyRuntimeBootstrap.initialize() == record)
        #expect(TerminalController.runtimeInitializationResult == record.result)
    }

    @Test func buildingATabRuntimeDoesNotReinitialize() throws {
        let record = try #require(GhosttyRuntimeBootstrap.record)
        _ = TabRuntime()
        #expect(GhosttyRuntimeBootstrap.record == record)
        #expect(TerminalController.runtimeInitializationResult == record.result)
    }
}
