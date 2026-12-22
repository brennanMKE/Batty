// TabTitleFormatter.swift

import Foundation

public enum TabTitleFormatter {
    public static func chipTitle(for tab: TabRuntime, fallback: String? = nil, usesSuggestedName: Bool = true) -> String {
        let resolvedFallback = fallback ?? String(localized: "Tab")
        if let override = tab.titleOverride, !override.isEmpty {
            return override
        }
        if let name = tab.remote?.agent?.name {
            return name
        }
        if let description = tab.remote?.terminalDescription {
            return description
        }
        // `tab.workingDirectory` and `tab.terminalTitle`, not `tab.terminal.*`
        // — the `terminal` values are Combine-backed and invisible to
        // Observation, which left this chip stale after `cd` (#0260) and
        // after an OSC 2 title change (#0563). A remote Tab's folder and
        // title fall back to what its server reports, read from the
        // `@Observable` `RemoteTabModel`, and are never compared with this
        // Mac's home or looked up on this Mac's filesystem.
        let remote = tab.remote
        let remoteFolder = remote.flatMap { _ in nonEmpty(tab.workingDirectory) ?? nonEmpty(tab.remote?.metadata?.workingDirectory) }
        if let remote {
            if let remoteFolder, remoteFolder == "~" || (remote.home != nil && remoteFolder == remote.home) {
                return "~"
            }
        } else if let cwd = tab.workingDirectory {
            if cwd == NSHomeDirectory() || cwd == "~" {
                return "~"
            }
        }
        if let running = tab.runningCommandDisplayName, !running.isEmpty {
            return running
        }
        if let remote {
            if let stripped = stripShellPromptPrefix(tab.terminalTitle) ?? stripShellPromptPrefix(remote.metadata?.title ?? ""),
               !stripped.isEmpty {
                return RemoteHome.displayName(for: stripped, home: remote.home)
            }
        } else if let stripped = stripShellPromptPrefix(tab.terminalTitle), !stripped.isEmpty {
            return prettifyPath(stripped)
        }
        // AI-suggested name (Apple Intelligence, gated by the auto-name
        // setting — see AppStateStore.updateTabAutoName(for:)) takes the
        // slot the project-name/prettified-path fallback used to own
        // outright; a live title or running command is still more specific
        // and wins above.
        if usesSuggestedName, let aiName = tab.aiSuggestedName, !aiName.isEmpty {
            return aiName
        }
        if let remote {
            if let remoteFolder {
                return RemoteHome.displayName(for: remoteFolder, home: remote.home)
            }
        } else if let cwd = tab.workingDirectory, !cwd.isEmpty {
            if let projectName = ProjectNameResolver.shared.resolve(at: cwd), !projectName.isEmpty {
                return projectName
            }
            return prettifyPath(cwd)
        }
        return resolvedFallback
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// Strips the leading `user@host:` prefix when present, leaving whatever
    /// the shell encoded as the rest of the OSC title. Default shells emit
    /// `user@host:cwd` for the window title; the cwd portion is what
    /// distinguishes tabs in a row.
    ///
    /// Returns the trimmed input as-is when no `user@host:` prefix is
    /// detected (so a custom title like `vim - file.txt` is preserved).
    /// Returns `nil` for empty/whitespace input.
    static func stripShellPromptPrefix(_ title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let colonIdx = trimmed.firstIndex(of: ":"),
           trimmed[..<colonIdx].contains("@") {
            let rest = trimmed[trimmed.index(after: colonIdx)...]
                .trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? nil : rest
        }
        return trimmed
    }

    /// Compact display for a path-like string: collapses `$HOME` (or a
    /// literal `~`) to `~`; returns the basename for deeper paths. Plain
    /// strings without slashes pass through unchanged.
    static func prettifyPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home || path == "~" { return "~" }
        if path == "/" { return "/" }
        if path.hasPrefix(home + "/") {
            let basename = URL(fileURLWithPath: path).lastPathComponent
            return basename.isEmpty ? "~" : basename
        }
        if path.hasPrefix("~/") {
            let basename = (path as NSString).lastPathComponent
            return basename.isEmpty ? "~" : basename
        }
        let basename = URL(fileURLWithPath: path).lastPathComponent
        return basename.isEmpty ? path : basename
    }
}
