// TabFolderAuditTests.swift

import Foundation
import Testing

/// A Tab's raw folder can be a path on a server, so naming and other code that looks at this Mac goes through
/// `TabRuntime.localFolder`. Lexical by design.
nonisolated enum TabFolderAudit {
    struct Allowed {
        var file: String
        var line: String
        var reason: String

        init(_ file: String, _ line: String, _ reason: String) {
            self.file = file
            self.line = line
            self.reason = reason
        }
    }

    /// The only lines outside `TabRuntime.swift` that may read a terminal's folder. Each is matched whole.
    static let rawReads: [Allowed] = [
        .init("SplitTree.swift", "tab.terminal.workingDirectory ?? tab.terminal.configuration.workingDirectory",
              "the folder walk, which drops a folder that came from a remote Tab"),
        .init("SplitTree.swift", "let candidates = [tab.remote?.metadata?.workingDirectory, tab.terminal.workingDirectory, tab.remote?.requestedWorkingDirectory]",
              "a remote Tab's folder, used on its server"),
        .init("ServerFolderSuggestions.swift", "let candidates = [remote.metadata?.workingDirectory, tab.terminal.workingDirectory, remote.requestedWorkingDirectory]",
              "a remote Tab's folder, used on its server"),
        .init("HostLayoutSnapshot.swift", "workingDirectory: tab.workingDirectory ?? tab.terminal.configuration.workingDirectory,",
              "the branch for local Tabs"),
        .init("RemoteCreateRule.swift", "return Source(directory: tab.workingDirectory ?? tab.terminal.workingDirectory ?? tab.terminal.configuration.workingDirectory)",
              "a remote Tab returned earlier"),
        .init("RemoteFolderPrefill.swift", "forLocalPath: tab.workingDirectory ?? tab.terminal.workingDirectory ?? tab.terminal.configuration.workingDirectory,",
              "a remote Tab returned earlier"),
        .init("SessionProjectCapture.swift", "let candidates = [tab.terminal.workingDirectory, tab.workingDirectory, tab.terminal.configuration.workingDirectory]",
              "a remote Tab returned earlier"),
        .init("RemoteTerminalBridge.swift", "home = RemoteHome.derive(requested: workingDirectory, resolved: terminal.workingDirectory) ?? home",
              "`terminal` is Belfry's description of a server's terminal"),
        .init("RemoteTerminalBridge.swift", "home = RemoteHome.derive(requested: slot.workingDirectory, resolved: terminal.workingDirectory) ?? home",
              "`terminal` is Belfry's description of a server's terminal"),
        .init("AppStateStore+RemoteCLI.swift", "server: server.name, id: terminal.id, title: terminal.title, workingDirectory: terminal.workingDirectory, command: terminal.command,",
              "`terminal` is Belfry's description of a server's terminal"),
        .init("AppStateStore+ProgramShow.swift", "spec.knownFolder = terminal.workingDirectory",
              "`terminal` is Belfry's description of a server's terminal"),
        .init("AppStateStore+ProgramShow.swift", "spec.knownFolder = found.terminal.workingDirectory",
              "`terminal` is Belfry's description of a server's terminal"),
        .init("RemoteTerminalListModel.swift", #"?? [terminal.workingDirectory, runs].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")"#,
              "`terminal` is Belfry's description of a server's terminal"),
        .init("RemoteTerminalFilter.swift", "let fields = [row.name, row.detail, row.terminal.workingDirectory, row.terminal.command, row.server.name].compactMap { $0 }",
              "`terminal` is Belfry's description of a server's terminal, and only its text is searched"),
    ]

    /// File name to how it knows the path is on this Mac.
    static let localFolderMakers: [String: String] = [
        "TabRuntime.swift": "only for a Tab that isn't remote",
        "WindowRuntime.swift": "the folder a caller names for a new local Session",
    ]

    private static let rawRead = try! NSRegularExpression(pattern: #"(?<![A-Za-z_])terminal[?!]?\.(configuration\.)?workingDirectory\b"#)

    static func rawReadOffenders(in text: String, file: String) -> [String] {
        guard file != "TabRuntime.swift" else { return [] }
        return code(in: text).compactMap { number, line in
            guard rawRead.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil,
                  !rawReads.contains(where: { $0.file == file && $0.line == line }) else { return nil }
            return "\(file):\(number): \(line)"
        }
    }

    static func localFolderOffenders(in text: String, file: String) -> [String] {
        guard localFolderMakers[file] == nil else { return [] }
        return code(in: text).compactMap { number, line in
            line.contains("LocalFolder(onThisMac:") ? "\(file):\(number): \(line)" : nil
        }
    }

    private static func code(in text: String) -> [(Int, String)] {
        text.components(separatedBy: "\n").enumerated().compactMap { index, line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("//") ? nil : (index + 1, trimmed)
        }
    }

    /// Every source file of BattyKit, by name.
    static func sources(filePath: String = #filePath) throws -> [(file: String, text: String)] {
        let root = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BattyKit")
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var result: [(file: String, text: String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            result.append((url.lastPathComponent, try String(contentsOf: url, encoding: .utf8)))
        }
        try #require(!result.isEmpty, "no sources found from \(filePath)")
        return result
    }
}

nonisolated struct TabFolderAuditTests {
    @Test func onlyListedLinesReadATerminalsRawFolder() throws {
        let sources = try TabFolderAudit.sources()
        let offenders = sources.flatMap { TabFolderAudit.rawReadOffenders(in: $0.text, file: $0.file) }.sorted()
        #expect(offenders.isEmpty, Comment(rawValue: "use TabRuntime.localFolder, or list the line with its reason:\n" + offenders.joined(separator: "\n")))
        for allowed in TabFolderAudit.rawReads {
            let isThere = sources.contains { source in
                source.file == allowed.file
                    && source.text.components(separatedBy: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == allowed.line }
            }
            #expect(isThere, "listed line is gone from \(allowed.file) (\(allowed.reason)): \(allowed.line)")
        }
    }

    @Test func onlyListedFilesDeclareAFolderLocal() throws {
        let offenders = try TabFolderAudit.sources().flatMap { TabFolderAudit.localFolderOffenders(in: $0.text, file: $0.file) }.sorted()
        #expect(offenders.isEmpty, Comment(rawValue: offenders.joined(separator: "\n")))
    }

    @Test func auditFlagsARawRead() {
        let source = """
        let cwd = tab.terminal.workingDirectory
        // tab.terminal.workingDirectory in a comment
        let set = anchor?.terminal.configuration.workingDirectory ?? tab.workingDirectory
        let folder = LocalFolder(onThisMac: tab.workingDirectory)
        """
        #expect(TabFolderAudit.rawReadOffenders(in: source, file: "S.swift") == [
            "S.swift:1: let cwd = tab.terminal.workingDirectory",
            "S.swift:3: let set = anchor?.terminal.configuration.workingDirectory ?? tab.workingDirectory",
        ])
        #expect(TabFolderAudit.localFolderOffenders(in: source, file: "S.swift") == [
            "S.swift:4: let folder = LocalFolder(onThisMac: tab.workingDirectory)",
        ])
    }
}
