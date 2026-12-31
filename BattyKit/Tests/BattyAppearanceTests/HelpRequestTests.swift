// HelpRequestTests.swift

import Testing
import BattyXPCCore
@testable import BattyKit

@MainActor
struct HelpRequestTests {
    private let sections = HelpCatalog.sections(flags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true))

    @Test func initialSelectionUsesTheRequestedSectionWhenListed() {
        #expect(HelpRequest.initialSelection(sections: sections, requested: "14-remote-terminals") == "14-remote-terminals")
    }

    @Test func initialSelectionFallsBackToTheFirstSection() {
        #expect(HelpRequest.initialSelection(sections: sections, requested: nil) == "01-overview")
        #expect(HelpRequest.initialSelection(sections: sections, requested: "99-unknown") == "01-overview")
        let prod = HelpCatalog.sections(flags: FeatureFlags(sharedProjectImages: false))
        #expect(HelpRequest.initialSelection(sections: prod, requested: "14-remote-terminals") == "01-overview")
    }

    @Test func openBumpsTheSerialAndClearForgetsTheSection() {
        let request = HelpRequest()
        #expect(request.serial == 0)
        request.open("14-remote-terminals")
        #expect(request.sectionID == "14-remote-terminals")
        #expect(request.serial == 1)
        request.open("14-remote-terminals")
        #expect(request.serial == 2)
        request.clear()
        #expect(request.sectionID == nil)
        #expect(request.serial == 2)
    }
}
