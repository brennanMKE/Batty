// RemoteAgentLabels.swift

import BelfryProtocol
import Foundation

/// An agent terminal's name, reason and agent, from the Belfry labels
/// `batty remote open --name` writes at create. Labels can't change after
/// create, so these are fixed for the terminal's life.
public nonisolated struct RemoteAgentLabels: Sendable, Equatable {
    public static let nameKey = "batty.name"
    public static let reasonKey = "batty.reason"
    public static let agentKey = "batty.agent"
    public static let defaultAgent = "agent"
    static let maximumNameLength = 64
    /// Belfry's label value limit, in UTF-8 bytes.
    static let maximumNameBytes = 256
    static let maximumReasonBytes = 256
    static let maximumAgentLength = 32

    public var name: String
    public var reason: String?
    public var agent: String
    /// Only the creator may control it.
    public var creatorOnly: Bool

    public init(name: String, reason: String? = nil, agent: String = Self.defaultAgent, creatorOnly: Bool = false) {
        self.name = name
        self.reason = reason
        self.agent = agent
        self.creatorOnly = creatorOnly
    }

    /// Nil unless the labels carry `batty.agent` and a non-empty `batty.name`.
    public static func of(_ info: TerminalInfo) -> RemoteAgentLabels? {
        of(labels: info.labels, controllerPolicy: info.controllerPolicy)
    }

    static func of(labels: [String: String], controllerPolicy: ControllerPolicy) -> RemoteAgentLabels? {
        guard let agent = labels[agentKey], !agent.isEmpty,
              let name = trimmed(labels[nameKey].map(strippingControls)) else { return nil }
        let reason = trimmed(labels[reasonKey].map(strippingControls))
        return RemoteAgentLabels(name: name, reason: reason, agent: agent, creatorOnly: controllerPolicy == .creatorOnly)
    }

    /// The labels for a create; the values must already be normalized.
    static func createLabels(name: String, reason: String?, agent: String) -> [String: String] {
        var labels = [nameKey: name, agentKey: agent]
        if let reason, !reason.isEmpty { labels[reasonKey] = reason }
        return labels
    }

    /// Trimmed; nil when empty.
    static func trimmed(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    /// Without C0 and C1 controls, DEL and bidi controls, which could
    /// reorder or hide text in a Tab's title; a tab becomes a space.
    static func strippingControls(_ value: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x09: scalars.append(" ")
            case 0x00...0x1F, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069: continue
            default: scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    /// The first line without control characters, cut to the label value
    /// limit on a character boundary.
    static func normalizedReason(_ reason: String) -> String? {
        let firstLine = reason.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        var result = ""
        var bytes = 0
        for character in strippingControls(firstLine).trimmingCharacters(in: .whitespaces) {
            let size = String(character).utf8.count
            if bytes + size > maximumReasonBytes { break }
            result.append(character)
            bytes += size
        }
        return trimmed(result)
    }

    /// Lowercased `[a-z0-9._-]`, at most 32 characters; `agent` when nothing
    /// is left. A tight alphabet keeps the value from posing as a sentence
    /// in the UI.
    static func normalizedAgent(_ agent: String?) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._-")
        let kept = String((agent ?? "").lowercased().filter { allowed.contains($0) }.prefix(maximumAgentLength))
        return kept.isEmpty ? defaultAgent : kept
    }
}

/// Who may type into an agent terminal on this Mac, where the agent and the
/// person share one Belfry device.
public nonisolated enum RemoteInputOwner: Sendable, Equatable {
    case agent
    case person
}
