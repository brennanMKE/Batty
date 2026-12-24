// PasteStrictnessTests.swift

import Foundation
import Testing
@testable import BattyKit

struct PasteStrictnessTests {

    @Test func neverNeverConfirms() {
        #expect(PasteStrictness.never.shouldConfirm("rm -rf /\nsudo dd") == false)
    }

    @Test func neverStillNeverAsks() {
        #expect(!PasteStrictness.never.shouldConfirm("rm -rf /\r\nsudo dd\r"))
    }

    @Test(arguments: ["rm -rf build\r\nmake", "rm -rf build\r\nmake\r\n", "rm -rf build\r\n"])
    func windowsLineEndsAsk(_ text: String) {
        #expect(PasteStrictness.alwaysOnMultiline.shouldConfirm(text))
        #expect(PasteStrictness.onShellMetacharacters.shouldConfirm(text))
    }

    /// A shell without bracketed paste runs the line at a CR.
    @Test func aLoneCarriageReturnAsks() {
        #expect(PasteStrictness.alwaysOnMultiline.shouldConfirm("ls\rls -la"))
        #expect(PasteStrictness.onShellMetacharacters.shouldConfirm("rm a\rls"))
    }

    @Test func aWindowsLineEndWithoutShellCharactersDoesNotAsk() {
        #expect(!PasteStrictness.onShellMetacharacters.shouldConfirm("ls\r\nls -la\r\n"))
    }

    @Test(arguments: ["a\u{0C}b", "a\u{2028}b", "a\u{85}b"])
    func whatNoShellActsOnIsNoLineEnd(_ text: String) {
        #expect(!PasteStrictness.alwaysOnMultiline.shouldConfirm(text))
        #expect(PastedLines.split(text).count == 1)
    }

    @Test func alwaysConfirmsAnyMultiline() {
        #expect(PasteStrictness.alwaysOnMultiline.shouldConfirm("echo hi\necho bye") == true)
        #expect(PasteStrictness.alwaysOnMultiline.shouldConfirm("echo hi") == false)
    }

    @Test func metacharsConfirmsOnDangerousNewlinedPayloads() {
        #expect(PasteStrictness.onShellMetacharacters.shouldConfirm("echo hi\nrm something") == true)
        #expect(PasteStrictness.onShellMetacharacters.shouldConfirm("ls\nls -la") == false)
        #expect(PasteStrictness.onShellMetacharacters.shouldConfirm("a && b\necho c") == true)
        #expect(PasteStrictness.onShellMetacharacters.shouldConfirm("rm something") == false)
    }
}
