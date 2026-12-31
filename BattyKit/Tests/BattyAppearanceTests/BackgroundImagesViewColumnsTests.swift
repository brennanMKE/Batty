// BackgroundImagesViewColumnsTests.swift

import Testing
@testable import BattyKit

struct BackgroundImagesViewColumnsTests {
    @Test func zeroWidthGivesOneColumn() {
        #expect(BackgroundImagesView.columns(forWidth: 0) == 1)
    }

    @Test func narrowWidthGivesOneColumn() {
        #expect(BackgroundImagesView.columns(forWidth: 300) == 1)
    }

    @Test func widthForThreeCellsGivesThreeColumns() {
        #expect(BackgroundImagesView.columns(forWidth: 16 + 3 * 186) == 3)
        #expect(BackgroundImagesView.columns(forWidth: 16 + 4 * 186 - 1) == 3)
    }

    @Test func wideWidthGivesManyColumns() {
        #expect(BackgroundImagesView.columns(forWidth: 2000) == 10)
    }
}
