// ShellQuoteTests.swift

import Foundation
import Testing
@testable import BattyKit

struct ShellQuoteTests {

    @Test func plainPathIsSingleQuoted() {
        #expect(ShellQuote.posix("/tmp/foo.png") == "'/tmp/foo.png'")
    }

    @Test func pathWithSpacesIsSingleQuoted() {
        #expect(ShellQuote.posix("/tmp/Screenshot 2026.png") == "'/tmp/Screenshot 2026.png'")
    }

    @Test func internalSingleQuoteIsEscaped() {
        #expect(ShellQuote.posix("/tmp/it's-fine.txt") == "'/tmp/it'\\''s-fine.txt'")
    }

    /// Swift takes a quote and the mark after it as one character.
    @Test(arguments: ["\u{301}", "\u{FE0F}", "\u{1F3FD}", "\u{200D}"])
    func aQuoteWithACombiningMarkIsEscaped(_ mark: String) {
        #expect(Array(ShellQuote.posix("a'\(mark)\nls").utf8) == Array("'a'\\''\(mark)\nls'".utf8))
        #expect(Array(CommandPaneLaunch.shellQuoted("a'\(mark)").utf8) == Array("'a'\\''\(mark)'".utf8))
    }

    @Test func oddFileNamesPasteAsOneWordEach() {
        for name in ["-rf", "a b", "a\"b", "a\nb", "a\r\nb", "$(ls)`ls`", "\u{1F600}", "a\\b", "a#b?c%d"] {
            #expect(FilePathInsertion.dropped([URL(filePath: "/tmp/\(name)", directoryHint: .notDirectory)]) == "'/tmp/\(name)' ")
        }
    }

    @Test func anAddressThatIsNotUTF8IsLeftOut() throws {
        let broken = try #require(URL(string: "file:///tmp/a%FFb"))
        #expect(FilePathInsertion.dropped([broken]) == "")
        #expect(FilePathInsertion.dropped([broken, URL(filePath: "/tmp/c", directoryHint: .notDirectory)]) == "'/tmp/c' ")
    }

    @Test func narrowNoBreakSpaceIsPreservedLiterally() {
        let nbsp = "\u{202F}"
        let path = "/tmp/Screenshot 2026-05-08 at 12.34.56\(nbsp)PM.png"
        let quoted = ShellQuote.posix(path)
        #expect(quoted == "'\(path)'")
        #expect(quoted.contains(nbsp))
    }

    @Test func joinPathsAddsTrailingSpace() {
        let joined = ShellQuote.joinPaths(["/a", "/b c"])
        #expect(joined == "'/a' '/b c' ")
    }

    @Test func joinPathsEmptyReturnsEmpty() {
        #expect(ShellQuote.joinPaths([]) == "")
    }

    @Test func joinPathsSingleStillTrailingSpace() {
        #expect(ShellQuote.joinPaths(["/x"]) == "'/x' ")
    }
}
