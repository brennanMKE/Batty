// UserToolPathTests.swift

import Testing
@testable import BattyKit

@Suite struct UserToolPathTests {
    private let launchdPATH = "/usr/bin:/bin:/usr/sbin:/sbin"
    private let appended = "/opt/homebrew/bin:/usr/local/bin:/opt/local/bin"

    @Test func appendsTheStandardDirectoriesToALaunchdPATH() {
        #expect(UserToolPath.augmentedPATH(launchdPATH) == launchdPATH + ":" + appended)
    }

    @Test func keepsTheExistingOrderAndDoesNotDuplicateADirectoryAlreadyPresent() {
        let result = UserToolPath.augmentedPATH("/opt/homebrew/bin:/usr/bin:/bin")
        #expect(result == "/opt/homebrew/bin:/usr/bin:/bin:/usr/local/bin:/opt/local/bin")
    }

    @Test func fallsBackToTheDefaultPATHWhenTheBaseIsMissingOrEmpty() {
        #expect(UserToolPath.augmentedPATH(nil) == launchdPATH + ":" + appended)
        #expect(UserToolPath.augmentedPATH("") == launchdPATH + ":" + appended)
    }

    @Test func environmentReplacesOnlyPATH() {
        let result = UserToolPath.environment(base: ["PATH": "/usr/bin", "HOME": "/tmp/h", "LANG": "C"])
        #expect(result["HOME"] == "/tmp/h")
        #expect(result["LANG"] == "C")
        #expect(result["PATH"] == "/usr/bin:" + appended)
        #expect(result.count == 3)

        let noPath = UserToolPath.environment(base: ["HOME": "/tmp/h"])
        #expect(noPath["PATH"] == launchdPATH + ":" + appended)
    }
}
