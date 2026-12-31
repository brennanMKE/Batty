// BellTextTests.swift

import Foundation
import Testing
@testable import BattyKit

nonisolated struct BellTextTests {

    private func banner(
        paneIndex: Int = 1, paneCount: Int = 1, tabLabel: String = "✳ Claude Code",
        message: String?, source: BellSource = .osc, program: String? = nil
    ) -> BellBannerText {
        BellText.banner(sessionTitle: "Work", paneIndex: paneIndex, paneCount: paneCount, tabLabel: tabLabel,
                        message: message, source: source, foregroundProgram: program)
    }

    @Test func cleanTabLabelStripsClaudeStatusGlyphs() {
        #expect(BellText.cleanTabLabel("✳ Claude Code") == "Claude Code")
        #expect(BellText.cleanTabLabel("◐ build") == "build")
        #expect(BellText.cleanTabLabel("✻ x") == "x")
    }

    @Test func cleanTabLabelStripsBrailleSpinner() {
        #expect(BellText.cleanTabLabel("⠋ npm test") == "npm test")
    }

    @Test func cleanTabLabelKeepsOrdinaryLabels() {
        for label in ["zsh", "~", "vim - file.txt", "🦀 cargo"] {
            #expect(BellText.cleanTabLabel(label) == label)
        }
    }

    @Test func cleanTabLabelKeepsLeadingEmojiPresentationCharacters() {
        for label in ["✨ sparkle", "◾ box"] {
            #expect(BellText.cleanTabLabel(label) == label)
        }
    }

    @Test func cleanTabLabelFallsBackToRawWhenOnlyGlyphs() {
        #expect(BellText.cleanTabLabel("✳ ") == "✳ ")
        #expect(BellText.cleanTabLabel("◐") == "◐")
    }

    @Test func agentPrefixDroppedWhenBodyNamesTheAgent() {
        #expect(BellText.stripAgentPrefix("Claude Code: Claude is waiting for your input") == "Claude is waiting for your input")
        #expect(BellText.stripAgentPrefix("Claude Code: Claude needs your permission") == "Claude needs your permission")
    }

    @Test func agentPrefixKeptOtherwise() {
        for text in ["CI: passed", "Build: 3 errors", "Claude Code: Waiting", "Claude Code: Claudette is here", "a: b: c"] {
            #expect(BellText.stripAgentPrefix(text) == text)
        }
    }

    @Test func markdownMarkersStripped() {
        #expect(BellText.stripMarkdown("**bold** and `code`") == "bold and code")
        #expect(BellText.stripMarkdown("__x__ done") == "x done")
        #expect(BellText.stripMarkdown("my__init__file") == "my__init__file")
        #expect(BellText.stripMarkdown("`__init__`") == "__init__")
    }

    @Test func cleanMessageFallsBackToRawWhenEmpty() {
        #expect(BellText.cleanMessage("``") == "``")
    }

    @Test func splitNotifyFirstNewline() {
        #expect(BellText.splitNotify("T\nB") == ("T", "B"))
        #expect(BellText.splitNotify("T\n") == ("T", nil))
        #expect(BellText.splitNotify("T") == ("T", nil))
        #expect(BellText.splitNotify("T\nB\nC") == ("T", "B\nC"))
    }

    @Test func feedRowTextJoinsNotifyTitleAndBody() {
        #expect(BellText.feedRowText(message: "T\nB", summary: nil, source: .cli) == "T — B")
        #expect(BellText.feedRowText(message: "T", summary: nil, source: .cli) == "T")
        #expect(BellText.feedRowText(message: "CI\nall green", summary: nil, source: .osc) == "CI\nall green")
    }

    @Test func feedRowTextPrefersCleanedSummary() {
        #expect(BellText.feedRowText(message: "raw", summary: "**Tests** passed", source: .osc) == "Tests passed")
    }

    @Test func feedRowTextNilForEmptyMessage() {
        #expect(BellText.feedRowText(message: nil, summary: nil, source: .bell) == nil)
        #expect(BellText.feedRowText(message: "", summary: nil, source: .osc) == nil)
    }

    @Test func bannerOnePaneOmitsPaneIndex() {
        #expect(banner(message: "Claude Code: Claude is waiting for your input") == BellBannerText(
            title: "Work", subtitle: "Claude Code", body: "Claude is waiting for your input"))
    }

    @Test func bannerMultiPaneIncludesPaneIndex() {
        #expect(banner(paneIndex: 2, paneCount: 3, message: "hi").subtitle == "Pane 2 › Claude Code")
    }

    @Test func bannerHasNoBattyPrefix() {
        #expect(!banner(message: "hi").title.hasPrefix("Batty"))
    }

    @Test func bannerUsesRawLabelWhenStrippingLeavesNothing() {
        #expect(banner(tabLabel: "✳", message: "hi").subtitle == "✳")
    }

    @Test func bannerNotifyWithBodyMovesLocationToTitle() {
        let result = banner(tabLabel: "zsh", message: "T\nB", source: .cli)
        #expect(result == BellBannerText(title: "Work › zsh", subtitle: "T", body: "B"))
        #expect(!result.body.contains("\n"))
    }

    @Test func bannerNotifyWithoutBodyUsesTitleAsBody() {
        #expect(banner(tabLabel: "zsh", message: "T", source: .cli) == BellBannerText(title: "Work", subtitle: "zsh", body: "T"))
    }

    @Test func bannerPlainBellNamesTheProgram() {
        #expect(banner(message: nil, source: .bell, program: "vim").body == "Bell from vim")
    }

    @Test func bannerPlainBellWithoutProgramSaysBell() {
        #expect(banner(message: nil, source: .bell, program: nil).body == "Bell")
        #expect(banner(message: nil, source: .bell, program: "").body == "Bell")
    }

    // MARK: - Long texts

    @Test(arguments: [("_ __a ", 4_000, "_ __a _ __a"), ("- **a ", 4_000, "- a - a"), ("x ", 100_000, "x x x")])
    func aVeryLongTextIsCutAndKeepsItsStart(unit: String, count: Int, start: String) {
        let shown = BellText.cleanMessage(String(repeating: unit, count: count))
        #expect(shown.count <= BellText.displayLimit + 1)
        #expect(shown.count > BellText.displayLimit / 2)
        #expect(shown.hasPrefix(start))
        #expect(shown.hasSuffix("…"))
    }

    @Test func aTextAtTheLimitIsNotCut() {
        let text = String(repeating: "a", count: BellText.displayLimit)
        #expect(BellText.cleanMessage(text) == text)
        #expect(BellText.cleanMessage(text + "b") == text + "…")
    }

    @Test func aCutInsideAMarkerLeavesNoCrash() {
        let shown = BellText.cleanMessage("**" + String(repeating: "a", count: BellText.displayLimit) + "**")
        #expect(shown == "**" + String(repeating: "a", count: BellText.displayLimit - 2) + "…")
    }

    @Test func aCharacterOfManyMarksIsBounded() {
        let shown = BellText.cleanMessage("e" + String(repeating: "\u{301}", count: 50_000))
        #expect(shown.unicodeScalars.count <= 4 * BellText.displayLimit + 1)
        #expect(shown.unicodeScalars.first == "e")
    }

    @Test func longLeadingWhiteSpaceDoesNotHideTheText() {
        #expect(BellText.cleanMessage(String(repeating: "\n", count: 5_000) + "done") == "done")
    }

    @Test func eachHalfOfANotifyTextIsCut() throws {
        let title = String(repeating: "t", count: 1_000), body = String(repeating: "b", count: 1_000)
        let cutTitle = String(repeating: "t", count: BellText.displayLimit) + "…"
        let cutBody = String(repeating: "b", count: BellText.displayLimit) + "…"
        let shown = banner(tabLabel: "zsh", message: title + "\n" + body, source: .cli)
        #expect(shown.subtitle == cutTitle)
        #expect(shown.body == cutBody)
        #expect(BellText.feedRowText(message: title + "\n" + body, summary: nil, source: .cli) == cutTitle + " — " + cutBody)
    }
}
