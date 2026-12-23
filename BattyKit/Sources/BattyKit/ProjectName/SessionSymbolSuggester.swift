// SessionSymbolSuggester.swift

import Foundation
import OSLog
#if canImport(FoundationModels)
import FoundationModels
#endif

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "SessionSymbolSuggester")

public enum SymbolConfidence: String, Sendable {
    case high, medium, low
}

public struct SessionSymbolSuggestion: Equatable, Sendable {
    public let symbol: ProjectSymbol
    public let confidence: SymbolConfidence

    public init(symbol: ProjectSymbol, confidence: SymbolConfidence) {
        self.symbol = symbol
        self.confidence = confidence
    }

    /// Maps a model choice (a `ProjectSymbol` case name, or `none`) to a
    /// suggestion. `none` and unknown names give `nil`.
    public static func make(choiceName: String, confidence: SymbolConfidence) -> SessionSymbolSuggestion? {
        guard let symbol = ProjectSymbol(rawValue: choiceName) else { return nil }
        return SessionSymbolSuggestion(symbol: symbol, confidence: confidence)
    }
}

/// Chooses a curated symbol for a working directory. `nil` means no fit,
/// model unavailable, or failure. Implementations never throw.
public protocol SessionSymbolSuggesting: AnyObject {
    func suggestSymbol(forPath path: String) async -> SessionSymbolSuggestion?
}

/// The agreement gate. Foundation Models reports no calibrated probability,
/// so a pick counts as high-confidence only when it agrees with the
/// ecosystem detected from project files, or, with no ecosystem opinion,
/// when the model itself claims `high`.
enum SessionSymbolConfidence {
    static let table: [String: Set<ProjectSymbol>] = [
        "swift-xcode": [.macApp, .iPhoneApp],
        "swift-spm": [.package, .terminal, .code],
        "rust": [.hammer, .terminal, .tools, .package],
        "node": [.web, .server, .package],
        "deno": [.web, .server],
        "go": [.server, .terminal, .cloud],
        "python-pep621": [.code, .package, .ai, .model, .chart],
        "ruby-gem": [.package, .web],
        "dart-flutter": [.iPhoneApp],
        "julia": [.chart, .learning],
        "elixir": [.server, .web],
        "cmake": [.chip, .hammer, .tools],
    ]

    static func accept(_ suggestion: SessionSymbolSuggestion?, ruleID: String?) -> ProjectSymbol? {
        guard let suggestion, suggestion.confidence != .low else { return nil }
        if let ruleID, let allowed = table[ruleID] {
            return allowed.contains(suggestion.symbol) ? suggestion.symbol : nil
        }
        return suggestion.confidence == .high ? suggestion.symbol : nil
    }

    nonisolated static func hasProjectSignal(ruleID: String?, entries: [String]) -> Bool {
        if ruleID != nil { return true }
        return entries.contains(".git") && entries.contains { $0.lowercased().hasPrefix("readme") }
    }
}

#if canImport(FoundationModels)

@available(macOS 26.0, *)
@Generable
nonisolated enum SymbolChoice: String, CaseIterable {
    case folder
    case terminal
    case code
    case hammer
    case tools
    case package
    case branch
    case checklist
    case `extension`
    case macApp
    case iPhoneApp
    case web
    case server
    case cloud
    case network
    case security
    case link
    case qrCode
    case chip
    case wireless
    case light
    case home
    case art
    case grid
    case craft
    case video
    case game
    case document
    case learning
    case chart
    case calendar
    case social
    case community
    case ai
    case model
    case map
    case music
    case none
}

@available(macOS 26.0, *)
@Generable
nonisolated enum SymbolConfidenceChoice: String {
    case high, medium, low
}

@available(macOS 26.0, *)
@Generable
nonisolated struct SymbolAnswer {
    @Guide(description: "The symbol that best fits what the folder is, or none when nothing clearly fits")
    let symbol: SymbolChoice
    @Guide(description: "How certain the symbol fits: high only when certain")
    let confidence: SymbolConfidenceChoice
}

#endif

/// On-device FoundationModels-backed symbol chooser. Requires macOS 26+ and
/// an available system language model, checked on every call.
public final class FoundationModelsSymbolSuggester: SessionSymbolSuggesting {
    static let instructions = """
        You choose an icon for a terminal session from a fixed list, based on \
        the folder the user is working in. You are given the folder path and a \
        listing of its top-level entries. You may call readFile on at most 2-3 \
        promising entries (README, manifest) to learn what the folder is. Pick \
        the symbol that best fits what the folder is. Answer none when nothing \
        clearly fits. Rate confidence honestly: high only when you are certain.
        """

    public static func makeIfAvailable(folders: LocalFolders) -> SessionSymbolSuggesting? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return FoundationModelsSymbolSuggester(folders: folders)
        }
        #endif
        return nil
    }

    private let folders: LocalFolders

    public init(folders: LocalFolders) {
        self.folders = folders
    }

    public func suggestSymbol(forPath path: String) async -> SessionSymbolSuggestion? {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return nil }
        guard case .available = SystemLanguageModel.default.availability else {
            logger.info("system language model unavailable; skipping AI session symbol")
            return nil
        }
        guard let listing = await folders.promptListing(of: path) else { return nil }
        let session = LanguageModelSession(
            tools: [ReadFileTool(folderPath: path, allowedNames: Set(listing.entries), folders: folders)],
            instructions: Self.instructions
        )
        var lines = ["Folder path: \(path)"]
        if !listing.lines.isEmpty {
            lines.append("Top-level contents: \(listing.lines.joined(separator: ", "))")
        }
        lines.append("Choose the symbol for this session, or none.")
        let start = Date()
        let answer: SymbolAnswer
        do {
            answer = try await session.respond(to: lines.joined(separator: "\n"), generating: SymbolAnswer.self).content
        } catch is CancellationError {
            return nil
        } catch {
            logger.error("session symbol suggestion failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let elapsed = Date().timeIntervalSince(start)
        let confidence = SymbolConfidence(rawValue: answer.confidence.rawValue) ?? .low
        logger.info("symbol for \(path, privacy: .public): \(answer.symbol.rawValue, privacy: .public) (\(confidence.rawValue, privacy: .public)) (\(elapsed, format: .fixed(precision: 1))s)")
        return SessionSymbolSuggestion.make(choiceName: answer.symbol.rawValue, confidence: confidence)
        #else
        return nil
        #endif
    }
}
