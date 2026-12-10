// GitRepositoryName.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GitRepositoryName")

/// The repository name of a folder's git remote, and nothing else of the
/// URL: the host, user, port and any embedded credential never leave this
/// type, so a prompt built from it can't carry them.
enum GitRepositoryName {
    nonisolated static let maxConfigBytes = 16 * 1024
    nonisolated static let maxNameLength = 100

    /// The `origin` remote's repository name, else the first remote's.
    nonisolated static func parse(config: String) -> String? {
        var currentRemote: String?
        var urls: [(remote: String, url: String)] = []
        for rawLine in config.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                currentRemote = remoteName(inSectionHeader: line)
                continue
            }
            guard let remote = currentRemote,
                  let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "url" else { continue }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            urls.append((remote, unquoted(value)))
        }
        let chosen = urls.first { $0.remote == "origin" } ?? urls.first
        guard let chosen else { return nil }
        return name(fromURL: chosen.url)
    }

    /// Reads only a real `.git` directory's `config`; a worktree's `.git`
    /// file gives `nil`. Checked for readability first so no read can
    /// raise a privacy prompt.
    nonisolated static func repositoryName(atFolder path: String) -> String? {
        let gitDir = (path as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: gitDir, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        let configPath = (gitDir as NSString).appendingPathComponent("config")
        guard FileManager.default.isReadableFile(atPath: configPath),
              let handle = FileHandle(forReadingAtPath: configPath) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxConfigBytes),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let name = parse(config: text)
        if let name {
            logger.debug("repository name \(name, privacy: .public) for \(path, privacy: .public)")
        }
        return name
    }

    private nonisolated static func remoteName(inSectionHeader line: String) -> String? {
        guard line.hasSuffix("]") else { return nil }
        let inner = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        guard inner.lowercased().hasPrefix("remote") else { return nil }
        let rest = inner.dropFirst("remote".count).trimmingCharacters(in: .whitespaces)
        guard rest.hasPrefix("\""), rest.hasSuffix("\""), rest.count >= 2 else { return nil }
        return String(rest.dropFirst().dropLast())
    }

    private nonisolated static func unquoted(_ value: String) -> String {
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            return String(value.dropFirst().dropLast())
        }
        return value
    }

    /// The last path component, with a trailing `/` and `.git` removed.
    /// Works for URLs, scp form (`git@host:owner/repo.git`) and local paths.
    private nonisolated static func name(fromURL url: String) -> String? {
        var trimmed = url.trimmingCharacters(in: .whitespaces)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return nil }
        let separators: Set<Character> = ["/", ":", "\\"]
        let lastComponent: Substring
        if let index = trimmed.lastIndex(where: { separators.contains($0) }) {
            lastComponent = trimmed[trimmed.index(after: index)...]
        } else {
            lastComponent = trimmed[...]
        }
        var name = String(lastComponent)
        if name.lowercased().hasSuffix(".git") { name.removeLast(4) }
        guard !name.isEmpty, name != ".", name != "..",
              name.count <= maxNameLength,
              !name.contains("@") else { return nil }
        return name
    }
}
