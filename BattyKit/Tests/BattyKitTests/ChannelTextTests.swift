// ChannelTextTests.swift

@testable import BattyChannelCore
import Foundation
import Testing

nonisolated struct ChannelTextTests {
    private func title(_ text: String) -> Result<String, ChannelRefusal> {
        do {
            let data = try! ChannelFixture.body(.notify, args: ["title": .string(text)])
            guard case .notify(let notify) = try ChannelRequest.validate(data).action else {
                return .success("not a notify")
            }
            return .success(notify.title)
        } catch {
            return .failure(error)
        }
    }

    @Test func controlsAndEscapesAreRemoved() {
        #expect(ChannelText.clean("a\u{0}b\u{7}c\u{1B}[31md\u{7F}e\u{85}f\u{9B}g") == "abc[31mdefg")
        #expect(title("a\u{1B}]0;x\u{7}b") == .success("a]0;xb"))
    }

    @Test func bidiAndInvisibleCharactersAreRemoved() {
        let invisible: [Unicode.Scalar] = [
            "\u{200B}", "\u{200E}", "\u{200F}", "\u{061C}", "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
            "\u{2060}", "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}", "\u{FEFF}", "\u{00AD}", "\u{E0001}", "\u{E0041}",
        ]
        for scalar in invisible {
            #expect(ChannelText.clean("a\(scalar)b") == "ab", "U+\(String(scalar.value, radix: 16))")
        }
    }

    @Test func newlinesBecomeSpaces() {
        #expect(ChannelText.clean("\n a\tb\nc\r\nd\u{2028}e\u{2029}f \n") == "a b c d e f")
    }

    @Test func joinedEmojiSurvive() {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        let persian = "\u{0645}\u{06CC}\u{200C}\u{062E}"
        #expect(ChannelText.clean(family) == family)
        #expect(ChannelText.clean(persian) == persian)
    }

    @Test func limitsCountScalarsNotCharacters() {
        let stacked = "e" + String(repeating: "\u{0301}", count: 5_000)
        #expect(stacked.count == 1)
        #expect(title(stacked) == .failure(ChannelFixture.invalid("title")))
    }

    @Test func aTitleOfOnlyControlsIsRefused() {
        for text in ["", "  \n", "\u{1B}\u{7}", "\u{200B}\u{202E}", "\u{200D}\u{200C}"] {
            #expect(title(text) == .failure(ChannelFixture.invalid("title")))
        }
    }

    @Test func textThatDrawsNothingIsEmpty() {
        for text in ["\u{3164}", "\u{115F}", "\u{2800}", "\u{FE0F}", "\u{3164} \u{2800}\u{200D}\u{FE0F}\u{115F}\n"] {
            #expect(ChannelText.clean(text) == "")
            #expect(title(text) == .failure(ChannelFixture.invalid("title")))
        }
    }

    @Test func fillersInsideTextAreRemoved() {
        let fillers: [Unicode.Scalar] = ["\u{115F}", "\u{1160}", "\u{3164}", "\u{FFA0}", "\u{034F}", "\u{17B4}", "\u{2065}"]
        for filler in fillers {
            let run = String(repeating: String(filler), count: 98)
            #expect(ChannelText.clean("a\(run)z") == "az", "U+\(String(filler.value, radix: 16))")
        }
    }

    @Test func objectReplacementIsRemoved() {
        #expect(ChannelText.clean("a" + String(repeating: "\u{FFFC}", count: 60) + "z") == "az")
        #expect(ChannelText.clean("a\u{FFFD}z") == "a\u{FFFD}z")
    }

    @Test func textOfOnlyObjectReplacementIsEmpty() {
        for text in ["\u{FFFC}", " \u{FFFC}\u{200D}\u{FFFC} \u{200C}\n"] {
            #expect(ChannelText.clean(text) == "")
        }
    }

    @Test func aRunOfJoinersOrSelectorsCannotHideInText() {
        let joiners = String(repeating: "\u{200D}\u{200C}", count: 49)
        #expect(ChannelText.clean("a\(joiners)z") == "a\u{200D}z")
        let selectors = String(repeating: "\u{FE0F}", count: 98)
        #expect(ChannelText.clean("a\(selectors)z") == "a\u{FE0F}z")
        let mixed = String(repeating: "\u{FE0F}\u{200D}\u{3164}", count: 33)
        #expect(ChannelText.clean("a\(mixed)z") == "a\u{FE0F}\u{200D}z")
        #expect(ChannelText.clean("a \u{FE0F}z") == "a z")
    }

    @Test func koreanTextSurvives() {
        let composed = "\u{D55C}\u{AE00} \u{C791}\u{C5C5}"
        let decomposed = "\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF}"
        let compatibility = "\u{314E}\u{314F}\u{3134}"
        for text in [composed, decomposed, compatibility] {
            // Compared by scalars: `==` treats composed and decomposed text as equal.
            #expect(Array(ChannelText.clean(text).unicodeScalars) == Array(text.unicodeScalars))
        }
    }

    @Test func variationSelectorsInEmojiSurvive() {
        for emoji in ["\u{2764}\u{FE0F}", "1\u{FE0F}\u{20E3}", "\u{2764}\u{FE0F}\u{200D}\u{1F525}"] {
            #expect(ChannelText.clean(emoji) == emoji)
        }
    }

    @Test func shortenedKeepsWholeCharacters() {
        let flag = "\u{1F1E9}\u{1F1EA}"
        for (text, limit, short) in [
            ("abc", 3, "abc"), ("abcd", 3, "ab…"), ("", 3, ""), ("abcd", 1, "…"),
            (flag + flag, 4, flag + flag), (flag + flag, 3, flag + "…"), (flag + flag, 2, "…"),
            ("ae\u{301}\u{301}x", 4, "a…"),
        ] {
            #expect(ChannelText.shortened(text, to: limit) == short)
            #expect(ChannelText.shortened(text, to: limit).unicodeScalars.count <= limit)
        }
    }

    @Test func aTextAtItsLimitIsKept() {
        let limit = ChannelLimits.notifyTitle
        let atLimit = String(repeating: "\u{1F600}", count: limit)
        #expect(title(atLimit) == .success(atLimit))
        #expect(title(atLimit + "x") == .failure(ChannelFixture.invalid("title")))
        // What cleaning removes doesn't count.
        #expect(title(atLimit + "\u{1B}\u{1B} ") == .success(atLimit))
    }

    @Test func aPathOrURLInATitleStaysPlainText() {
        #expect(title("see https://example.com/~a and /tmp/b") == .success("see https://example.com/~a and /tmp/b"))
    }

    @Test func aCutInTheMiddleKeepsBothEnds() {
        #expect(ChannelText.shortenedInMiddle("abcdef", to: 6) == "abcdef")
        #expect(ChannelText.shortenedInMiddle("abcdefg", to: 6) == "ab…fg")
        #expect(ChannelText.shortenedInMiddle("abcdefg", to: 5) == "ab…fg")
        // Between whole characters: a cut never leaves half an emoji.
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        #expect(ChannelText.shortenedInMiddle(family + "abcdefgh" + family, to: 9) == "…")
        #expect(ChannelText.shortenedInMiddle(family + "abcdefgh" + family, to: 11) == family + "…" + family)
    }
}
