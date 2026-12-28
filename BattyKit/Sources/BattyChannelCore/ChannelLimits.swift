// ChannelLimits.swift

import Foundation

public nonisolated enum ChannelLimits {
    /// The Belfry request kind that carries this envelope.
    public static let token = "batty/1"
    public static let version = 1

    /// Encoded bytes, each way.
    public static let maxBytes = 16_384
    /// Arrays and objects inside each other. A recursive decoder overflows a 512 KB thread
    /// stack at a few hundred levels, which fit in far fewer than `maxBytes`.
    public static let maxRequestDepth = 8
    public static let maxAnswerDepth = 32
    public static let maxArguments = 32
    public static let maxIgnoredNames = 8

    // Text limits count Unicode scalars: one Character can hold any number of combining marks.
    public static let clientName = 32
    public static let notifyTitle = 200
    public static let notifyBody = 1_000
    public static let projectName = 100
    public static let backgroundName = 128
    public static let sessionName = 100
    public static let tabTitle = 120
    public static let shortTabTitle = 40
    public static let symbolName = 64
    public static let themeName = 128
    /// `#RRGGBB`.
    public static let colorHex = 7
    public static let serverName = 253
    public static let serverFolder = 1_024
    /// Belfry's limit, in bytes there.
    public static let logsPredicate = 2_048
    public static let reminderText = 500
    /// A duration or a time of day.
    public static let reminderTime = 32
    public static let terminalID = 64
    public static let showReason = 200
    /// Terminals in one `terminal.show`, repeats not counted.
    public static let shownTerminals = 8

    /// What `ChannelSession.fitted` leaves for the rest of the answer.
    static let envelopeBytes = 1_024
}
