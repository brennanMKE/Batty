// UserDataFoldersAuditTests.swift

import Foundation
import Testing

/// Batty's own files are found only through `UserDataFolders`, so a test
/// process can't reach the user's. Lexical by design.
nonisolated enum UserDataFoldersAudit {
    /// File name to why it may look the folders up itself.
    static let allowlist: [String: String] = [
        "UserDataFolders.swift": "the resolver",
        "GatewayPaths.swift": "only the BattyGateway executable uses it, and that has no bundle identifier",
        "HostPaths.swift": "only the BattyHost executable uses it, and that has no bundle identifier",
    ]

    private static let lookup = try! NSRegularExpression(
        pattern: #"\.(applicationSupportDirectory|cachesDirectory)\b|\b(NSApplicationSupportDirectory|NSCachesDirectory)\b|URL\.(applicationSupport|caches)Directory"#
    )

    static func offenders(in text: String, file: String) -> [String] {
        text.components(separatedBy: "\n").enumerated().compactMap { index, line in
            let code = line.trimmingCharacters(in: .whitespaces)
            guard !code.hasPrefix("//"),
                  lookup.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
            else { return nil }
            return "\(file):\(index + 1): \(code)"
        }
    }

    static func scan(filePath: String) throws -> [String] {
        let sources = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        var offenders: [String] = []
        var found: Set<String> = []
        if let enumerator = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.pathExtension == "swift" {
                let name = url.lastPathComponent
                let hits = Self.offenders(in: try String(contentsOf: url, encoding: .utf8), file: name)
                if allowlist[name] != nil {
                    if !hits.isEmpty { found.insert(name) }
                } else {
                    offenders += hits
                }
            }
        }
        // Also what fails if the scan finds no sources.
        offenders += Set(allowlist.keys).subtracting(found).map { "\($0) no longer looks up a folder; remove it from the allowlist" }
        return offenders.sorted()
    }
}

nonisolated struct UserDataFoldersAuditTests {
    @Test func onlyTheResolverLooksUpUserFolders() throws {
        let offenders = try UserDataFoldersAudit.scan(filePath: #filePath)
        #expect(offenders.isEmpty, Comment(rawValue: offenders.joined(separator: "\n")))
    }

    @Test func auditFlagsADirectLookup() {
        let source = """
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        // .cachesDirectory in a comment
        let support = UserDataFolders.applicationSupport()
        let caches = URL.cachesDirectory
        """
        #expect(UserDataFoldersAudit.offenders(in: source, file: "S.swift") == [
            "S.swift:1: let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)",
            "S.swift:4: let caches = URL.cachesDirectory",
        ])
    }
}
