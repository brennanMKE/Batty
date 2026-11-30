// TestWindowHygieneTests.swift

import Foundation
import Testing

/// Lexical rules that keep BattyKit unit tests from putting windows, sheets or
/// modal alerts on the user's screen: they run on the host Mac while the user
/// works (#0762). A test that needs a window in the window list uses
/// `OffscreenTestWindow`; the runtime half of the guard is `ScreenSentinel`.
nonisolated enum TestWindowHygiene {
    static let orderingAllowlist: Set<String> = [
        "OffscreenTestWindow.swift",
        "TestWindowHygieneTests.swift",
    ]

    /// The first three begin and end their sheet (`defer`) on a window that
    /// was never ordered in, with no main-queue turn in between, so nothing is
    /// committed to the window server. `OffscreenTestWindowTests` begins one
    /// on an `OffscreenTestWindow`, which intercepts it.
    static let sheetAllowlist: Set<String> = [
        "AuxiliaryWindowGateTests.swift",
        "ProjectEditorTests.swift",
        "ProjectEditorQuitTests.swift",
        "OffscreenTestWindow.swift",
        "OffscreenTestWindowTests.swift",
        "TestWindowHygieneTests.swift",
    ]

    private static let ordering = try! NSRegularExpression(
        pattern: #"orderFront\(|orderFrontRegardless\(|makeKeyAndOrderFront\(|\.runModal\(|orderFrontStandardAboutPanel|NSApp\.activate|NSApplication\.shared\.activate"#)
    private static let sheet = try! NSRegularExpression(pattern: #"beginSheet\(|beginCriticalSheet\("#)

    static let probeCloseAllowlist: Set<String> = [
        "LayoutConvergenceProbe.swift",
        "TestWindowHygieneTests.swift",
    ]

    private static let probeClose = try! NSRegularExpression(pattern: #"probe\.window\.close\(\)"#)

    static func probeCloseOffenders(in text: String, file: String) -> [String] {
        offenders(matching: probeClose, in: text, file: file)
    }

    static func orderingOffenders(in text: String, file: String) -> [String] {
        offenders(matching: ordering, in: text, file: file)
    }

    static func sheetOffenders(in text: String, file: String) -> [String] {
        offenders(matching: sheet, in: text, file: file)
    }

    private static func offenders(matching regex: NSRegularExpression, in text: String, file: String) -> [String] {
        var result: [String] = []
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            let code = line.trimmingCharacters(in: .whitespaces)
            if code.hasPrefix("//") { continue }
            let range = NSRange(code.startIndex..., in: code)
            if regex.firstMatch(in: code, range: range) != nil {
                result.append("\(file):\(index + 1): \(code)")
            }
        }
        return result
    }

    static func scanTestSources(
        allowlist: Set<String>,
        _ rule: (String, String) -> [String],
        filePath: String
    ) throws -> [String] {
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent()
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" && !allowlist.contains(url.lastPathComponent) {
            offenders += rule(try String(contentsOf: url, encoding: .utf8), url.lastPathComponent)
        }
        return offenders.sorted()
    }
}

nonisolated struct TestWindowHygieneTests {
    @Test func noTestOrdersAWindowOnScreen() throws {
        let offenders = try TestWindowHygiene.scanTestSources(
            allowlist: TestWindowHygiene.orderingAllowlist,
            TestWindowHygiene.orderingOffenders,
            filePath: #filePath
        )
        #expect(offenders.isEmpty, Comment(rawValue: offenders.joined(separator: "\n")))
    }

    @Test func beginSheetOnlyInAllowlistedSyncTests() throws {
        let offenders = try TestWindowHygiene.scanTestSources(
            allowlist: TestWindowHygiene.sheetAllowlist,
            TestWindowHygiene.sheetOffenders,
            filePath: #filePath
        )
        #expect(offenders.isEmpty, Comment(rawValue: offenders.joined(separator: "\n")))
    }

    /// A closed probe window can outlive the test, so probes are torn down
    /// through `LayoutConvergenceProbe.tearDown()`, which detaches the store.
    @Test func probeWindowsCloseThroughTearDown() throws {
        let offenders = try TestWindowHygiene.scanTestSources(
            allowlist: TestWindowHygiene.probeCloseAllowlist,
            TestWindowHygiene.probeCloseOffenders,
            filePath: #filePath
        )
        #expect(offenders.isEmpty, Comment(rawValue: offenders.joined(separator: "\n")))
    }

    @Test func flagsAnOrderFrontInATest() {
        let source = """
        @Test func shows() {
            let window = NSWindow()
            window.orderFrontRegardless()
        }
        """
        #expect(TestWindowHygiene.orderingOffenders(in: source, file: "S.swift").count == 1)
    }

    @Test func ignoresACommentMentioningRunModal() {
        let source = """
        /// Never calls `NSAlert.runModal()`, which would block.
        // alert.runModal()
        @Test func check() {}
        """
        #expect(TestWindowHygiene.orderingOffenders(in: source, file: "S.swift").isEmpty)
    }

    @Test func flagsABeginSheet() {
        let source = """
        window.beginSheet(sheet)
        window.beginCriticalSheet(sheet) { _ in }
        """
        #expect(TestWindowHygiene.sheetOffenders(in: source, file: "S.swift").count == 2)
    }
}
