// ChannelPane.swift

/// How `batty pane split` marks the terminal it starts on the server, for the Batty showing it.
public nonisolated enum ChannelPane {
    /// The label's name. Its value is a `Kind`.
    public static let label = "batty.pane"

    public enum Kind: String, Sendable {
        /// Runs one command, and ends with it.
        case command
        case shell
    }

    /// The longest command, in Unicode scalars.
    public static let commandLimit = 1_000
}
