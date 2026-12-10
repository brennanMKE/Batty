// LogsQueryLevel.swift

/// The least severe level a Logs Pane asks `log` for, as the picker offers it. Lives here so the
/// `batty` CLI's `pane split --level` and the app share one vocabulary.
nonisolated public enum LogsQueryLevel: String, CaseIterable, Codable, Sendable {
    case `default`
    case info
    case debug

    public var displayName: String {
        switch self {
        case .default: "Default"
        case .info: "Info"
        case .debug: "Debug"
        }
    }
}
