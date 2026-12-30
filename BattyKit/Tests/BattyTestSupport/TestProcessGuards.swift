// TestProcessGuards.swift

import AppKit
import BattyTestBootstrap
import Darwin
import Foundation

/// Whether `BattyTestBootstrap` protects this test process. Every test target has a test that expects no
/// problem, so a new target can't run its tests on the clipboard, the programs or the files of whoever
/// is using this Mac.
package enum TestProcessGuards {
    package static func problems() -> [String] {
        var problems: [String] = []
        for name in ["batty_program_refusal", "batty_general_pasteboard_used"] where dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) == nil {
            problems.append("\(name) isn't in the test process")
        }
        GeneralPasteboardGuard.expectingUse {
            let name = NSPasteboard.general.name.rawValue
            if !name.hasPrefix("batty-test-") { problems.append("the general pasteboard is the user's: \(name)") }
        }
        if NSTemporaryDirectory() != BattyTestFolder() + "/" {
            problems.append("NSTemporaryDirectory() isn't the test process's own folder: \(NSTemporaryDirectory())")
        }
        if let problem = BattyContactsGuardProblem() { problems.append(String(cString: problem)) }
        return problems
    }
}
