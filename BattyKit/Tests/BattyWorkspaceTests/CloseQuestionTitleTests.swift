// CloseQuestionTitleTests.swift

@testable import BattyKit
import Foundation
import Testing

@MainActor
struct CloseQuestionTitleTests {
    /// As in menus: each main word is large, with and without a name in the title.
    @Test func titlesUseOneCapitalization() {
        let kinds: [PendingCloseRequest.Kind] = [
            .singleTab(tabID: UUID()), .remoteTab(tabID: UUID()), .otherTabs(paneID: UUID(), keepingTabID: UUID()),
            .session(sessionID: UUID()), .detach(sessionID: UUID()),
        ]
        let groups: [PendingCloseRequest.Group?] = [nil, .init(tabIDs: [UUID()]), .init(tabIDs: [UUID(), UUID()])]
        var titles: Set<String> = []
        for kind in kinds {
            for group in groups {
                for subject in [nil, "Batty"] {
                    titles.insert(PendingCloseRequest(kind: kind, message: "", subject: subject, group: group).title)
                }
            }
        }
        #expect(titles == [
            "Close Tab?", "Close Other Tabs?", "Close 1 Tab?", "Close 2 Tabs?", "Close Session?", "Close “Batty”?", "Detach Project?",
        ])
    }
}
