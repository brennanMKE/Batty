// TerminalAlertScannerTests.swift

@testable import BattyHostTestSupport
import Foundation
@testable import HostProtocol
import Testing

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
