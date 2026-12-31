// HostClientFixtures.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
import Darwin
import Foundation
import HostProtocol

nonisolated struct FailingOpener: HostChannelOpening {
    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        completion(nil, "no helper")
    }
}
