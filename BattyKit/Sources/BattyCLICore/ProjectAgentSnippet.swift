// ProjectAgentSnippet.swift

import Foundation

/// The short Batty section offered for a project's `AGENTS.md`/`CLAUDE.md`.
/// Variant-neutral, because project files are shared through git.
public nonisolated enum ProjectAgentSnippet {
    public static let beginMarker = "<!-- batty:begin -->"
    public static let endMarker = "<!-- batty:end -->"

    public static let block = """
        \(beginMarker)
        ## Batty

        This project is often worked on inside Batty (macOS terminal multiplexer). When `BATTY_PANE_ID` is set you are in a Batty Pane; drive Batty with `batty` (`batty-beta` in Batty Beta) — run `batty capabilities` first.

        \(AgentContextNote.remoteTerminalGuidance)

        \(AgentContextNote.ruleLines(cliName: "batty").joined(separator: "\n"))
        \(endMarker)
        """

    public enum SnippetError: Error, Equatable, CustomStringConvertible {
        case unmatchedMarker(file: String)
        case notUTF8(file: String)
        case unreadable(file: String, reason: String)

        public var description: String {
            switch self {
            case let .unmatchedMarker(file):
                "\(file) has an unmatched \(beginMarker) / \(endMarker) marker; fix it by hand first"
            case let .notUTF8(file):
                "\(file) isn't UTF-8 text, so it was left untouched; convert it to UTF-8, or add the section by hand"
            case let .unreadable(file, reason):
                "\(file) can't be read, so it was left untouched: \(reason)"
            }
        }
    }

    /// The section for one project file, worked out but not written.
    public struct Change: Sendable {
        /// The file as the project names it, which may be a link.
        public let file: URL
        /// Nil when the file doesn't exist yet.
        public let existing: String?
        public let newText: String
        fileprivate let hasBOM: Bool
        fileprivate let config: AgentConfigFile

        /// Keeps a link, the file's access rights and a UTF-8 BOM.
        public func write() throws {
            try config.write((hasBOM ? AgentConfigFile.utf8BOM : Data()) + Data(newText.utf8))
        }
    }

    public enum SnippetDecision: Sendable, Equatable {
        case write
        case prompt
        case refuse
        case preview
    }

    /// `AGENTS.md` when Claude Code will see it (no `CLAUDE.md`, or one that
    /// imports `@AGENTS.md`); else an existing `CLAUDE.md`; else a new `AGENTS.md`.
    /// Throws for a `CLAUDE.md` that can't be used: which file Claude Code loads is then unknown.
    public static func targetFile(in directory: URL, fileManager: FileManager = .default) throws(SnippetError) -> URL {
        let agents = directory.appending(path: "AGENTS.md", directoryHint: .notDirectory)
        let claude = directory.appending(path: "CLAUDE.md", directoryHint: .notDirectory)
        guard let claudeText = try read(claude).content?.text else { return agents }
        let hasAgents = fileManager.fileExists(atPath: agents.path(percentEncoded: false))
        return hasAgents && claudeText.contains("@AGENTS.md") ? agents : claude
    }

    /// The change for the file `targetFile(in:)` picks in `directory`.
    public static func change(in directory: URL) throws(SnippetError) -> Change {
        let file = try targetFile(in: directory)
        let (config, content) = try read(file)
        let newText = try apply(to: content?.text, file: file.path(percentEncoded: false))
        return Change(file: file, existing: content?.text, newText: newText, hasBOM: content?.hasBOM ?? false, config: config)
    }

    /// The text without its BOM. A NUL means another encoding, such as UTF-16 without a BOM.
    public static func text(from data: Data, file: String) throws(SnippetError) -> (text: String, hasBOM: Bool) {
        let bom = AgentConfigFile.utf8BOM
        let hasBOM = data.starts(with: bom)
        guard !data.contains(0), let text = String(data: hasBOM ? data.dropFirst(bom.count) : data, encoding: .utf8) else {
            throw .notUTF8(file: file)
        }
        return (text, hasBOM)
    }

    private static func read(_ file: URL) throws(SnippetError) -> (config: AgentConfigFile, content: (text: String, hasBOM: Bool)?) {
        let path = file.path(percentEncoded: false)
        let config: AgentConfigFile
        do {
            config = try AgentConfigFile.open(file)
        } catch {
            throw .unreadable(file: path, reason: error.localizedDescription)
        }
        guard let original = config.original else { return (config, nil) }
        return (config, try text(from: original, file: path))
    }

    /// Inserts the block, or replaces the existing one; text outside the markers is kept byte for byte.
    public static func apply(to existing: String?, file: String = "the file") throws(SnippetError) -> String {
        guard let existing, !existing.isEmpty else { return block + "\n" }
        let begins = existing.ranges(of: beginMarker)
        let ends = existing.ranges(of: endMarker)
        if begins.isEmpty && ends.isEmpty {
            let separator = existing.hasSuffix("\n") ? "\n" : "\n\n"
            return existing + separator + block + "\n"
        }
        guard begins.count == 1, ends.count == 1, let begin = begins.first, let end = ends.first, begin.upperBound <= end.lowerBound else {
            throw .unmatchedMarker(file: file)
        }
        var result = existing
        result.replaceSubrange(begin.lowerBound..<end.upperBound, with: block)
        return result
    }

    public static func confirmationRequired(isTTY: Bool, yes: Bool, dryRun: Bool) -> SnippetDecision {
        if dryRun { return .preview }
        if yes { return .write }
        return isTTY ? .prompt : .refuse
    }
}
