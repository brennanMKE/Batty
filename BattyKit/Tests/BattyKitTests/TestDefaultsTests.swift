// TestDefaultsTests.swift

import Foundation
import Testing

struct TestDefaultsTests {
    @Test func deinitRemovesThePlist() {
        var testDefaults: TestDefaults? = TestDefaults()
        let plist = testDefaults!.suiteName + ".plist"
        testDefaults!.defaults.set(1, forKey: "k")
        testDefaults!.defaults.synchronize()
        testDefaults = nil
        #expect(!FileManager.default.fileExists(atPath: plist))
    }

    @Test func tearDownIsIdempotent() {
        let testDefaults = TestDefaults()
        testDefaults.defaults.set(1, forKey: "k")
        testDefaults.tearDown()
        testDefaults.tearDown()
        #expect(!FileManager.default.fileExists(atPath: testDefaults.suiteName + ".plist"))
    }
}
