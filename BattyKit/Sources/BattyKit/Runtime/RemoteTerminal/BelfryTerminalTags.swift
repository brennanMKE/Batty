// BelfryTerminalTags.swift

import BattyXPCCore
import BelfryProtocol
import Foundation

/// The `client` name and tags Batty sends when it creates a Belfry terminal.
/// Every create path builds them here, so no free text a user typed can make
/// a create fail: a tag that breaks Belfry's rules is dropped, never sent.
public nonisolated enum BelfryTerminalTags {
    public static let agentTag = "agent"
    public static let projectPrefix = "project."
    public static let maximumSlugBytes = 56

    /// `batty` for Prod, `batty-beta` for Beta: the CLI's name for the variant.
    public static func clientName(for variant: ServiceNames.Variant) -> String {
        variant.cliCommandName
    }

    public static let currentClientName: String = clientName(
        for: ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod)

    /// `agent`, plus `agent.<agent>` unless `agent` is the default agent name
    /// (an `agent.agent` tag says nothing).
    public static func agent(_ agent: String) -> [String] {
        if agent == RemoteAgentLabels.defaultAgent { return sanitized([agentTag]) }
        return sanitized([agentTag, "\(agentTag).\(agent)"])
    }

    /// The Project's name lowercased, each run of characters outside
    /// `[a-z0-9]` as one `-`, trimmed of `-`, at most 56 bytes; nil when
    /// nothing usable is left. Non-ASCII letters count as "other".
    public static func projectSlug(_ name: String) -> String? {
        var slug = ""
        var pendingDash = false
        for scalar in name.lowercased().unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
                if pendingDash, !slug.isEmpty { slug.append("-") }
                pendingDash = false
                slug.unicodeScalars.append(scalar)
            } else {
                pendingDash = true
            }
        }
        if slug.utf8.count > maximumSlugBytes {
            slug = String(slug.prefix(maximumSlugBytes))
            while slug.hasSuffix("-") { slug.removeLast() }
        }
        return slug.isEmpty ? nil : slug
    }

    public static func project(named name: String) -> [String] {
        guard let slug = projectSlug(name) else { return [] }
        return sanitized([projectPrefix + slug])
    }

    /// Why the tags a person typed can't be sent beside the tags Batty adds
    /// (`own`), or nil. Batty's tags count toward the 32-tag limit, so a
    /// tag past it is refused rather than dropped.
    public static func problem(userTags: [String], adding own: [String]) -> String? {
        TerminalTags.problem(with: own + userTags)
    }

    /// `own` and `user` as one tag set; call only after `problem` is nil.
    public static func withUserTags(_ own: [String], _ user: [String]) -> [String] {
        TerminalTags.normalized(own + user)
    }

    /// Drops tags that break Belfry's rules, then unique, sorted, at most 32.
    public static func sanitized(_ tags: some Sequence<String>) -> [String] {
        Array(TerminalTags.normalized(tags.filter(TerminalTags.isValid)).prefix(TerminalTags.maxCount))
    }
}
