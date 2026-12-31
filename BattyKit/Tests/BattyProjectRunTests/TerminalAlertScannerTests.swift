// TerminalAlertScannerTests.swift

import Foundation
@testable import HostProtocol
import Testing

/// Output and the alerts in it. `TerminalAlertScannerGhosttyTests` feeds the
/// same cases to the real libghostty, so each has at most one notification
/// and no exit report.
nonisolated struct TerminalAlertCase: Sendable, CustomTestStringConvertible {
    let name: String
    let bytes: [UInt8]
    let alerts: [TerminalAlert]

    var testDescription: String { name }

    init(_ name: String, _ bytes: [UInt8], _ alerts: [TerminalAlert]) {
        self.name = name
        self.bytes = bytes
        self.alerts = alerts
    }

    init(_ name: String, _ text: String, _ alerts: [TerminalAlert]) {
        self.init(name, Array(text.utf8), alerts)
    }

    private static func note(_ body: String, title: String = "") -> [TerminalAlert] {
        [.notification(title: title, body: body)]
    }

    private static func filler(_ count: Int) -> String { String(repeating: "x", count: count) }

    static let bells: [TerminalAlertCase] = [
        .init("plain text", "hello\r\n", []),
        .init("a bell in text", "old\u{07} new", [.bell]),
        .init("a bell in UTF-8 text", "語\u{07}👍", [.bell]),
        .init("a bell inside a broken character", [0xE8, 0xAA, 0x07], [.bell]),
        .init("bytes from 0x80 on in text start nothing", [0x9D, 0x39, 0x3B, 0x61, 0x07], [.bell]),
        .init("a bell ends a title", "\u{1B}]0;title\u{07}", []),
        .init("a bell ends an unknown OSC", "\u{1B}]9999;x\u{07}", []),
        .init("a bell after ESC", "\u{1B}\u{07}", [.bell]),
        .init("a bell inside a CSI", "\u{1B}[3\u{07}1m", [.bell]),
        .init("a bell inside a charset sequence", "\u{1B}(\u{07}B", [.bell]),
        .init("a bell in a DCS", "\u{1B}Pq\u{07}data\u{1B}\\", []),
        .init("a bell in a DCS header", "\u{1B}P1;\u{07}2q\u{1B}\\", []),
        .init("a bell in an APC", "\u{1B}_G\u{07}a=T\u{1B}\\", []),
        .init("a bell in a PM", "\u{1B}^x\u{07}y\u{1B}\\", []),
        .init("a bell in an SOS", "\u{1B}Xx\u{07}y\u{1B}\\", []),
        .init("a bell after an APC", "\u{1B}_G\u{1B}\\\u{07}", [.bell]),
        .init("a bell after an aborted DCS", "\u{1B}Pq\u{1A}\u{07}", [.bell]),
        .init("an 8-bit ST ends an APC", [0x1B, 0x5F, 0x47, 0x9C, 0x07], [.bell]),
        .init("0x9C is payload in a DCS", [0x1B, 0x50, 0x71, 0x9C, 0x07], []),
        .init("high bytes are payload in a DCS that is ignored", [0x1B, 0x50, 0x31, 0x3C, 0x9B, 0x6D, 0x07], []),
        .init("an 8-bit CSI in a DCS header ends it", [0x1B, 0x50, 0x31, 0x9B, 0x6D, 0x07], [.bell]),
    ]

    static let notifications: [TerminalAlertCase] = [
        .init("OSC 9 with BEL", "\u{1B}]9;one\u{07}", note("one")),
        .init("OSC 9 with ST", "\u{1B}]9;two\u{1B}\\", note("two")),
        .init("the ESC alone ends it", "\u{1B}]9;three\u{1B}[m", note("three")),
        .init("a bell after its ESC rings too", "\u{1B}]9;four\u{1B}\u{07}", note("four") + [.bell]),
        .init("an 8-bit OSC inside a CSI", [0x1B, 0x5B, 0x9D, 0x39, 0x3B, 0x61, 0x07], note("a")),
        .init("0x9C is payload", "\u{1B}]9;\u{DC}ber\u{07}", note("\u{DC}ber")),
        .init("invalid UTF-8", [0x1B, 0x5D, 0x39, 0x3B, 0x61, 0xFF, 0x62, 0x07], note("a\u{FFFD}b")),
        .init("control characters are left out", "\u{1B}]9;a\n\tb\r\u{00}c\u{07}", note("abc")),
        .init("control characters in the number", "\u{1B}\u{08}]\n9\t;a\u{07}", note("a")),
        .init("an empty body", "\u{1B}]9;\u{07}", note("")),
        .init("no semicolon", "\u{1B}]9\u{07}", []),
        .init("a leading zero", "\u{1B}]09;a\u{07}", []),
        .init("CAN aborts it", "\u{1B}]9;gone\u{18}\u{07}", [.bell]),
        .init("SUB aborts it", "\u{1B}]9;gone\u{1A}", []),
        .init("OSC 777", "\u{1B}]777;notify;Claude;waiting; for input\u{07}", note("waiting; for input", title: "Claude")),
        .init("OSC 777 with ST", "\u{1B}]777;notify;Claude;go\u{1B}\\", note("go", title: "Claude")),
        .init("OSC 777 with nothing in it", "\u{1B}]777;notify;;\u{07}", note("")),
        .init("OSC 777 without a body field", "\u{1B}]777;notify;Claude\u{07}", []),
        .init("OSC 777 for something else", "\u{1B}]777;precmd;a;b\u{07}", []),
        .init("OSC 99 isn't supported", "\u{1B}]99;;hello\u{1B}\\", []),
        .init("the longest OSC 9", "\u{1B}]9;\(filler(2047))\u{07}", note(filler(255))),
        .init("an OSC 9 that is too long", "\u{1B}]9;\(filler(2048))\u{07}", []),
        .init("the longest OSC 777", "\u{1B}]777;notify;t;\(filler(2038))\u{07}", note(filler(255), title: "t")),
        .init("an OSC 777 that is too long", "\u{1B}]777;notify;t;\(filler(2039))\u{07}", []),
        .init("one that is too long, then a good one", "\u{1B}]9;\(filler(9000))\u{07}\u{1B}]9;short\u{07}", note("short")),
        .init("a cut before a character", "\u{1B}]777;notify;\(filler(62))語;\(filler(253))👍z\u{07}", note(filler(253), title: filler(62))),
        .init("continuation bytes only", [0x1B, 0x5D, 0x39, 0x3B] + [UInt8](repeating: 0x80, count: 300) + [0x07], note("")),
    ]

    /// ConEmu's commands, and what only looks like one.
    static let conEmu: [TerminalAlertCase] = [
        "1;100", "10", "10;0", "10;3", "11;x", "12", "12a", "2;box", "3;", "3;title", "4;0", "4;1;50", "4;4x",
        "5", "5 tests failed", "6;x", "7;x", "8;x", "9;/tmp",
    ].map { .init("OSC 9;\($0) is a command", "\u{1B}]9;\($0)\u{07}", []) } + [
        "1", "13", "1a", "10a", "10;", "10;4", "11", "11a", "2", "2a", "3 done", "4", "4;", "4;5", "4 left", "6", "7a", "8", "99", "0;1",
    ].map { .init("OSC 9;\($0) is a notification", "\u{1B}]9;\($0)\u{07}", note($0)) }

    static let all = bells + notifications + conEmu
}

nonisolated struct TerminalAlertScannerTests {
    private struct Found: Equatable {
        let alert: TerminalAlert
        let offset: UInt64
    }

    private func scan(_ chunks: Data..., from start: UInt64 = 0) -> [Found] {
        var scanner = TerminalAlertScanner()
        scanner.skip(to: start)
        var found: [Found] = []
        for chunk in chunks { scanner.feed(chunk) { found.append(Found(alert: $0, offset: $1)) } }
        #expect(scanner.position == start + UInt64(chunks.reduce(0) { $0 + $1.count }))
        return found
    }

    private func alerts(_ text: String) -> [TerminalAlert] {
        scan(Data(text.utf8)).map(\.alert)
    }

    @Test(arguments: TerminalAlertCase.all)
    func findsBellsAndNotifications(_ example: TerminalAlertCase) {
        #expect(scan(Data(example.bytes)).map(\.alert) == example.alerts)
    }

    @Test func aBellThatEndsATitleIsNotABell() {
        #expect(alerts("\u{1B}]2;title\u{07}") == [])
        #expect(alerts("\u{1B}]2;title\u{07}\u{07}") == [.bell])
    }

    @Test(arguments: TerminalAlertCase.all)
    func everySplitGivesTheSameAlerts(_ example: TerminalAlertCase) {
        let data = Data(example.bytes)
        let whole = scan(data)
        // Of a long payload only the ends and what is around the limit matter.
        let cuts = (0...data.count).filter { $0 < 300 || $0 > data.count - 300 || (2030...2070).contains($0) }
        #expect(cuts.allSatisfy { scan(data.prefix($0), data.dropFirst($0)) == whole })
        var byBytes: [Found] = []
        var scanner = TerminalAlertScanner()
        for byte in data { scanner.feed(Data([byte])) { byBytes.append(Found(alert: $0, offset: $1)) } }
        #expect(byBytes == whole)
    }

    @Test func progressIsNotANotification() {
        #expect(alerts("\u{1B}]9;4;1;50\u{07}\u{1B}]9;4;0\u{1B}\\") == [])
    }

    @Test func offsetsPointPastTheAlert() {
        let found = scan(Data("ab\u{07}\u{1B}]9;x\u{07}\u{1B}]9;y\u{1B}\\\u{07}".utf8), from: 100)
        #expect(found == [
            Found(alert: .bell, offset: 103),
            Found(alert: .notification(title: "", body: "x"), offset: 109),
            Found(alert: .notification(title: "", body: "y"), offset: 115),
            Found(alert: .bell, offset: 117),
        ])
    }

    @Test func anExitReportIsDropped() {
        #expect(alerts("\u{1B}]777;notify;batty-exit-5D3C0F0A-7E0F-4F0B-9E0B-0A1B2C3D4E5F;3\u{07}") == [])
        #expect(alerts("\u{1B}]2;batty-exit-5D3C0F0A-7E0F-4F0B-9E0B-0A1B2C3D4E5F;3\u{07}") == [])
        #expect(alerts("\u{1B}]777;notify;a batty-exit-;3\u{07}") == [.notification(title: "a batty-exit-", body: "3")])
    }

    @Test func anOversizedPayloadIsIgnoredAndNotKept() {
        var scanner = TerminalAlertScanner()
        var found: [TerminalAlert] = []
        scanner.feed(Data("\u{1B}]9;".utf8)) { alert, _ in found.append(alert) }
        let block = Data(repeating: UInt8(ascii: "x"), count: 64 * 1024)
        scanner.feed(block) { alert, _ in found.append(alert) }
        #expect(scanner.keptBytes <= 2052)
        let kept = scanner.keptBytes
        for _ in 0..<4 { scanner.feed(block) { alert, _ in found.append(alert) } }
        #expect(scanner.keptBytes == kept)
        scanner.feed(Data("\u{07}\u{07}".utf8)) { alert, _ in found.append(alert) }
        #expect(found == [.bell])
    }

    @Test func skippingEndsTheSequence() {
        var scanner = TerminalAlertScanner()
        var found: [Found] = []
        scanner.feed(Data("\u{1B}]9;lost".utf8)) { found.append(Found(alert: $0, offset: $1)) }
        scanner.skip(to: 500)
        scanner.feed(Data("x\u{07}".utf8)) { found.append(Found(alert: $0, offset: $1)) }
        #expect(found == [Found(alert: .bell, offset: 502)])
    }

    /// Else `TerminalAlertScannerGhosttyTests` compares little.
    @Test func theHostileOutputsHoldAlerts() {
        let outputs = SeededBytes.comparedSeeds.map { seed in
            var random = SeededBytes(seed: seed)
            return scan(random.output(tokens: 16)).map(\.alert)
        }
        #expect(outputs.count { $0.contains(.bell) } >= 10)
        #expect(outputs.count { $0.contains { $0 != .bell } } >= 10)
        #expect(outputs.count { $0.isEmpty } >= 10)
    }

    @Test func hostileBytesAreSafeAtEverySplit() {
        var random = SeededBytes(seed: 1156)
        for _ in 0..<200 {
            let data = random.output(tokens: 40)
            let whole = scan(data)
            let cut = Int(random.next() % UInt64(data.count + 1))
            #expect(scan(data.prefix(cut), data.dropFirst(cut)) == whole)
            // Without the quick path for control sequences.
            var slow = TerminalAlertScanner()
            var found: [TerminalAlert] = []
            for byte in data { slow.feed(Data([byte])) { alert, _ in found.append(alert) } }
            #expect(found == whole.map(\.alert))
        }
    }
}

/// Output made of what a parser trips over, the same for a seed.
nonisolated struct SeededBytes: RandomNumberGenerator {
    /// The outputs that are also fed to the real libghostty.
    static let comparedSeeds: Range<UInt64> = 0..<100

    private var value: UInt64

    init(seed: UInt64) { value = seed }

    /// SplitMix64.
    mutating func next() -> UInt64 {
        value &+= 0x9E37_79B9_7F4A_7C15
        var mixed = value
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }

    /// No other OSC than 9 and 777 can come of these, so nothing here reaches
    /// the clipboard.
    private static let tokens: [[UInt8]] = [
        [0x07], [0x07], [0x07], [0x07], [0x1B], [0x18], [0x1A], [0x9B], [0x9C], [0x9D], [0x90], [0x9F], [0x85], [0xC3], [0xFF], [0x00], [0x7F],
    ] + ["\u{1B}\\", "\u{1B}\\", "\u{1B}]", "\u{1B}]9;", "\u{1B}]9;", "\u{1B}]9;4;1", "\u{1B}]777;notify;", "\u{1B}P", "\u{1B}_G", "\u{1B}^", "\u{1B}[", ";", ":", "<", " ", "?", "q", "abc", "語"].map { Array($0.utf8) }

    mutating func output(tokens count: Int) -> Data {
        Data((0..<count).flatMap { _ in Self.tokens.randomElement(using: &self) ?? [] })
    }
}
