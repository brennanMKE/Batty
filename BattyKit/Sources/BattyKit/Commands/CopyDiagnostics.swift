// CopyDiagnostics.swift

import AppKit
import Foundation
import GhosttyTerminal
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "CopyDiagnostics")

/// Records every Copy attempt in one log line naming the likely reason it failed.
///
/// ⌘C has no surface binding, so both the keystroke and a menu click reach
/// Edit > Copy, which runs `CopyDispatcher`. Both triggers are observed here,
/// from the keyDown monitor and the menu action. The terminal's pasteboard
/// write is synchronous on the main thread, so the pasteboard `changeCount`
/// read one main-queue turn later shows whether the write landed.
///
/// Lines are `.notice` so they persist and appear in `log show`/`log collect`;
/// `.info` stays in memory and is gone by the time a failure is reported.
@MainActor
public enum CopyDiagnostics {
    public enum Trigger: String, Sendable {
        case keyEquivalent
        case menu
    }

    public struct MouseUpSample: Equatable, Sendable {
        public var tabID: UUID?
        public var hadSelection: Bool
        public var mouseCaptured: Bool
        public var shiftHeld: Bool
        public var ageSeconds: Double

        public init(tabID: UUID?, hadSelection: Bool, mouseCaptured: Bool, shiftHeld: Bool, ageSeconds: Double) {
            self.tabID = tabID
            self.hadSelection = hadSelection
            self.mouseCaptured = mouseCaptured
            self.shiftHeld = shiftHeld
            self.ageSeconds = ageSeconds
        }
    }

    public struct CopyAttempt: Equatable, Sendable {
        public var trigger: Trigger
        public var appActive: Bool
        public var keyWindowIsContent: Bool
        public var firstResponderType: String
        public var firstResponderIsTerminal: Bool
        public var tabID: UUID?
        public var hadSelection: Bool?
        public var mouseCaptured: Bool?
        public var process: String?
        public var consumedByShortcut: Bool
        public var menuRan: Bool
        public var menuTargetType: String?
        public var menuHandled: Bool?
        public var changeCountBefore: Int
        public var changeCountAfter: Int
        public var lastMouseUp: MouseUpSample?
        public var route: CopyDispatcher.Route?
        public var focusedTabID: UUID?
        public var focusedTabHadSelection: Bool?
        public var beeped: Bool

        public init(
            trigger: Trigger,
            appActive: Bool,
            keyWindowIsContent: Bool,
            firstResponderType: String,
            firstResponderIsTerminal: Bool,
            tabID: UUID? = nil,
            hadSelection: Bool? = nil,
            mouseCaptured: Bool? = nil,
            process: String? = nil,
            consumedByShortcut: Bool = false,
            menuRan: Bool = false,
            menuTargetType: String? = nil,
            menuHandled: Bool? = nil,
            changeCountBefore: Int,
            changeCountAfter: Int,
            lastMouseUp: MouseUpSample? = nil,
            route: CopyDispatcher.Route? = nil,
            focusedTabID: UUID? = nil,
            focusedTabHadSelection: Bool? = nil,
            beeped: Bool = false
        ) {
            self.trigger = trigger
            self.appActive = appActive
            self.keyWindowIsContent = keyWindowIsContent
            self.firstResponderType = firstResponderType
            self.firstResponderIsTerminal = firstResponderIsTerminal
            self.tabID = tabID
            self.hadSelection = hadSelection
            self.mouseCaptured = mouseCaptured
            self.process = process
            self.consumedByShortcut = consumedByShortcut
            self.menuRan = menuRan
            self.menuTargetType = menuTargetType
            self.menuHandled = menuHandled
            self.changeCountBefore = changeCountBefore
            self.changeCountAfter = changeCountAfter
            self.lastMouseUp = lastMouseUp
            self.route = route
            self.focusedTabID = focusedTabID
            self.focusedTabHadSelection = focusedTabHadSelection
            self.beeped = beeped
        }
    }

    public enum Outcome: String, Sendable {
        case copied
        case shortcutConsumed
        case menuNotReached
        case textFieldNoChange
        case focusNotOnTerminal
        case selectionClearedBeforeCopy
        case selectionOnOtherTab
        case dragWentToProgram
        case noSelectionMouseCaptured
        case noSelection
        case writeNotLanded
    }

    nonisolated static let maxResponderTypeLength = 80

    // MARK: Pure

    public nonisolated static func isCopyKeyEquivalent(
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        guard charactersIgnoringModifiers == "c" else { return false }
        let flags = modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        return flags == .command
    }

    public nonisolated static func classify(_ attempt: CopyAttempt) -> Outcome {
        if attempt.changeCountAfter != attempt.changeCountBefore { return .copied }
        if attempt.consumedByShortcut { return .shortcutConsumed }
        if attempt.trigger == .keyEquivalent && !attempt.menuRan { return .menuNotReached }
        if attempt.route == .textField { return .textFieldNoChange }
        if attempt.focusedTabID == nil && !attempt.firstResponderIsTerminal { return .focusNotOnTerminal }
        if (attempt.focusedTabHadSelection ?? attempt.hadSelection) == true { return .writeNotLanded }
        let target = attempt.focusedTabID ?? attempt.tabID
        if let sample = attempt.lastMouseUp {
            if sample.tabID == target {
                if sample.hadSelection { return .selectionClearedBeforeCopy }
                if sample.mouseCaptured && !sample.shiftHeld { return .dragWentToProgram }
            } else if sample.hadSelection {
                return .selectionOnOtherTab
            }
        }
        if attempt.mouseCaptured == true { return .noSelectionMouseCaptured }
        return .noSelection
    }

    public nonisolated static func logLine(_ attempt: CopyAttempt, outcome: Outcome) -> String {
        func flag(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? "nil" }
        let responder = String(attempt.firstResponderType.prefix(maxResponderTypeLength))
        let mouseUp: String
        if let sample = attempt.lastMouseUp {
            mouseUp = "tab:\(sample.tabID?.uuidString ?? "nil")"
                + " selection:\(flag(sample.hadSelection))"
                + " captured:\(flag(sample.mouseCaptured))"
                + " shift:\(flag(sample.shiftHeld))"
                + " age:\(String(format: "%.1f", sample.ageSeconds))s"
        } else {
            mouseUp = "nil"
        }
        return [
            "copy outcome=\(outcome.rawValue)",
            "trigger=\(attempt.trigger.rawValue)",
            "appActive=\(flag(attempt.appActive))",
            "keyWindowIsContent=\(flag(attempt.keyWindowIsContent))",
            "firstResponder=\(responder)",
            "isTerminal=\(flag(attempt.firstResponderIsTerminal))",
            "tab=\(attempt.tabID?.uuidString ?? "nil")",
            "selection=\(flag(attempt.hadSelection))",
            "mouseCaptured=\(flag(attempt.mouseCaptured))",
            "process=\(attempt.process ?? "nil")",
            "shortcutConsumed=\(flag(attempt.consumedByShortcut))",
            "menuRan=\(flag(attempt.menuRan))",
            "menuTarget=\(attempt.menuTargetType ?? "nil")",
            "menuHandled=\(flag(attempt.menuHandled))",
            "route=\(attempt.route?.rawValue ?? "nil")",
            "focusedTab=\(attempt.focusedTabID?.uuidString ?? "nil")",
            "focusedSelection=\(flag(attempt.focusedTabHadSelection))",
            "beeped=\(flag(attempt.beeped))",
            "changeCount=\(attempt.changeCountBefore)->\(attempt.changeCountAfter)",
            "lastMouseUp=\(mouseUp)",
        ].joined(separator: " ")
    }

    // MARK: Recorder

    private struct StoredMouseUp {
        var tabID: UUID?
        var hadSelection: Bool
        var mouseCaptured: Bool
        var shiftHeld: Bool
        var uptime: TimeInterval
    }

    private static var monitor: Any?
    private static var lastMouseUp: StoredMouseUp?
    private static var pending: CopyAttempt?

    public static func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { event in
            if let view = event.window?.firstResponder as? AppTerminalView {
                let tabID = TerminalHostStore.shared.tabID(for: view)
                lastMouseUp = StoredMouseUp(
                    tabID: tabID,
                    hadSelection: hasSelection(tabID: tabID),
                    mouseCaptured: view.isMouseCaptured,
                    shiftHeld: event.modifierFlags.contains(.shift),
                    uptime: ProcessInfo.processInfo.systemUptime
                )
            }
            return event
        }
    }

    public static func noteKeyDown(_ event: NSEvent) {
        guard isCopyKeyEquivalent(
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            modifierFlags: event.modifierFlags
        ) else { return }
        pending = snapshot(trigger: .keyEquivalent, window: event.window ?? NSApp.keyWindow)
        scheduleFinalize()
    }

    public static func noteShortcutConsumed() {
        pending?.consumedByShortcut = true
    }

    public static func menuCopy(_ dispatch: () -> CopyDispatcher.Result) {
        let target = NSApp.target(forAction: #selector(NSText.copy(_:)), to: nil, from: nil)
        let startedHere = pending == nil
        if startedHere {
            pending = snapshot(trigger: .menu, window: NSApp.keyWindow)
        }
        let result = dispatch()
        pending?.menuRan = true
        pending?.menuTargetType = target.map { String(describing: type(of: $0 as AnyObject)) } ?? "nil"
        pending?.menuHandled = result.responderChainHandled
        pending?.route = result.route
        pending?.focusedTabID = result.focusedTabID
        pending?.focusedTabHadSelection = result.focusedTabHadSelection
        pending?.beeped = result.beeped
        if startedHere { scheduleFinalize() }
    }

    private static func hasSelection(tabID: UUID?) -> Bool {
        guard let tabID, let tab = TerminalHostStore.shared.tabRuntime(forTabID: tabID) else { return false }
        return tab.terminal.surface?.hasSelection() ?? false
    }

    static func foregroundProgram(
        of terminal: AppTerminalView,
        hostStore: TerminalHostStore = .shared,
        processName: @MainActor (pid_t) -> String? = { ProcessInspector.identity(pid: $0).name }
    ) -> String? {
        hostStore.foregroundPID(of: terminal).flatMap { processName($0) }
    }

    private static func snapshot(trigger: Trigger, window: NSWindow?) -> CopyAttempt {
        let responder = window?.firstResponder
        let terminal = responder as? AppTerminalView
        var attempt = CopyAttempt(
            trigger: trigger,
            appActive: NSApp.isActive,
            keyWindowIsContent: AppStateStore.shared.keyWindowIsContentWindow(),
            firstResponderType: responder.map { String(describing: type(of: $0)) } ?? "nil",
            firstResponderIsTerminal: terminal != nil,
            changeCountBefore: CopyDispatcher.changeCount(),
            changeCountAfter: CopyDispatcher.changeCount()
        )
        if let terminal {
            let tabID = TerminalHostStore.shared.tabID(for: terminal)
            attempt.tabID = tabID
            attempt.hadSelection = hasSelection(tabID: tabID)
            attempt.mouseCaptured = terminal.isMouseCaptured
            attempt.process = foregroundProgram(of: terminal)
        }
        if let stored = lastMouseUp {
            attempt.lastMouseUp = MouseUpSample(
                tabID: stored.tabID,
                hadSelection: stored.hadSelection,
                mouseCaptured: stored.mouseCaptured,
                shiftHeld: stored.shiftHeld,
                ageSeconds: ProcessInfo.processInfo.systemUptime - stored.uptime
            )
        }
        return attempt
    }

    private static func scheduleFinalize() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { finalize() }
        }
    }

    private static func finalize() {
        guard var attempt = pending else { return }
        pending = nil
        attempt.changeCountAfter = CopyDispatcher.changeCount()
        let line = logLine(attempt, outcome: classify(attempt))
        logger.notice("\(line, privacy: .public)")
    }
}
