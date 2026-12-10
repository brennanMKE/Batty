// HelpRequest.swift

import Foundation
import Observation

/// Which Help page the next open of the Help window shows. Written only from
/// button actions (event origin), read by `HelpView` at init and in an
/// `onChange` of `serial`, so an already open window moves to the page too.
@MainActor @Observable
final class HelpRequest {
    static let shared = HelpRequest()

    private(set) var sectionID: String?
    private(set) var serial = 0

    func open(_ id: String) {
        sectionID = id
        serial += 1
    }

    /// Opening Help without a page starts at the first page again, instead of
    /// the page an earlier Learn More asked for.
    func clear() {
        if sectionID != nil { sectionID = nil }
    }

    static func initialSelection(sections: [HelpSection], requested: String?) -> HelpSection.ID {
        if let requested, sections.contains(where: { $0.id == requested }) {
            return requested
        }
        return sections.first!.id
    }
}
