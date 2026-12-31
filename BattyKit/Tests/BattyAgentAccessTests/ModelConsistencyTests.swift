// ModelConsistencyTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
struct ModelConsistencyTests {
    /// Each seed is a fixed run of operations. Every problem is reported once
    /// per seed, with the step it first showed at and the operations before it.
    @Test(arguments: [115, 126, 130, 136] as [UInt64])
    func randomOperationsKeepTheModelConsistent(seed: UInt64) {
        let rig = Rig(seed: seed)
        defer { rig.done() }
        var reported: Set<String> = []
        for step in 0..<45 {
            rig.step()
            rig.check()
            for problem in rig.problems where reported.insert(problem).inserted {
                Issue.record("\(problem)  <=  seed \(seed) step \(step): \(rig.log.suffix(8).joined(separator: " | "))")
            }
            rig.problems = []
        }
    }
}
