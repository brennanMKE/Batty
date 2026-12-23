// ProjectNameResolver.swift

import Foundation

/// Names a project from its files. Reads the disk only through the
/// `FolderDisk` it is given, so its caller decides on which thread.
public nonisolated enum ProjectNameResolver {
    /// Main actor for the resource bundle it reads the first time.
    @MainActor public static let shared = Resolver(rules: ProjectNameRules.bundled)

    /// A larger project file isn't read; the next rule is tried.
    static let fileLimit = 1024 * 1024

    public nonisolated final class Resolver: Sendable {
        /// A detect pattern: a whole name, or a prefix and suffix around one
        /// `*`, which is all the bundled rules use.
        private struct Pattern: Sendable {
            let raw: String
            let wildcard: (prefix: String, suffix: String)?

            init(_ raw: String) {
                self.raw = raw
                let parts = raw.split(separator: "*", omittingEmptySubsequences: false)
                wildcard = parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
            }

            func firstMatch(in entries: [String], entrySet: Set<String>) -> String? {
                guard let wildcard else { return entrySet.contains(raw) ? raw : nil }
                let least = wildcard.prefix.utf8.count + wildcard.suffix.utf8.count
                return entries.first {
                    $0.utf8.count >= least
                        && (wildcard.suffix.isEmpty || $0.hasSuffix(wildcard.suffix))
                        && (wildcard.prefix.isEmpty || $0.hasPrefix(wildcard.prefix))
                }
            }
        }

        private struct PreparedRule: Sendable {
            let rule: ProjectNameRules.Rule
            let patterns: [Pattern]
        }

        /// In priority order.
        private let rules: [PreparedRule]

        public init(rules: ProjectNameRules) {
            let byID = Dictionary(uniqueKeysWithValues: rules.rules.map { ($0.id, $0) })
            var seen = Set<String>()
            var ordered: [ProjectNameRules.Rule] = []
            for id in rules.priority {
                if let rule = byID[id], seen.insert(id).inserted { ordered.append(rule) }
            }
            ordered += rules.rules.filter { !seen.contains($0.id) }
            self.rules = ordered.map { PreparedRule(rule: $0, patterns: $0.detect.map(Pattern.init)) }
        }

        /// Everything the folder's files say, from one listing. The name is
        /// the first non-empty one in priority order; the rule is the first
        /// that matches, whether or not it gives a name.
        func resolve(at path: String, disk: FolderDisk) -> FolderNames {
            guard !path.isEmpty, let entries = disk.list(path) else { return FolderNames() }
            let entrySet = Set(entries)
            var names = FolderNames()
            names.isGitWithReadme = SessionSymbolConfidence.hasProjectSignal(ruleID: nil, entries: entries)
            for prepared in rules {
                guard let matchedFile = Self.firstDetectMatch(prepared, entries: entries, entrySet: entrySet) else { continue }
                if names.ruleID == nil { names.ruleID = prepared.rule.id }
                if let name = extract(rule: prepared.rule, folder: path, matchedFile: matchedFile, disk: disk, files: &names.files), !name.isEmpty {
                    names.projectName = name
                    break
                }
            }
            return names
        }

        /// The id of the first rule, in priority order, whose detect
        /// patterns match the entries. Detection only; no extraction.
        func matchedRuleID(entries: [String]) -> String? {
            let entrySet = Set(entries)
            return rules.first {
                Self.firstDetectMatch($0, entries: entries, entrySet: entrySet) != nil
            }?.rule.id
        }

        // MARK: - Internals

        private static func firstDetectMatch(_ prepared: PreparedRule, entries: [String], entrySet: Set<String>) -> String? {
            for pattern in prepared.patterns {
                if let match = pattern.firstMatch(in: entries, entrySet: entrySet) { return match }
            }
            return nil
        }

        /// Only a regular file of a sensible size: a pipe would hold the
        /// thread, and a huge file isn't a project file.
        private func contents(of name: String, in folder: String, disk: FolderDisk, files: inout [String: FolderStamp]) -> Data? {
            let path = (folder as NSString).appendingPathComponent(name)
            guard let stamp = disk.stampIfThere(path) else { return nil }
            files[path] = stamp
            guard stamp.kind == .file, stamp.size <= Int64(ProjectNameResolver.fileLimit) else { return nil }
            return disk.read(path, ProjectNameResolver.fileLimit)
        }

        private func extract(
            rule: ProjectNameRules.Rule,
            folder: String,
            matchedFile: String,
            disk: FolderDisk,
            files: inout [String: FolderStamp]
        ) -> String? {
            switch rule.extract.kind {
            case "json":
                return extractJSON(rule: rule, folder: folder, matchedFile: matchedFile, disk: disk, files: &files)
            case "regex", "toml-regex":
                return extractRegex(rule: rule, folder: folder, matchedFile: matchedFile, disk: disk, files: &files)
            case "directory-basename-of-match":
                return extractBasename(rule: rule, matchedFile: matchedFile)
            default:
                return nil
            }
        }

        private func extractJSON(
            rule: ProjectNameRules.Rule,
            folder: String,
            matchedFile: String,
            disk: FolderDisk,
            files: inout [String: FolderStamp]
        ) -> String? {
            let fileName = rule.extract.file ?? matchedFile
            guard let data = contents(of: fileName, in: folder, disk: disk, files: &files),
                  let any = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            else { return nil }
            guard let path = rule.extract.path, !path.isEmpty else { return nil }
            return value(at: path, in: any)
        }

        private func value(at path: String, in object: Any) -> String? {
            var current: Any? = object
            for component in path.split(separator: ".").map(String.init) {
                guard let dict = current as? [String: Any] else { return nil }
                current = dict[component]
            }
            return current as? String
        }

        private func extractRegex(
            rule: ProjectNameRules.Rule,
            folder: String,
            matchedFile: String,
            disk: FolderDisk,
            files: inout [String: FolderStamp]
        ) -> String? {
            let fileName = rule.extract.file ?? matchedFile
            let resolvedFile: String
            if fileName.contains("*") {
                resolvedFile = matchedFile
            } else {
                resolvedFile = fileName
            }
            guard let data = contents(of: resolvedFile, in: folder, disk: disk, files: &files),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            guard let pattern = rule.extract.pattern, !pattern.isEmpty else { return nil }
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            guard let match = regex.firstMatch(in: text, range: range),
                  match.numberOfRanges >= 2,
                  let capture = Range(match.range(at: 1), in: text)
            else { return nil }
            let raw = String(text[capture])
            return applyTransform(rule.extract.transform, to: raw)
        }

        private func extractBasename(
            rule: ProjectNameRules.Rule,
            matchedFile: String
        ) -> String? {
            if rule.extract.stripExtension == true {
                return (matchedFile as NSString).deletingPathExtension
            }
            return matchedFile
        }

        private func applyTransform(_ transform: String?, to raw: String) -> String? {
            guard let transform else { return raw }
            switch transform {
            case "last-path-segment":
                if let last = raw.split(separator: "/").last {
                    return String(last)
                }
                return raw
            default:
                return raw
            }
        }
    }
}
