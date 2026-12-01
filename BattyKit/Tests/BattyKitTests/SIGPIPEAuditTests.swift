// SIGPIPEAuditTests.swift

import Foundation
import Testing

/// `docs/async-test-seams.md` §9: every `socketpair(` and Darwin `pipe(&`
/// is followed closely by `SIGPIPESuppression.apply`. Lexical by design.
nonisolated enum SIGPIPEAudit {
    /// File name to why its pipes or sockets need no suppression.
    static let allowlist: [String: String] = [
        "HostHandoffProbe.swift": "the parent only reads its pipe; the child writes",
        "SIGPIPESuppressionTests.swift": "leaves fds unprotected on purpose to test the helper and PTYSession",
        "SIGPIPEAuditTests.swift": "holds sample sources for the audit's own check",
    ]
    static let window = 8

    private static let creation = try! NSRegularExpression(pattern: #"(?<![A-Za-z_.])(socketpair\(|pipe\(&)"#)

    static func offenders(in text: String, file: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        var result: [String] = []
        for (index, line) in lines.enumerated() {
            let code = line.trimmingCharacters(in: .whitespaces)
            if code.hasPrefix("//") { continue }
            guard creation.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil else { continue }
            let following = lines[index..<min(index + 1 + window, lines.count)]
            if following.contains(where: { $0.contains("SIGPIPESuppression.apply") }) { continue }
            result.append("\(file):\(index + 1): \(code)")
        }
        return result
    }

    static func scan(filePath: String) throws -> [String] {
        let tests = URL(fileURLWithPath: filePath).deletingLastPathComponent()
        let sources = tests.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var offenders: [String] = []
        var scanned = 0
        for root in [sources, tests] {
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "swift" {
                scanned += 1
                if allowlist[url.lastPathComponent] != nil { continue }
                offenders += Self.offenders(in: try String(contentsOf: url, encoding: .utf8), file: url.lastPathComponent)
            }
        }
        if scanned == 0 { offenders.append("no sources found from \(filePath)") }
        return offenders.sorted()
    }
}

nonisolated struct SIGPIPEAuditTests {
    @Test func everySocketpairAndPipeIsSuppressed() throws {
        let offenders = try SIGPIPEAudit.scan(filePath: #filePath)
        #expect(offenders.isEmpty, Comment(rawValue: offenders.joined(separator: "\n")))
    }

    @Test func auditFlagsAnUnprotectedSocketpair() {
        let source = """
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return }
        SIGPIPESuppression.apply(to: fds[0])
        // socketpair( in a comment
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        return (fds[0], fds[1])
        guard pipe(&fds) == 0 else { return }
        """
        #expect(SIGPIPEAudit.offenders(in: source, file: "S.swift") == [
            "S.swift:4: precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)",
            "S.swift:6: guard pipe(&fds) == 0 else { return }",
        ])
    }
}
