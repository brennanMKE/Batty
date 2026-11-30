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
}
