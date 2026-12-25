// MissedAlerts.swift

import Foundation

/// What a terminal rang with while no Batty was there to hear it. It keeps the
/// last bell and the last notification, so it stays small however long that was.
public nonisolated struct MissedAlerts: Codable, Sendable, Equatable {
    public struct Notification: Codable, Sendable, Equatable {
        public var title: String
        public var body: String
        public var at: Date

        public init(title: String, body: String, at: Date) {
            self.title = title
            self.body = body
            self.at = at
        }
    }

    public var bellAt: Date?
    public var notification: Notification?

    public init(bellAt: Date? = nil, notification: Notification? = nil) {
        self.bellAt = bellAt
        self.notification = notification
    }

    /// Never throws. This is part of what the helper hands over in an update,
    /// where a failure would cost the user's Sessions.
    public init(from decoder: any Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        bellAt = try? container?.decodeIfPresent(Date.self, forKey: .bellAt)
        notification = try? container?.decodeIfPresent(Notification.self, forKey: .notification)
    }

    public init(_ alert: TerminalAlert, at date: Date) {
        self.init()
        note(alert, at: date)
    }

    public mutating func note(_ alert: TerminalAlert, at date: Date) {
        switch alert {
        case .bell: bellAt = date
        case .notification(let title, let body): notification = Notification(title: title, body: body, at: date)
        }
    }
}
