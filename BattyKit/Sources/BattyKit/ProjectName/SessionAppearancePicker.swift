// SessionAppearancePicker.swift

import Foundation

/// What the model is told when a Session settles in a project folder.
/// `repositoryName` is only ever the parsed name, never a remote URL.
public struct SessionAppearanceRequest: Sendable, Equatable {
    public let path: String
    public let availableColors: [SessionColor]
    public let usedSymbols: Set<ProjectSymbol>
    public let repositoryName: String?

    public init(path: String, availableColors: [SessionColor], usedSymbols: Set<ProjectSymbol>, repositoryName: String?) {
        self.path = path
        self.availableColors = availableColors
        self.usedSymbols = usedSymbols
        self.repositoryName = repositoryName
    }
}

public struct SessionAppearanceSuggestion: Sendable, Equatable {
    public let color: SessionColor?
    public let symbol: SessionSymbolSuggestion?

    public init(color: SessionColor?, symbol: SessionSymbolSuggestion?) {
        self.color = color
        self.symbol = symbol
    }
}

/// Chooses a color and symbol for a settled Session. `nil` means the model
/// is unavailable, failed or was cancelled: the Session stays as it is.
public protocol SessionAppearanceSuggesting: AnyObject {
    func suggestAppearance(_ request: SessionAppearanceRequest) async -> SessionAppearanceSuggestion?
}

/// The deterministic half of the settle pick: Batty, not the model,
/// enforces color uniqueness.
enum SessionAppearancePicker {
    /// What another open Session draws in place of the dot.
    struct SymbolShown: Equatable {
        var projectSymbol: ProjectSymbol?
        var projectSymbolName: String?
        var sessionSymbolName: String?
    }

    /// The colors with the lowest count among the other open Sessions, in
    /// palette order: the unused ones, or every least-used one once all
    /// ten are taken.
    static func availableColors(otherSessionColorIndices: [Int]) -> [SessionColor] {
        var counts = [Int](repeating: 0, count: SessionColor.allCases.count)
        for index in otherSessionColorIndices where counts.indices.contains(index) {
            counts[index] += 1
        }
        guard let lowest = counts.min() else { return [] }
        return SessionColor.allCases.filter { counts[$0.rawValue] == lowest }
    }

    static func usedSymbols(otherSessions: [SymbolShown]) -> Set<ProjectSymbol> {
        var used = Set<ProjectSymbol>()
        for shown in otherSessions {
            if let name = shown.projectSymbolName {
                if let symbol = ProjectSymbol.curated(systemName: name) { used.insert(symbol) }
            } else if let symbol = shown.projectSymbol {
                used.insert(symbol)
            } else if let name = shown.sessionSymbolName, let symbol = ProjectSymbol.curated(systemName: name) {
                used.insert(symbol)
            }
        }
        return used
    }

    static func resolveColor(_ suggested: SessionColor?, available: [SessionColor]) -> SessionColor? {
        if let suggested, available.contains(suggested) { return suggested }
        return available.first
    }

    /// Relevance wins over uniqueness: #0725's gate decides, and a symbol
    /// another Session already shows is still accepted.
    static func acceptSymbol(_ suggestion: SessionSymbolSuggestion?, ruleID: String?) -> ProjectSymbol? {
        SessionSymbolConfidence.accept(suggestion, ruleID: ruleID)
    }
}
