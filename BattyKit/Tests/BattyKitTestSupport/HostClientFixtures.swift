// HostClientFixtures.swift

@testable import BattyKit
import Darwin
import Foundation
import HostProtocol

nonisolated struct FailingOpener: HostChannelOpening {
    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        completion(nil, "no helper")
    }
}
