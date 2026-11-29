// SessionEditPayload.swift

import Foundation

/// Request/reply payloads for the `sessionRename` and `sessionSet` XPC
/// verbs (#0703). A nil `sessionID` means the CLI's `--session` →
/// `BATTY_SESSION_ID` chain came up empty; the app uses its focused Session.


/// A nil `name` resets the Session to its automatic name.
public nonisolated struct SessionRenameRequest: Codable, Sendable, Equatable {
    public let sessionID: UUID?
    public let name: String?

    public init(sessionID: UUID? = nil, name: String? = nil) {
        self.sessionID = sessionID
        self.name = name
    }
}

/// `symbol` is a `ProjectVocabulary.symbolNames` name; `symbolName` is any
/// SF Symbol name. At most one of `symbol`, `symbolName` and `resetSymbol`.
public nonisolated struct SessionSetRequest: Codable, Sendable, Equatable {
    public let sessionID: UUID?
    public let color: String?
    public let resetColor: Bool
    public let theme: String?
    public let darkTheme: String?
    public let lightTheme: String?
    public let clearTheme: Bool
    public let symbol: String?
    public let symbolName: String?
    public let resetSymbol: Bool

    public init(sessionID: UUID? = nil, color: String? = nil, resetColor: Bool = false, theme: String? = nil, darkTheme: String? = nil, lightTheme: String? = nil, clearTheme: Bool = false, symbol: String? = nil, symbolName: String? = nil, resetSymbol: Bool = false) {
        self.sessionID = sessionID
        self.color = color
        self.resetColor = resetColor
        self.theme = theme
        self.darkTheme = darkTheme
        self.lightTheme = lightTheme
        self.clearTheme = clearTheme
        self.symbol = symbol
        self.symbolName = symbolName
        self.resetSymbol = resetSymbol
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID, color, resetColor, theme, darkTheme, lightTheme, clearTheme, symbol, symbolName, resetSymbol
    }

    /// The symbol keys are decoded if present so a request from a CLI that
    /// predates them still decodes.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decodeIfPresent(UUID.self, forKey: .sessionID)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        resetColor = try c.decode(Bool.self, forKey: .resetColor)
        theme = try c.decodeIfPresent(String.self, forKey: .theme)
        darkTheme = try c.decodeIfPresent(String.self, forKey: .darkTheme)
        lightTheme = try c.decodeIfPresent(String.self, forKey: .lightTheme)
        clearTheme = try c.decode(Bool.self, forKey: .clearTheme)
        symbol = try c.decodeIfPresent(String.self, forKey: .symbol)
        symbolName = try c.decodeIfPresent(String.self, forKey: .symbolName)
        resetSymbol = try c.decodeIfPresent(Bool.self, forKey: .resetSymbol) ?? false
    }
}

/// `color` is a `ProjectVocabulary.colorNames` name.
public nonisolated struct SessionEditReply: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let title: String
    /// Same value as `title`, under the key `list` uses for a Session.
    public let name: String
    public let color: String
    public let themeDark: String?
    public let themeLight: String?
    /// The `ProjectVocabulary.symbolNames` name whose SF Symbol is
    /// `symbolName`; nil when `symbolName` is not a curated one.
    public let symbol: String?
    /// The SF Symbol the row draws: the Session's own, or its Project's.
    /// Unlike `ProjectLookPayload.symbolName`, this is set for a curated
    /// symbol too, not only a custom override.
    public let symbolName: String?

    public init(sessionID: UUID, title: String, color: String, themeDark: String? = nil, themeLight: String? = nil, symbol: String? = nil, symbolName: String? = nil) {
        self.sessionID = sessionID
        self.title = title
        self.name = title
        self.color = color
        self.themeDark = themeDark
        self.themeLight = themeLight
        self.symbol = symbol
        self.symbolName = symbolName
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID, title, name, color, themeDark, themeLight, symbol, symbolName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decode(UUID.self, forKey: .sessionID)
        title = try c.decode(String.self, forKey: .title)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? title
        color = try c.decode(String.self, forKey: .color)
        themeDark = try c.decodeIfPresent(String.self, forKey: .themeDark)
        themeLight = try c.decodeIfPresent(String.self, forKey: .themeLight)
        symbol = try c.decodeIfPresent(String.self, forKey: .symbol)
        symbolName = try c.decodeIfPresent(String.self, forKey: .symbolName)
    }
}
