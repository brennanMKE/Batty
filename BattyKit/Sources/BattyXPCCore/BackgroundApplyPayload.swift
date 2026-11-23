// BackgroundApplyPayload.swift

import Foundation

/// Request/reply payloads for the `backgroundApply` XPC verb (#0703).


public nonisolated struct BackgroundApplyRequest: Codable, Sendable, Equatable {
    /// A hosted image may need a download.
    public static let timeoutSeconds = 90

    /// `.session(nil)` means the app uses its focused Session.
    public enum Level: Codable, Sendable, Equatable {
        case session(UUID?)
        case pane(UUID)
        case tab(UUID)
    }

    public let level: Level
    public let source: ProjectWriteRequest.BackgroundChoice?
    public let imageOpacityPercent: Int?
    public let terminalOpacityPercent: Int?

    public init(level: Level, source: ProjectWriteRequest.BackgroundChoice? = nil, imageOpacityPercent: Int? = nil, terminalOpacityPercent: Int? = nil) {
        self.level = level
        self.source = source
        self.imageOpacityPercent = imageOpacityPercent
        self.terminalOpacityPercent = terminalOpacityPercent
    }
}

public nonisolated struct BackgroundApplyReply: Codable, Sendable, Equatable {
    /// `session`, `pane` or `tab`.
    public let level: String
    public let id: UUID
    public let imagePath: String?
    public let imageOpacityPercent: Int?
    public let terminalOpacityPercent: Int?
    /// True when the level has no background of its own.
    public let followsNextLevel: Bool

    public init(level: String, id: UUID, imagePath: String? = nil, imageOpacityPercent: Int? = nil, terminalOpacityPercent: Int? = nil, followsNextLevel: Bool = false) {
        self.level = level
        self.id = id
        self.imagePath = imagePath
        self.imageOpacityPercent = imageOpacityPercent
        self.terminalOpacityPercent = terminalOpacityPercent
        self.followsNextLevel = followsNextLevel
    }
}
