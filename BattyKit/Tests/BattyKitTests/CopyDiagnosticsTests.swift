// CopyDiagnosticsTests.swift

import AppKit
import Foundation
import Testing
@testable import BattyKit

@Suite struct CopyDiagnosticsTests {
    private typealias Attempt = CopyDiagnostics.CopyAttempt
    private typealias Sample = CopyDiagnostics.MouseUpSample

    private static let tab = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private static let otherTab = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    /// A terminal-focused attempt that reached the menu and found a selection
    /// in the focused Tab whose write did not land, so it classifies as
    /// `writeNotLanded` until a test changes it.
    private func attempt() -> Attempt {
        Attempt(
            trigger: .keyEquivalent,
            appActive: true,
            keyWindowIsContent: true,
            firstResponderType: "HostedTerminalView",
            firstResponderIsTerminal: true,
            tabID: Self.tab,
            hadSelection: true,
            mouseCaptured: false,
            process: "zsh",
            menuRan: true,
            changeCountBefore: 41,
            changeCountAfter: 41,
            route: .focusedTab,
            focusedTabID: Self.tab,
            focusedTabHadSelection: true
        )
    }

    @Test func commandCIsCopyKeyEquivalent() {
        #expect(CopyDiagnostics.isCopyKeyEquivalent(charactersIgnoringModifiers: "c", modifierFlags: .command))
    }

    @Test func commandCWithCapsLockIsCopyKeyEquivalent() {
        #expect(CopyDiagnostics.isCopyKeyEquivalent(charactersIgnoringModifiers: "c", modifierFlags: [.command, .capsLock]))
    }

    @Test func shiftCommandCIsNotCopyKeyEquivalent() {
        #expect(!CopyDiagnostics.isCopyKeyEquivalent(charactersIgnoringModifiers: "c", modifierFlags: [.command, .shift]))
    }

    @Test func controlCIsNotCopyKeyEquivalent() {
        #expect(!CopyDiagnostics.isCopyKeyEquivalent(charactersIgnoringModifiers: "c", modifierFlags: .control))
    }

    @Test func commandOtherKeyIsNotCopyKeyEquivalent() {
        #expect(!CopyDiagnostics.isCopyKeyEquivalent(charactersIgnoringModifiers: "v", modifierFlags: .command))
    }

    @Test func changeCountAdvanceClassifiesAsCopiedEvenWithFocusElsewhere() {
        var a = attempt()
        a.firstResponderIsTerminal = false
        a.changeCountAfter = 42
        #expect(CopyDiagnostics.classify(a) == .copied)
    }

    @Test func shortcutConsumedOutranksFocus() {
        var a = attempt()
        a.firstResponderIsTerminal = false
        a.consumedByShortcut = true
        #expect(CopyDiagnostics.classify(a) == .shortcutConsumed)
    }

    @Test func nonTerminalFirstResponderClassifiesAsFocusNotOnTerminal() {
        var a = attempt()
        a.firstResponderIsTerminal = false
        a.firstResponderType = "NSOutlineView"
        a.focusedTabID = nil
        a.focusedTabHadSelection = nil
        a.route = .responderChain
        #expect(CopyDiagnostics.classify(a) == .focusNotOnTerminal)
    }

    @Test func nonTerminalResponderWithAFocusedTabIsNotFocusNotOnTerminal() {
        var a = attempt()
        a.firstResponderIsTerminal = false
        a.firstResponderType = "NSOutlineView"
        #expect(CopyDiagnostics.classify(a) == .writeNotLanded)
    }

    @Test func keyEquivalentThatNeverReachedTheMenuClassifiesAsMenuNotReached() {
        var a = attempt()
        a.menuRan = false
        a.route = nil
        #expect(CopyDiagnostics.classify(a) == .menuNotReached)
    }

    @Test func menuClickWithoutKeyEquivalentIsNotMenuNotReached() {
        var a = attempt()
        a.trigger = .menu
        a.menuRan = false
        #expect(CopyDiagnostics.classify(a) == .writeNotLanded)
    }

    @Test func textFieldRouteWithoutPasteboardChangeClassifiesAsTextFieldNoChange() {
        var a = attempt()
        a.route = .textField
        a.firstResponderIsTerminal = false
        a.firstResponderType = "NSTextView"
        #expect(CopyDiagnostics.classify(a) == .textFieldNoChange)
    }

    @Test func focusedTabSelectionOutranksResponderSelectionForWriteNotLanded() {
        var a = attempt()
        a.hadSelection = false
        a.focusedTabHadSelection = true
        #expect(CopyDiagnostics.classify(a) == .writeNotLanded)
    }

    @Test func mouseUpIsComparedAgainstTheFocusedTabNotTheResponder() {
        var a = attempt()
        a.tabID = Self.otherTab
        a.hadSelection = false
        a.focusedTabHadSelection = false
        a.lastMouseUp = Sample(tabID: Self.tab, hadSelection: true, mouseCaptured: false, shiftHeld: false, ageSeconds: 2)
        #expect(CopyDiagnostics.classify(a) == .selectionClearedBeforeCopy)
    }

    @Test func selectionPresentButNoPasteboardChangeClassifiesAsWriteNotLanded() {
        #expect(CopyDiagnostics.classify(attempt()) == .writeNotLanded)
    }

    @Test func selectionAtLastMouseUpOnSameTabClassifiesAsSelectionCleared() {
        var a = attempt()
        a.hadSelection = false
        a.focusedTabHadSelection = false
        a.lastMouseUp = Sample(tabID: Self.tab, hadSelection: true, mouseCaptured: false, shiftHeld: false, ageSeconds: 2)
        #expect(CopyDiagnostics.classify(a) == .selectionClearedBeforeCopy)
    }

    @Test func selectionAtMouseUpOnAnotherTabClassifiesAsSelectionOnOtherTab() {
        var a = attempt()
        a.hadSelection = false
        a.focusedTabHadSelection = false
        a.lastMouseUp = Sample(tabID: Self.otherTab, hadSelection: true, mouseCaptured: false, shiftHeld: false, ageSeconds: 2)
        #expect(CopyDiagnostics.classify(a) == .selectionOnOtherTab)
    }

    @Test func capturedDragWithoutShiftClassifiesAsDragWentToProgram() {
        var a = attempt()
        a.hadSelection = false
        a.focusedTabHadSelection = false
        a.lastMouseUp = Sample(tabID: Self.tab, hadSelection: false, mouseCaptured: true, shiftHeld: false, ageSeconds: 1)
        #expect(CopyDiagnostics.classify(a) == .dragWentToProgram)
    }

    @Test func capturedShiftDragIsNotDragWentToProgram() {
        var a = attempt()
        a.hadSelection = false
        a.focusedTabHadSelection = false
        a.lastMouseUp = Sample(tabID: Self.tab, hadSelection: false, mouseCaptured: true, shiftHeld: true, ageSeconds: 1)
        #expect(CopyDiagnostics.classify(a) == .noSelection)
    }

    @Test func mouseCapturedWithoutMouseUpSampleClassifiesAsNoSelectionMouseCaptured() {
        var a = attempt()
        a.hadSelection = false
        a.focusedTabHadSelection = false
        a.mouseCaptured = true
        #expect(CopyDiagnostics.classify(a) == .noSelectionMouseCaptured)
    }

    @Test func nothingSelectedClassifiesAsNoSelection() {
        var a = attempt()
        a.hadSelection = false
        a.focusedTabHadSelection = false
        #expect(CopyDiagnostics.classify(a) == .noSelection)
    }

    @Test func logLineListsEveryFieldInOrder() {
        var a = attempt()
        a.menuRan = true
        a.menuTargetType = "HostedTerminalView"
        a.menuHandled = true
        a.beeped = true
        a.changeCountAfter = 42
        a.lastMouseUp = Sample(tabID: Self.tab, hadSelection: true, mouseCaptured: false, shiftHeld: true, ageSeconds: 3.24)
        let line = CopyDiagnostics.logLine(a, outcome: .copied)
        let tab = Self.tab.uuidString
        #expect(line == "copy outcome=copied trigger=keyEquivalent appActive=true keyWindowIsContent=true "
            + "firstResponder=HostedTerminalView isTerminal=true tab=\(tab) selection=true mouseCaptured=false "
            + "process=zsh shortcutConsumed=false menuRan=true menuTarget=HostedTerminalView menuHandled=true "
            + "route=focusedTab focusedTab=\(tab) focusedSelection=true beeped=true "
            + "changeCount=41->42 lastMouseUp=tab:\(tab) selection:true captured:false shift:true age:3.2s")
    }

    @Test func logLineWritesNilForAbsentTerminalFields() {
        let a = Attempt(
            trigger: .menu,
            appActive: false,
            keyWindowIsContent: false,
            firstResponderType: "nil",
            firstResponderIsTerminal: false,
            changeCountBefore: 7,
            changeCountAfter: 7
        )
        let line = CopyDiagnostics.logLine(a, outcome: .focusNotOnTerminal)
        #expect(line == "copy outcome=focusNotOnTerminal trigger=menu appActive=false keyWindowIsContent=false "
            + "firstResponder=nil isTerminal=false tab=nil selection=nil mouseCaptured=nil process=nil "
            + "shortcutConsumed=false menuRan=false menuTarget=nil menuHandled=nil "
            + "route=nil focusedTab=nil focusedSelection=nil beeped=false changeCount=7->7 lastMouseUp=nil")
    }

    @Test func logLineCapsLongResponderTypeNames() {
        var a = attempt()
        a.firstResponderType = String(repeating: "X", count: 200)
        let line = CopyDiagnostics.logLine(a, outcome: .writeNotLanded)
        #expect(line.contains("firstResponder=\(String(repeating: "X", count: 80)) isTerminal="))
    }
}
