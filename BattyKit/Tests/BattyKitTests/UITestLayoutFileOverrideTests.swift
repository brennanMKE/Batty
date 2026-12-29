// UITestLayoutFileOverrideTests.swift

import Testing
@testable import BattyKit

@MainActor
struct UITestLayoutFileOverrideTests {
    private let path = "/tmp/batty-ui-test-layout/terminal-layout.json"

    @Test func honoredWithTheScriptVariable() {
        let env = [UITestDriver.scriptEnvVar: "[]", UITestDriver.layoutFileEnvVar: path]
        #expect(UITestDriver.layoutFileOverride(environment: env)?.path == path)
    }

    @Test func ignoredWithoutTheScriptVariable() {
        #expect(UITestDriver.layoutFileOverride(environment: [UITestDriver.layoutFileEnvVar: path]) == nil)
    }

    @Test func theTypeAheadTraceNeedsTheTestModeAndAnAbsolutePath() {
        let key = UITestDriver.typeAheadTraceEnvVar
        #expect(UITestDriver.typeAheadTraceFile(environment: ["BATTY_UI_TEST_MODE": "1", key: path])?.path == path)
        #expect(UITestDriver.typeAheadTraceFile(environment: [key: path]) == nil)
        #expect(UITestDriver.typeAheadTraceFile(environment: ["BATTY_UI_TEST_MODE": "1", key: "trace.log"]) == nil)
        #expect(!UITestDriver.tracesTypeAhead)
    }

    @Test func ignoredWhenAbsentOrRelative() {
        #expect(UITestDriver.layoutFileOverride(environment: [UITestDriver.scriptEnvVar: "[]"]) == nil)
        let relative = [UITestDriver.scriptEnvVar: "[]", UITestDriver.layoutFileEnvVar: "terminal-layout.json"]
        #expect(UITestDriver.layoutFileOverride(environment: relative) == nil)
    }
}
