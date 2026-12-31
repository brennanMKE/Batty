// CaptureTextTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Every sentence a captured Session's reset folders can get (#1076).
@MainActor
struct CaptureTextTests {
    static let tab = "This Tab was working outside the root folder, so it is set to the root. Choose a folder inside the root to change it."

    @Test func aResetFolderSaysTheSameWhereverItWas() {
        #expect(CaptureText.resetTab == Self.tab)
        #expect(CaptureText.resetView == CaptureTextFixtures.view)
    }

    /// A program on a server may get to see them.
    @Test func noTextHasAFolder() {
        let texts = [CaptureText.resetTab, CaptureText.resetView] + [true, false].flatMap { [CaptureText.unansweredTab(keepsSaved: $0), CaptureText.unansweredView(keepsSaved: $0)] }
        #expect(!texts.contains { $0.contains("/") || $0.contains("~") })
    }
}
