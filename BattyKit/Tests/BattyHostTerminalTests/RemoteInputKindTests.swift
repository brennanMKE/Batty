// RemoteInputKindTests.swift

@testable import BattyPaneModel
import Foundation
import Testing

nonisolated struct RemoteInputKindTests {
    @Test(arguments: [
        "a", "\r", "\u{7F}", "\u{1B}", "\u{1B}\u{1B}", "é", "\u{1B}[A", "\u{1B}OP", "\u{1B}[1;5D", "\u{1B}[3~", "\u{1B}[15;2~", "\u{1B}[Z", "\u{1B}[M", "\u{1B}[1;2M", "\u{1B}[1;2;3;4M", "\u{1B}[1;;3M",
        "\u{1B}[97;5u", "\u{1B}[13;2u", "\u{1B}[27;5;97~", "\u{1B}[200~two\rlines\u{1B}[201~", "\u{1B}]", "\u{1B}P", "\u{1B}_", "\u{1B}b", "\u{1B}[", "\u{1B}[R",
    ])
    func typedInput(_ text: String) {
        #expect(RemoteInputKind.isTyped(Data(text.utf8)))
    }

    @Test(arguments: [
        "", "\u{1B}[I", "\u{1B}[O", "\u{1B}[<0;12;7M", "\u{1B}[<0;12;7m", "\u{1B}[M !!", "\u{1B}[32;25;17M", "\u{1B}[M \u{80}!", "\u{1B}[M !\u{A0}", "\u{1B}[M \u{E9}\u{7FF}", "\u{1B}[MC\u{E9}!\u{1B}[MC!!", "\u{1B}[12;40R", "\u{1B}[?1;1R", "\u{1B}[0n", "\u{1B}[?997;1n",
        "\u{1B}[?62;22c", "\u{1B}[>1;10;0c", "\u{1B}[?2004;1$y", "\u{1B}[4;2$y", "\u{1B}[?1u", "\u{1B}[8;24;80t",
        "\u{1B}]11;rgb:0000/0000/0000\u{07}", "\u{1B}]10;rgb:ffff/ffff/ffff\u{1B}\\", "\u{1B}P1$r0m\u{1B}\\", "\u{1B}P>|ghostty 1.2\u{1B}\\", "\u{1B}_Gi=1;OK\u{1B}\\",
        "\u{1B}[<35;1;1M\u{1B}[<35;2;1M\u{1B}[I", "\u{1B}[?62;22c\u{1B}]11;rgb:0/0/0\u{07}\u{1B}[1;1R",
    ])
    func terminalReports(_ text: String) {
        #expect(!RemoteInputKind.isTyped(Data(text.utf8)))
    }

    /// Without mode 1005 a coordinate past 95 is one raw byte, which may
    /// look like the start of a character.
    @Test(arguments: [[0x20, 0x85, 0x21], [0x20, 0xC3, 0x85], [0x20, 0xC3, 0x21], [0x20, 0xFF, 0xFF]] as [[UInt8]])
    func rawMouseReports(_ report: [UInt8]) {
        #expect(!RemoteInputKind.isTyped(Data("\u{1B}[M".utf8) + report))
    }

    @Test func aReportFollowedByTextIsTyped() {
        #expect(RemoteInputKind.isTyped(Data("\u{1B}[Ils\r".utf8)))
        #expect(RemoteInputKind.isTyped(Data("\u{1B}[<0;12;7Ma".utf8)))
        #expect(RemoteInputKind.isTyped(Data("\u{1B}[M !!a".utf8)))
        #expect(RemoteInputKind.isTyped(Data("\u{1B}[M \u{E9}!a".utf8)))
        #expect(RemoteInputKind.isTyped(Data("\u{1B}[32;25;17Ma".utf8)))
        #expect(RemoteInputKind.isTyped(Data("\u{1B}]11;rgb:0/0/0\u{07}y".utf8)))
    }
}
