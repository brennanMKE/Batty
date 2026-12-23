// SessionAppearanceSuggester.swift

import Foundation
import OSLog
#if canImport(FoundationModels)
import FoundationModels
#endif

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "SessionAppearanceSuggester")

#if canImport(FoundationModels)

/// Mirrors `SessionColor`'s case names; never reorder independently of it.
@available(macOS 26.0, *)
@Generable
nonisolated enum ColorChoice: String, CaseIterable {
    case blue
    case orange
    case green
    case pink
    case teal
    case red
    case violet
    case amber
    case cyan
    case brown
}

@available(macOS 26.0, *)
@Generable
nonisolated struct AppearanceAnswer {
    @Guide(description: "A color from the allowed list that suits the project")
    let color: ColorChoice
    @Guide(description: "The symbol that best fits what the folder is, or none when nothing clearly fits")
    let symbol: SymbolChoice
    @Guide(description: "How certain the symbol fits: high only when certain")
    let confidence: SymbolConfidenceChoice
}

#endif

/// On-device FoundationModels-backed color and symbol chooser for a
/// settled Session. Requires macOS 26+ and an available system language
/// model, checked on every call. Batty, not the model, keeps the color
/// unique, so an answer outside the allowed list is replaced by the caller.
public final class FoundationModelsAppearanceSuggester: SessionAppearanceSuggesting {
    static let instructions = """
        You choose a color and an icon for a terminal session, based on the \
        folder the user is working in. You are given the folder path, a \
        listing of its top-level entries, sometimes the repository name, the \
        colors you may use, and the icons other sessions already show. You \
        may call readFile on at most 2-3 promising entries (README, manifest) \
        to learn what the folder is. Pick a color from the allowed list that \
        suits the project, for example its language or purpose. Pick the icon \
        that best fits what the folder is; prefer one no other session shows \
        when it fits as well. Answer none for the icon when nothing clearly \
        fits. Rate confidence honestly: high only when you are certain.
        """

    public static func makeIfAvailable(folders: LocalFolders) -> SessionAppearanceSuggesting? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return FoundationModelsAppearanceSuggester(folders: folders)
        }
        #endif
        return nil
    }

    private let folders: LocalFolders

    public init(folders: LocalFolders) {
        self.folders = folders
    }

    static func colorName(_ color: SessionColor) -> String {
        String(describing: color)
    }

    static func color(named name: String) -> SessionColor? {
        SessionColor.allCases.first { colorName($0) == name }
    }

    static func promptLines(for request: SessionAppearanceRequest, listing: [String]) -> [String] {
        var lines = ["Folder path: \(request.path)"]
        if !listing.isEmpty {
            lines.append("Top-level contents: \(listing.joined(separator: ", "))")
        }
        if let name = request.repositoryName {
            lines.append("Repository name: \(name)")
        }
        lines.append("Colors you may use: \(request.availableColors.map(colorName).joined(separator: ", "))")
        if !request.usedSymbols.isEmpty {
            let used = request.usedSymbols.map(\.rawValue).sorted()
            lines.append("Symbols other sessions already show (prefer a different one if it fits as well): \(used.joined(separator: ", "))")
        }
        lines.append("Choose the color and the symbol for this session.")
        return lines
    }

    public func suggestAppearance(_ request: SessionAppearanceRequest) async -> SessionAppearanceSuggestion? {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return nil }
        guard case .available = SystemLanguageModel.default.availability else {
            logger.info("system language model unavailable; skipping session color and symbol")
            return nil
        }
        let path = request.path
        guard let listing = await folders.promptListing(of: path) else { return nil }
        let session = LanguageModelSession(
            tools: [ReadFileTool(folderPath: path, allowedNames: Set(listing.entries), folders: folders)],
            instructions: Self.instructions
        )
        let prompt = Self.promptLines(for: request, listing: listing.lines).joined(separator: "\n")
        let start = Date()
        let answer: AppearanceAnswer
        do {
            answer = try await session.respond(to: prompt, generating: AppearanceAnswer.self).content
        } catch is CancellationError {
            return nil
        } catch {
            logger.error("session color and symbol suggestion failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let elapsed = Date().timeIntervalSince(start)
        let confidence = SymbolConfidence(rawValue: answer.confidence.rawValue) ?? .low
        logger.info("appearance: color \(answer.color.rawValue, privacy: .public), symbol \(answer.symbol.rawValue, privacy: .public) (\(confidence.rawValue, privacy: .public)) (\(elapsed, format: .fixed(precision: 1))s)")
        return SessionAppearanceSuggestion(
            color: Self.color(named: answer.color.rawValue),
            symbol: SessionSymbolSuggestion.make(choiceName: answer.symbol.rawValue, confidence: confidence)
        )
        #else
        return nil
        #endif
    }
}
