// RemoteTargetOption.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore

/// `--on`: which Batty a verb uses in a remote terminal.
enum RemoteTargetOption: String, ExpressibleByArgument, CaseIterable {
    /// The one showing the terminal.
    case client
    /// The one on the server the terminal runs on.
    case host

    nonisolated static let key = "on"
    nonisolated static let help = "Only in a remote terminal: which Batty to use. client (the default) is the one showing the terminal\(RemoteVerbTable.channelIsBuilt ? "" : ", which this command can't reach yet"); host is the one on the server the terminal runs on, which is never started for you."

    nonisolated static func schemaProperties(flags: FeatureFlags) -> [String: CapabilitiesPropertyPayload] {
        guard flags.listsRemoteCLI else { return [:] }
        return [key: CapabilitiesPropertyPayload(cliKind: .option, names: ["--on"], type: "string", description: help, required: false, enumValues: allCases.map(\.rawValue))]
    }
}

/// A command that takes `--on`. Only `RemoteTerminalRouter` reads it.
protocol RemoteTargetCommand {
    nonisolated var on: RemoteTargetOption? { get }
}

extension CapabilitiesInputSchemaPayload {
    /// Adds `--on` in builds that list the remote verbs.
    nonisolated func addingRemoteTarget(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(
            properties: properties.merging(RemoteTargetOption.schemaProperties(flags: flags)) { current, _ in current },
            required: required, conflicts: conflicts)
    }
}
