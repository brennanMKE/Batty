// SessionSymbolConfidenceTests.swift

import Foundation
import Testing
@testable import BattyKit
#if canImport(FoundationModels)
import FoundationModels
#endif

@MainActor
struct SessionSymbolConfidenceTests {
    private func pick(_ symbol: ProjectSymbol, _ confidence: SymbolConfidence) -> SessionSymbolSuggestion {
        SessionSymbolSuggestion(symbol: symbol, confidence: confidence)
    }

    @Test func everyBundledRuleHasTableEntry() {
        #expect(Set(SessionSymbolConfidence.table.keys) == Set(ProjectNameRules.bundled.rules.map(\.id)))
    }

    @Test func tableOnlyNamesCuratedSymbols() {
        for (_, symbols) in SessionSymbolConfidence.table {
            #expect(!symbols.isEmpty)
            #expect(symbols.isSubset(of: Set(ProjectSymbol.allCases)))
        }
    }

    @Test func agreeingHighAndMediumAccepted() {
        #expect(SessionSymbolConfidence.accept(pick(.package, .high), ruleID: "swift-spm") == .package)
        #expect(SessionSymbolConfidence.accept(pick(.hammer, .medium), ruleID: "rust") == .hammer)
    }

    @Test func agreeingLowRejected() {
        #expect(SessionSymbolConfidence.accept(pick(.package, .low), ruleID: "swift-spm") == nil)
    }

    @Test func disagreeingHighRejected() {
        #expect(SessionSymbolConfidence.accept(pick(.game, .high), ruleID: "swift-spm") == nil)
    }

    @Test func unmappedRuleRequiresHigh() {
        #expect(SessionSymbolConfidence.accept(pick(.game, .high), ruleID: "unknown-rule") == .game)
        #expect(SessionSymbolConfidence.accept(pick(.game, .medium), ruleID: "unknown-rule") == nil)
    }

    @Test func noRuleRequiresHigh() {
        #expect(SessionSymbolConfidence.accept(pick(.document, .high), ruleID: nil) == .document)
        #expect(SessionSymbolConfidence.accept(pick(.document, .medium), ruleID: nil) == nil)
        #expect(SessionSymbolConfidence.accept(pick(.document, .low), ruleID: nil) == nil)
    }

    @Test func nilSuggestionRejected() {
        #expect(SessionSymbolConfidence.accept(nil, ruleID: "swift-spm") == nil)
        #expect(SessionSymbolConfidence.accept(nil, ruleID: nil) == nil)
    }

    @Test func projectSignalFromRule() {
        #expect(SessionSymbolConfidence.hasProjectSignal(ruleID: "go", entries: []))
    }

    @Test func projectSignalFromGitAndReadme() {
        #expect(SessionSymbolConfidence.hasProjectSignal(ruleID: nil, entries: [".git", "README.md"]))
        #expect(SessionSymbolConfidence.hasProjectSignal(ruleID: nil, entries: [".git", "readme.txt"]))
    }

    @Test func gitAloneIsNoSignal() {
        #expect(!SessionSymbolConfidence.hasProjectSignal(ruleID: nil, entries: [".git", "notes.txt"]))
    }

    @Test func readmeAloneIsNoSignal() {
        #expect(!SessionSymbolConfidence.hasProjectSignal(ruleID: nil, entries: ["README.md"]))
    }

    @Test func makeMapsCaseNamesAndNone() {
        #expect(SessionSymbolSuggestion.make(choiceName: "package", confidence: .high)?.symbol == .package)
        #expect(SessionSymbolSuggestion.make(choiceName: "extension", confidence: .high)?.symbol == .extension)
        #expect(SessionSymbolSuggestion.make(choiceName: "none", confidence: .high) == nil)
        #expect(SessionSymbolSuggestion.make(choiceName: "bogus", confidence: .high) == nil)
    }

    @Test func symbolChoiceMirrorsProjectSymbol() {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            let names = SymbolChoice.allCases.map(\.rawValue).filter { $0 != "none" }
            #expect(names == ProjectSymbol.allCases.map(\.rawValue))
        }
        #endif
    }
}
