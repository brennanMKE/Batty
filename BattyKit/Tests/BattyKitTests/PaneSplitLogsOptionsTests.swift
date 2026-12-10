// PaneSplitLogsOptionsTests.swift

import BattyKit
import Foundation
import Testing
@testable import batty

nonisolated struct PaneSplitLogsOptionsTests {
    static let on = FeatureFlags(sharedProjectImages: true, remoteViews: true)
    static let off = FeatureFlags(sharedProjectImages: true)
    static let wrongView = "--predicate and --level are only valid with --view logs"

    @Test func predicateAndLevelParse() throws {
        let command = try PaneSplitCommand.parse(["--predicate", #"subsystem == "x""#, "--level", "debug"])
        #expect(command.predicate == #"subsystem == "x""#)
        #expect(command.level == .debug)
        #expect(PaneSplitCommand.logsOptionsValidationError(predicate: command.predicate, level: command.level, view: .logs, flags: Self.on) == nil)
    }

    @Test func unknownLevelIsAParseError() {
        #expect(throws: (any Error).self) { try PaneSplitCommand.parse(["--level", "trace"]) }
    }

    @Test(arguments: [nil, PaneContentKind.terminal, .gitStatus, .systemMetrics, .processStatus, .lmStudioDashboard])
    func optionsWithAnotherViewAreRefused(view: PaneContentKind?) {
        #expect(PaneSplitCommand.logsOptionsValidationError(predicate: "p", level: nil, view: view, flags: Self.on) == Self.wrongView)
        #expect(PaneSplitCommand.logsOptionsValidationError(predicate: nil, level: .info, view: view, flags: Self.on) == Self.wrongView)
    }

    @Test func levelWithoutPredicateIsRefused() {
        #expect(PaneSplitCommand.logsOptionsValidationError(predicate: nil, level: .info, view: .logs, flags: Self.on) == "--level needs --predicate")
    }

    @Test func optionsWithTheFlagOffAreRefused() {
        #expect(PaneSplitCommand.logsOptionsValidationError(predicate: "p", level: nil, view: .logs, flags: Self.off) == "--predicate isn't available in this build")
        #expect(PaneSplitCommand.logsOptionsValidationError(predicate: nil, level: .info, view: .logs, flags: Self.off) == "--level isn't available in this build")
        #expect(PaneSplitCommand.logsOptionsValidationError(predicate: nil, level: nil, view: .logs, flags: Self.off) == nil)
        #expect(PaneSplitCommand.logsOptionsValidationError(predicate: nil, level: nil, view: nil, flags: Self.on) == nil)
    }

    @Test func unknownLevelInTheBagIsRefused() {
        #expect(LogsPaneOptions.optionsError(kind: .logs, predicate: "p", level: "trace") == "--level must be one of default, info, debug")
    }

    @Test(arguments: ["", "  ", String(repeating: "a", count: 2049), "a\u{0}b"])
    func ruleRefusesEmptyBlankOverlongAndNULPredicates(predicate: String) throws {
        let paneMessage = try #require(LogsQueryValidation.error(for: LogsStreamSettings(predicate: predicate)))
        #expect(LogsPaneOptions.ruleError(predicate: predicate, level: .default) == "--predicate: " + paneMessage)
    }

    @Test func ruleRefusesDebugWithoutProcessOrSubsystem() throws {
        let paneMessage = try #require(LogsQueryValidation.error(for: LogsStreamSettings(predicate: #"eventMessage CONTAINS "x""#, level: .debug)))
        #expect(LogsPaneOptions.ruleError(predicate: #"eventMessage CONTAINS "x""#, level: .debug) == "--predicate: " + paneMessage)
    }

    @Test func ruleAcceptsDebugNamingASubsystem() {
        #expect(LogsPaneOptions.ruleError(predicate: #"subsystem == "co.sstools.Batty""#, level: .debug) == nil)
        #expect(LogsPaneOptions.ruleError(predicate: #"subsystem == "co.sstools.Batty""#, level: .info) == nil)
    }

    @Test func wireCarriesPredicateAndLevelInViewOptions() throws {
        let request = PaneSplitRequest(paneID: nil, direction: .horizontal, kind: .logs, viewOptions: [LogsPaneOptions.predicateKey: "p", LogsPaneOptions.levelKey: "info"])
        let decoded = try JSONDecoder().decode(PaneSplitRequest.self, from: try JSONEncoder().encode(request))
        #expect(decoded == request)
        #expect(decoded.viewOptions == ["predicate": "p", "level": "info"])
        let bare = try JSONDecoder().decode(PaneSplitRequest.self, from: Data(#"{"direction":"horizontal","kind":"logs"}"#.utf8))
        #expect(bare.viewOptions == nil)
        #expect(bare.kind == .logs)
    }
}
