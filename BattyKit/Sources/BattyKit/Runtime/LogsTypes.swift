// LogsTypes.swift

import BelfryProtocol
import Foundation

/// The least severe level a Logs Pane asks `log` for, as the picker offers it.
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

    var belfryLevel: BelfryProtocol.LogLevel {
        BelfryProtocol.LogLevel(rawValue: rawValue)
    }
}

/// What a Logs Pane streams: a `log` predicate and the least severe level.
nonisolated public struct LogsStreamSettings: Equatable, Sendable {
    public var predicate: String
    public var level: LogsQueryLevel

    public init(predicate: String, level: LogsQueryLevel = .default) {
        self.predicate = predicate
        self.level = level
    }

    /// Whether the predicate is empty or blank, so the Pane waits for one instead of streaming.
    public var isPredicateBlank: Bool {
        predicate.allSatisfy(\.isWhitespace)
    }
}

/// One log record as a Logs Pane shows it. Batty's own type, so a remote source can map its wire
/// type onto the same view state.
nonisolated public struct LogsEntry: Equatable, Sendable {
    public var time: Date
    /// Lowercased, as received (`default`, `info`, `debug`, `error`, `fault`).
    public var level: String
    public var subsystem: String?
    public var category: String?
    public var process: String
    public var pid: Int32
    public var message: String
    public var messageTruncated: Bool

    public init(
        time: Date,
        level: String,
        subsystem: String? = nil,
        category: String? = nil,
        process: String,
        pid: Int32,
        message: String,
        messageTruncated: Bool = false
    ) {
        self.time = time
        self.level = level
        self.subsystem = subsystem
        self.category = category
        self.process = process
        self.pid = pid
        self.message = message
        self.messageTruncated = messageTruncated
    }

    public init(_ record: BelfryProtocol.LogRecord) {
        self.init(
            time: record.time.date,
            level: record.level.rawValue.lowercased(),
            subsystem: record.subsystem,
            category: record.category,
            process: record.process,
            pid: record.pid,
            message: record.message,
            messageTruncated: record.messageTruncated ?? false
        )
    }
}

/// One row of a Logs Pane: a record, or a marker for records it doesn't show.
nonisolated public struct LogsRow: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case record(LogsEntry)
        /// This many records were dropped because the Pane couldn't keep up.
        case skipped(UInt64)
        /// The stream was paused while the Pane was hidden; records in between aren't shown.
        case gap
        /// The connection to the server dropped and came back; records in between aren't shown.
        case disconnected
    }

    /// A monotonic sequence number, unique for the life of the Pane.
    public let id: UInt64
    public let kind: Kind
}

/// What a `LogsSource` delivers, always on the main actor. A remote source delivers one `.batch`
/// per server batch, which Belfry paces at most every 100 ms and the gateway bounds by dropping
/// the oldest; it has no flush timer of its own.
nonisolated public enum LogsSourceEvent: Equatable, Sendable {
    /// The source's `log` accepted the query and is streaming.
    case started
    /// Records since the last batch, oldest first, and how many were dropped before them. A remote
    /// source's count includes records the server dropped while the stream was paused.
    case batch(entries: [LogsEntry], dropped: UInt64)
    /// A remote source's connection came back after it dropped; a `.started` follows.
    case reconnected
    /// The query was refused before streaming: by validation, or by `log` itself, with its message.
    case refused(message: String)
    /// The stream ended after it started, or `log` exited cleanly before it did.
    case ended(message: String)
}

/// What the Logs Pane's status line shows.
nonisolated public enum LogsPaneStatus: Equatable, Sendable {
    /// No predicate yet.
    case idle
    /// The predicate fails Batty's own checks; `log` wasn't run.
    case invalid(String)
    case starting
    case streaming
    /// `log` refused the predicate, with its own message.
    case refused(String)
    case ended(String)
    case paused
}

/// The checks Batty makes before running `log`, the same rule a Belfry server applies: an empty
/// or blank predicate, one over 2,048 bytes, or one holding a NUL is refused, and `debug` needs a
/// predicate naming a process or subsystem. Batty never builds an `NSPredicate` from user text;
/// `log` validates the predicate itself.
public enum LogsQueryValidation {
    nonisolated public static func error(for settings: LogsStreamSettings) -> String? {
        let params = BelfryProtocol.LogStreamParams(
            query: .predicate(settings.predicate),
            level: settings.level.belfryLevel
        )
        return params.validationError(dialect: BelfryProtocol.LogDialect.macOS)?.message
    }
}
