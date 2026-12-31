// RemoteServerHomesFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Foundation

enum RemoteServerHomesFixtures {
    static func answer(home: String) throws -> JSONValue {
        try JSONValue(encoding: FileStat(resolved: home, exists: true, kind: .directory, readable: true, home: home))
    }
}
