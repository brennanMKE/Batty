// SessionAppearancePickerTests.swift

import Foundation
import Testing
@testable import BattyKit

struct SessionAppearancePickerTests {
    @Test func unusedColorsInPaletteOrder() {
        let available = SessionAppearancePicker.availableColors(otherSessionColorIndices: [SessionColor.orange.rawValue, SessionColor.blue.rawValue])
        #expect(available == [.green, .pink, .teal, .red, .violet, .amber, .cyan, .brown])
    }

    @Test func ownColorNotCountedAsUsed() {
        #expect(SessionAppearancePicker.availableColors(otherSessionColorIndices: []) == SessionColor.allCases)
    }

    @Test func allColorsUsedGivesLeastUsed() {
        let indices = SessionColor.allCases.map(\.rawValue) + [SessionColor.blue.rawValue, SessionColor.green.rawValue]
        let available = SessionAppearancePicker.availableColors(otherSessionColorIndices: indices)
        #expect(available == [.orange, .pink, .teal, .red, .violet, .amber, .cyan, .brown])
    }

    @Test func outOfRangeIndicesIgnored() {
        #expect(SessionAppearancePicker.availableColors(otherSessionColorIndices: [-1, 10, 99]) == SessionColor.allCases)
    }

    @Test func suggestedAvailableColorKept() {
        #expect(SessionAppearancePicker.resolveColor(.teal, available: [.green, .teal]) == .teal)
    }

    @Test func suggestedUsedColorReplacedByFirstAvailable() {
        #expect(SessionAppearancePicker.resolveColor(.blue, available: [.green, .teal]) == .green)
    }

    @Test func missingColorGivesFirstAvailable() {
        #expect(SessionAppearancePicker.resolveColor(nil, available: [.pink, .teal]) == .pink)
        #expect(SessionAppearancePicker.resolveColor(nil, available: []) == nil)
    }

    @Test func usedSymbolsMapsCuratedSystemNames() {
        let used = SessionAppearancePicker.usedSymbols(otherSessions: [
            .init(projectSymbol: nil, projectSymbolName: nil, sessionSymbolName: ProjectSymbol.hammer.systemName),
            .init(projectSymbol: .web, projectSymbolName: nil, sessionSymbolName: nil),
            .init(projectSymbol: .web, projectSymbolName: ProjectSymbol.chart.systemName, sessionSymbolName: nil),
            .init(projectSymbol: nil, projectSymbolName: nil, sessionSymbolName: nil),
        ])
        #expect(used == [.hammer, .web, .chart])
    }

    @Test func usedSymbolsIgnoresUncuratedNames() {
        let used = SessionAppearancePicker.usedSymbols(otherSessions: [
            .init(projectSymbol: nil, projectSymbolName: nil, sessionSymbolName: "leaf.fill.not.curated"),
        ])
        #expect(used.isEmpty)
    }

    @Test func modelColorNamesMatchThePalette() {
        for color in SessionColor.allCases {
            #expect(FoundationModelsAppearanceSuggester.color(named: FoundationModelsAppearanceSuggester.colorName(color)) == color)
        }
        #expect(FoundationModelsAppearanceSuggester.color(named: "magenta") == nil)
    }

    @Test func colorChoiceMirrorsSessionColor() {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            #expect(ColorChoice.allCases.map(\.rawValue) == SessionColor.allCases.map(FoundationModelsAppearanceSuggester.colorName))
        }
        #endif
    }

    @Test func promptCarriesRepositoryNameAndAllowedColors() {
        let request = SessionAppearanceRequest(path: "/p", availableColors: [.green, .teal], usedSymbols: [.hammer], repositoryName: "widget")
        let lines = FoundationModelsAppearanceSuggester.promptLines(for: request, listing: ["Package.swift"])
        #expect(lines.contains("Repository name: widget"))
        #expect(lines.contains("Colors you may use: green, teal"))
        #expect(lines.contains { $0.hasPrefix("Symbols other sessions already show") && $0.hasSuffix("hammer") })
    }
}
