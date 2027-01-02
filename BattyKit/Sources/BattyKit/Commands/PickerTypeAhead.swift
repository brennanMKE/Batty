// PickerTypeAhead.swift

import AppKit
import OSLog
import SwiftUI

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "PickerTypeAhead")

/// The toolbar popovers that a shortcut, a menu or a click opens.
enum TypeAheadPopover {
    case bellFeed, reminders, remoteTerminals, servers
}

/// The search field of a popover whose list has the keyboard at first.
final class TypeAheadSearch {
    /// Whether the popover shows the field.
    var isOffered: @MainActor () -> Bool
    /// Gives it the keyboard. Called from a key event.
    var focus: @MainActor () -> Void

    init(isOffered: @escaping @MainActor () -> Bool, focus: @escaping @MainActor () -> Void) {
        self.isOffered = isOffered
        self.focus = focus
    }
}

/// Keys pressed between the command that opens a picker, another sheet or a
/// toolbar popover and the moment it can take them. The terminal still has the
/// keyboard then: without this, a quick ⌘K Return would run what stands at its
/// prompt. They wait here and go to the sheet in the order they were typed.
///
/// `AppStateStore.sheetOpens` starts it for every sheet the user asks for, and
/// `takesTypeAhead` in the sheet ends it. A question the user didn't ask for,
/// such as a close confirmation, doesn't use it: a key typed for the terminal
/// must not answer it.
///
/// `AppStateStore.togglePopover` starts it for a popover. One may never come,
/// because its toolbar button can be hidden or in the overflow menu. Then the
/// text goes back to the terminal, up to the first key that could run it.
///
/// In a popover with a `TypeAheadSearch` a letter typed on the list starts the
/// search: it and what follows wait until the field has the keyboard. The letter
/// must come as its own event, or a dead key or an input method would lose it.
///
/// Written only by events, a sheet's `onDismiss`, the time limit, and AppKit's
/// focus callbacks, which write no observed state here.
final class PickerTypeAhead {
    /// A toolbar popover in its `window`, over the Window `host`.
    struct OpenPopover {
        let kind: TypeAheadPopover
        let window: NSWindow
        let host: NSWindow?
        /// As its own ways of closing do.
        let close: @MainActor () -> Void
    }

    private struct PopoverOfWindow: Hashable {
        let popover: TypeAheadPopover
        let host: ObjectIdentifier
    }

    static let shared = PickerTypeAhead()

    /// A sheet or popover that hasn't appeared by then isn't coming, and must
    /// not keep the keyboard.
    static let limit: TimeInterval = 2

    /// A sheet that can take keys only much later, because the user went to
    /// another app or Window meanwhile, must not run what was typed back then.
    static let staleAfter: TimeInterval = 10

    /// A popover that was told to close has gone by then. AppKit may use its window again.
    static let closingTime: TimeInterval = 1

    private var startedAt: TimeInterval?
    private weak var host: NSWindow?
    /// The sheet or popover that is closing to make room. It still has the keyboard.
    private weak var closing: NSWindow?
    /// The key that chose the command, or the last one that was dropped, which
    /// can still be down. Kept after the keys were delivered, until another
    /// press: a held Return on a palette row must not submit the form that the
    /// row opens, and a held Delete must not go on in a list.
    private var openingKey: UInt16?
    private var held: [NSEvent] = []
    /// The held key that a sheet is getting, which isn't the application's current event.
    private var delivering: NSEvent?
    /// Whether the sheet before still has to close.
    private var waitsForClose = false
    private var isAfterSheet = false
    private var opensAnother = false

    /// The sheet that gets the keys on the next turn.
    private weak var ready: NSWindow?

    /// What the keys are held for, nil for a sheet.
    private var popover: TypeAheadPopover?
    /// The popover's window, once there is one. Keys can come to it before it takes them.
    private weak var popoverWindow: NSWindow?
    /// The terminal that would have got the keys held for a popover, from
    /// `held[terminalKeysStart]` on. A click can give the keyboard to another one.
    private weak var terminal: NSView?
    private var terminalKeysStart = 0
    /// The popover that was there last, and its Window.
    private var shown: TypeAheadPopover?
    private weak var shownHost: NSWindow?
    private weak var shownWindow: NSWindow?
    private weak var shownSearch: TypeAheadSearch?
    private var closeShown: @MainActor () -> Void = {}
    /// Whether the popover's content is still in its window.
    private var shownHasContent: @MainActor () -> Bool = { false }
    /// The keys are held for the search field of the popover that is there.
    private var isForSearch = false
    /// The window of a popover that was told to close. It can keep the keyboard
    /// for a moment, but what is typed now isn't for its list.
    private weak var closingPopover: NSWindow?
    private weak var closingHost: NSWindow?
    /// The popovers that were told to close, until they are asked for again.
    private var toldToClose: Set<PopoverOfWindow> = []
    /// When the last popover took its keys.
    private var popoverTookKeysAt: TimeInterval = -.infinity
    private var closedAt: TimeInterval = 0
    /// Ends a popover's hold, also when no other key comes.
    private(set) var timer: Task<Void, Never>?

    /// Keys that were held are sent now. They stay with the window they name.
    private var isDelivering = false

    /// Test seams.
    var isOnScreen: @MainActor (NSWindow) -> Bool = { $0.isVisible }
    var keyWindow: @MainActor () -> NSWindow? = { NSApp?.keyWindow }
    var schedule: (@escaping @MainActor () -> Void) -> Void = { work in DispatchQueue.main.async { work() } }
    var send: @MainActor (NSEvent, NSWindow) -> Void = PickerTypeAhead.send
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var clock: any SchedulingClock = SystemClock()
    /// Set when a popover opens. A chord that was held for it comes here first.
    var takesShortcut: @MainActor (NSEvent) -> Bool = { _ in false }
    var isCloseChord: @MainActor (NSEvent) -> Bool = { BattyShortcuts.isCloseChord($0) }
    var isShortcut: @MainActor (NSEvent?) -> Bool = { MenuTracking.shared.isShortcut($0) }
    var terminalWithKeyboard: @MainActor (NSWindow) -> NSView? = { $0.firstResponder as? AppTerminalView }
    var sendBack: @MainActor (NSEvent, NSView) -> Void = PickerTypeAhead.sendBack

    var isHolding: Bool { startedAt != nil }

    /// The key that a popover is getting now was pressed before it was there.
    /// Such a Return chooses blind; a later one is for what the popover shows.
    var isDeliveringUnseen: Bool { delivering.map { $0.timestamp <= popoverTookKeysAt } ?? false }

    /// The popover that has the keyboard. None once it was told to close. Asked
    /// of the windows each time, never remembered: shortcuts do nothing while
    /// there is one, so it must end with the popover, however that goes.
    var popoverWithKeyboard: OpenPopover? {
        guard let shown, let shownWindow, shownHasContent(), !wasToldToClose(shown, on: shownHost), hasKeyboard(shownWindow, over: shownHost) else { return nil }
        return OpenPopover(kind: shown, window: shownWindow, host: shownHost, close: closeShown)
    }

    /// The popover that the key press `event` is for: it names the popover, on
    /// macOS 26 its host, or no window.
    func popover(for event: NSEvent) -> OpenPopover? {
        guard let open = popoverWithKeyboard,
              delivering === event || event.window == nil || event.window === open.window || event.window === open.host else { return nil }
        return open
    }

    /// On macOS 26 the application's key window is the popover's host, and a
    /// popover says that it is key also after it has closed.
    private func hasKeyboard(_ popover: NSWindow, over host: NSWindow?) -> Bool {
        let key = keyWindow()
        return popover.isKeyWindow && isOnScreen(popover) && (key == nil || key === popover || key === host)
    }

    /// Whether `event`, or the held key that is delivered now, is a key press
    /// while a popover has the keyboard. A choice in an open menu isn't, by a
    /// click or by Return.
    func isKeyPressInPopover(_ event: NSEvent?) -> Bool {
        (delivering != nil || isShortcut(event)) && popoverWithKeyboard != nil
    }

    /// Whether `popover` is closing or closed on `host`. Its content can still get
    /// keys then, and must do nothing with them.
    func wasToldToClose(_ popover: TypeAheadPopover, on host: NSWindow?) -> Bool {
        host.map { toldToClose.contains(PopoverOfWindow(popover: popover, host: ObjectIdentifier($0))) } ?? false
    }

    /// A sheet opens on `host`, or will once the one that is up has closed
    /// (`afterSheet`). Over a sheet that stays, none opens and nothing is held.
    /// `time` is in the time of `NSEvent.timestamp`.
    func begin(on host: NSWindow?, afterSheet: Bool = false, opener: NSEvent? = NSApp?.currentEvent, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        start(on: host, for: nil, afterSheet: afterSheet, opener: opener, at: time)
    }

    /// `popover` opens on `host`.
    func begin(on host: NSWindow?, for popover: TypeAheadPopover, opener: NSEvent? = NSApp?.currentEvent, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if let host { toldToClose.remove(PopoverOfWindow(popover: popover, host: ObjectIdentifier(host))) }
        start(on: host, for: popover, afterSheet: false, opener: opener, at: time)
    }

    private func start(on host: NSWindow?, for popover: TypeAheadPopover?, afterSheet: Bool, opener: NSEvent?, at time: TimeInterval) {
        guard let host else { return end() }
        guard afterSheet || isAfterSheet || host.attachedSheet == nil else { return }
        // Keys held since the command that closed the sheet before stay held.
        // Those held for a popover are for no other one, and for no sheet.
        if !isHolding || isForSearch || self.host !== host || (self.popover != popover && !waitsForClose) {
            held = []
            noteOpeningKey(opener)
        }
        self.host = host
        self.popover = popover
        isForSearch = false
        popoverWindow = nil
        // From one popover to the next: a key can still name the first one.
        closing = afterSheet ? host.attachedSheet : popover != nil && closingHost === host ? closingPopover : nil
        closingPopover = nil
        terminal = popover == nil ? nil : terminalWithKeyboard(host)
        terminalKeysStart = 0
        startTimer(isNeeded: popover != nil)
        waitsForClose = afterSheet
        startedAt = time
        opensAnother = true
    }

    private func startTimer(isNeeded: Bool = true) {
        timer?.cancel()
        timer = !isNeeded ? nil : Task { [weak self, clock] in
            await clock.sleepStrictly(for: .seconds(Self.limit))
            if !Task.isCancelled { self?.giveBack() }
        }
    }

    /// The window that `event` is for. On macOS 26 a key for a popover names the
    /// popover's host, and the host is the application's key window, while the
    /// popover's own window says that it is key. It goes on saying so once it has
    /// closed, but then a terminal of the host has the keyboard again. Not so while keys are held for a
    /// sheet or a popover that opens on the host, or once the popover was told to close.
    private func target(of event: NSEvent) -> NSWindow? {
        guard event.window == nil || event.window === shownHost, !isDelivering, !isHolding || isForSearch, shownSearch != nil,
              let open = popoverWithKeyboard, open.host.flatMap(terminalWithKeyboard) == nil else { return event.window }
        return open.window
    }

    /// Whether `event` is for the popover that was told to close: it names it,
    /// or its host while no terminal or text there has the keyboard yet. Not
    /// once another popover has it, or while keys are held for what opens next:
    /// a popover can report its close after the next one was asked for.
    private func isForClosingPopover(_ event: NSEvent) -> Bool {
        guard let closingPopover else { return false }
        if event.window === closingPopover { return true }
        guard !isHolding, !isDelivering, let closingHost, event.window == nil || event.window === closingHost else { return false }
        return hasKeyboard(closingPopover, over: closingHost) && popoverWithKeyboard == nil
            && terminalWithKeyboard(closingHost) == nil && !(closingHost.firstResponder is NSText)
    }

    /// ⌘F in `popover`: what is typed next is for its search field.
    func searches(_ popover: TypeAheadPopover) {
        guard !isHolding, shown == popover, let shownWindow else { return }
        startSearch(in: shownWindow, with: [])
    }

    /// Holds `events` and what follows until the search field of the popover in
    /// `window` has the keyboard. False: it has it, or there is none.
    @discardableResult
    private func startSearch(in window: NSWindow, with events: [NSEvent]) -> Bool {
        guard window === shownWindow, !Self.isInField(window) else { return false }
        guard let search = shownSearch, search.isOffered() else {
            logger.notice("a letter starts no search: popover=\(self.shown.map { "\($0)" } ?? "none", privacy: .public) hasSearch=\(self.shownSearch != nil, privacy: .public)")
            return false
        }
        startedAt = now()
        host = shownHost
        popover = shown
        popoverWindow = window
        isForSearch = true
        held = events
        startTimer()
        search.focus()
        return true
    }

    private static func isInField(_ window: NSWindow) -> Bool {
        (window.firstResponder as? NSTextView)?.isFieldEditor == true
    }

    /// The key that chose the command: its repeats do nothing more.
    func noteOpeningKey(_ opener: NSEvent? = NSApp?.currentEvent) {
        let opener = delivering ?? opener
        openingKey = opener?.type == .keyDown ? opener?.keyCode : nil
    }

    /// `popover` on `host` was closed. If it had not come yet, it won't. If it
    /// is there, it gets no more keys.
    func popoverCloses(_ popover: TypeAheadPopover, on host: NSWindow?) {
        guard let host else { return }
        toldToClose.insert(PopoverOfWindow(popover: popover, host: ObjectIdentifier(host)))
        if shownHost === host, shown == popover { (closingPopover, closingHost, closedAt) = (shownWindow, host, now()) }
        if self.host === host, self.popover == popover { giveBack() }
    }

    /// The sheet on `host` has closed. Unless `work` opens another, the
    /// terminal has the keyboard again. Keys held for a sheet that was asked
    /// for since the close stay held.
    func sheetClosed(on host: NSWindow?, then work: () -> Void = {}) {
        closing = nil
        opensAnother = false
        isAfterSheet = true
        work()
        isAfterSheet = false
        if !opensAnother, waitsForClose, self.host === host { end() }
    }

    /// Whether a key press was taken and must go no further.
    func hold(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let window = target(of: event)
        trace(event, for: window)
        if !event.isARepeat {
            openingKey = nil
        } else if event.keyCode == openingKey {
            return true
        }
        // Other ⌘ chords are the menu bar's: one can open the popover again.
        if isForClosingPopover(event), event.timestamp - closedAt <= Self.closingTime {
            // The Tab behind would close, and its repeats can outlast the popover.
            if isCloseChord(event) {
                openingKey = event.keyCode
                return true
            }
            if !event.modifierFlags.contains(.command) || Self.buttonKeys.union(Self.deleteKeys).contains(event.keyCode) { return true }
        }
        guard let startedAt else {
            guard !event.isARepeat, let window, Self.startsSearch(event) else { return false }
            return startSearch(in: window, with: [event])
        }
        guard let window else { return false }
        if isForSearch {
            guard window === popoverWindow else { return false }
        } else {
            guard let host, window === host || window === closing || window === popoverWindow || window.sheetParent === host else { return false }
        }
        // The press's own time, so keys that waited behind a busy main thread count.
        guard event.timestamp - startedAt <= Self.limit else {
            giveBack()
            if event.isARepeat { return event.keyCode == openingKey }
            openingKey = nil
            return false
        }
        if event.isARepeat, event.modifierFlags.contains(.command) { return true }
        if popover != nil, !isForSearch, let host, let current = terminalWithKeyboard(host), current !== terminal {
            terminal = current
            terminalKeysStart = held.count
        }
        held.append(event)
        return true
    }

    /// The sheet `window` can take keys. It gets them on the next main-queue
    /// turn, because this comes from inside AppKit's focus change; keys
    /// pressed until then are held as well. If it has lost the keyboard by
    /// then (`isStillReady`), they wait until it is ready again.
    func sheetIsReady(_ window: NSWindow, isStillReady: @escaping @MainActor () -> Bool = { true }) {
        guard popover == nil, window !== closing else { return }
        if let parent = window.sheetParent, parent !== host { return }
        getsKeys(window, isStillReady: isStillReady)
    }

    /// `popover` of the Window `host` is in `window`. Only the one that was
    /// asked for gets the keys, once it `takesKeys`. `search` isn't kept alive.
    /// `close` and `hasContent` are kept until the next popover, so they must not
    /// keep this one's window or content alive: that holds the Window's Sessions.
    func popoverIsHere(_ popover: TypeAheadPopover, of host: NSWindow?, in window: NSWindow, search: TypeAheadSearch? = nil, close: @escaping @MainActor () -> Void = {},
                       hasContent: @escaping @MainActor () -> Bool = { true }, takesKeys: @escaping @MainActor () -> Bool) {
        // One that closes can report after the next one.
        guard !wasToldToClose(popover, on: host) else { return }
        (shown, shownHost, shownWindow, shownSearch) = (popover, host, window, search)
        (closeShown, shownHasContent) = (close, hasContent)
        if isForSearch {
            let hasField: @MainActor () -> Bool = { [weak window] in window.map { $0.isKeyWindow && Self.isInField($0) } ?? false }
            if window === popoverWindow, hasField() { getsKeys(window, isStillReady: hasField) }
            return
        }
        guard let host else { return }
        guard self.popover == popover, self.host === host else { return }
        popoverWindow = window
        if takesKeys() { getsKeys(window, isStillReady: takesKeys) }
    }

    private func getsKeys(_ window: NSWindow, isStillReady: @escaping @MainActor () -> Bool) {
        guard let startedAt, ready !== window else { return }
        guard now() - startedAt <= Self.staleAfter else { return end() }
        if popover != nil, !isForSearch { popoverTookKeysAt = now() }
        ready = window
        schedule { [weak self, weak window] in
            if let window { self?.deliver(to: window, isReady: isStillReady()) }
        }
    }

    private func deliver(to window: NSWindow, isReady: Bool) {
        guard ready === window else { return }
        ready = nil
        guard isReady else { return }
        let events = held, isPopover = popover != nil, isSearch = isForSearch
        end()
        var isDone = false
        isDelivering = true
        defer { isDelivering = false }
        // Return on a palette row opens the next sheet; the keys after it are
        // for that one.
        for (index, event) in events.enumerated() where !hold(event) {
            if isSearch {
                // One Return or Escape, unless it is the input method's.
                if isDone { continue }
                isDone = Self.buttonKeys.contains(event.keyCode) && (window.firstResponder as? NSTextView)?.hasMarkedText() != true
            } else if isPopover {
                // The first letter starts the search, with what follows.
                if !isDone, Self.startsSearch(event), startSearch(in: window, with: Array(events[index...])) { return }
                // The user hasn't seen the list yet: nothing in it is deleted
                // or changed, and it is chosen from or closed once.
                if isDone || !Self.isForPopover(event) {
                    isDone = true
                    continue
                }
                isDone = !Self.isPlainArrow(event)
            }
            delivering = event
            // What follows a shortcut wasn't typed for this popover.
            if (isSearch || isPopover), takesShortcut(event) { isDone = true } else { send(event, window) }
            delivering = nil
            // ⌘F
            if isPopover, isForSearch {
                held += events[(index + 1)...]
                return
            }
        }
        // The last key chose something or was dropped.
        if isDone, !isHolding { openingKey = events.last?.keyCode }
    }

    /// No popover came: its keys are the terminal's again, if that still has
    /// the keyboard. Only text, up to the first key that isn't: a Return typed
    /// for a list must not run the command at the prompt. Keys held for a sheet
    /// are dropped.
    private func giveBack() {
        // Typed in the popover, so never for the terminal.
        if isForSearch {
            logger.notice("the search field didn't get the keyboard: keys=\(self.held.count, privacy: .public) isKey=\(self.popoverWindow?.isKeyWindow == true, privacy: .public)")
            return end()
        }
        let events = held, host = host, terminal = terminal, start = terminalKeysStart
        let isStale = startedAt.map { now() - $0 > Self.staleAfter } ?? true
        end()
        // Its repeats go where its press went: a Return that is still down must not run the text given back.
        if let last = events.last { openingKey = last.keyCode }
        guard !isStale, let host, let terminal, host.isKeyWindow, host.attachedSheet == nil, terminalWithKeyboard(host) === terminal else { return }
        let text = events[start...].prefix(while: Self.isText)
        if !text.isEmpty, text.endIndex == events.endIndex { openingKey = nil }
        for event in text { sendBack(event, terminal) }
    }

    /// Not with Option: a terminal can take it for Alt, and Alt-A runs the
    /// command in zsh. A dead key has no characters.
    private static func isText(_ event: NSEvent) -> Bool {
        event.modifierFlags.isDisjoint(with: [.command, .control, .option]) && isPrinted(event)
    }

    /// A Space on a list or a button isn't the first letter of a search. With
    /// Option, and as a dead key, it can be.
    private static func startsSearch(_ event: NSEvent) -> Bool {
        event.modifierFlags.isDisjoint(with: [.command, .control]) && event.keyCode != spaceKey && event.characters != " " && isPrinted(event)
    }

    private static let spaceKey: UInt16 = 49

    /// For UI tests. Never what was typed.
    private func trace(_ event: NSEvent, for window: NSWindow?) {
        guard UITestDriver.tracesTypeAhead else { return }
        func name(_ window: NSWindow?) -> String {
            guard let window else { return "none" }
            return window === shownWindow ? shown.map { "popover(\($0))" } ?? "popover" : window === host || window === shownHost ? "host" : "\(type(of: window))"
        }
        UITestDriver.noteTypeAhead("""
            key: window=\(name(event.window)) target=\(name(window)) key=\(name(NSApp.keyWindow)) popoverIsKey=\(shownWindow?.isKeyWindow == true) \
            popoverIsVisible=\(shownWindow?.isVisible == true) hostIsKey=\(shownHost?.isKeyWindow == true) hostHasTerminal=\(shownHost.flatMap(terminalWithKeyboard) != nil) \
            startsSearch=\(Self.startsSearch(event)) isARepeat=\(event.isARepeat) hasSearch=\(shownSearch != nil) isHolding=\(isHolding) isForSearch=\(isForSearch) \
            isInField=\(shownWindow.map(Self.isInField) == true) wasToldToClose=\(shown.map { wasToldToClose($0, on: shownHost) } == true) \
            hostResponder=\(shownHost?.firstResponder.map { "\(type(of: $0))" } ?? "none")
            """)
    }

    private static func isPrinted(_ event: NSEvent) -> Bool {
        guard let characters = event.characters else { return false }
        // AppKit's function keys, such as the arrows, are in the private use area.
        return characters.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control && !(0xF700...0xF8FE).contains($0.value) }
    }

    private static let arrowKeys: Set<UInt16> = [123, 124, 125, 126]
    private static let deleteKeys: Set<UInt16> = [51, 117]

    private static func isPlainArrow(_ event: NSEvent) -> Bool {
        arrowKeys.contains(event.keyCode) && event.modifierFlags.isDisjoint(with: [.command, .control])
    }

    private static func isForPopover(_ event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command) { return !deleteKeys.contains(event.keyCode) }
        return !event.modifierFlags.contains(.control) && (arrowKeys.contains(event.keyCode) || buttonKeys.contains(event.keyCode))
    }

    /// What the app's keyDown monitor does with a key for a terminal, and then
    /// the terminal. The real release came before this, so one follows for a
    /// program that is told of releases.
    private static func sendBack(_ event: NSEvent, to terminal: NSView) {
        RemoteInputCue.noteKeyDown(event)
        SessionWorkCue.noteKeyDown(event)
        if !PasteDispatcher.holdKey(event) { terminal.keyDown(with: event) }
        guard let release = NSEvent.keyEvent(
            with: .keyUp, location: event.locationInWindow, modifierFlags: event.modifierFlags, timestamp: event.timestamp,
            windowNumber: event.windowNumber, context: nil, characters: event.characters ?? "",
            charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "", isARepeat: false, keyCode: event.keyCode) else { return }
        if !PasteDispatcher.holdKey(release) { terminal.keyUp(with: release) }
    }

    /// Return, Enter and Escape.
    private static let buttonKeys: Set<UInt16> = [36, 76, 53]

    /// The event itself, not a copy: a copy carries only its characters, so a
    /// dead key or an input method's key would be lost. Straight to the
    /// sheet, as `PasteRequests` does for a terminal, and chords first as key
    /// equivalents, as `NSApplication` does. A text field presses the default
    /// or the Cancel button through the application's current event, which
    /// isn't this one, so those keys go to the buttons first, unless an input
    /// method is composing: then they are its own.
    private static func send(_ event: NSEvent, to window: NSWindow) {
        let isChord = !event.modifierFlags.isDisjoint(with: [.command, .control])
        let editor = window.firstResponder as? NSTextView
        let isForButton = buttonKeys.contains(event.keyCode) && editor?.isFieldEditor == true && editor?.hasMarkedText() == false
        if isChord || isForButton, window.performKeyEquivalent(with: event) { return }
        if isChord, NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return }
        window.sendEvent(event)
    }

    func end() {
        startedAt = nil
        host = nil
        closing = nil
        ready = nil
        waitsForClose = false
        held = []
        popover = nil
        isForSearch = false
        popoverWindow = nil
        terminal = nil
        terminalKeysStart = 0
        timer?.cancel()
        timer = nil
    }
}

extension AppStateStore {
    /// The user's command opens a sheet on Window `id`: keys pressed from now
    /// on are for it. Call where the sheet is asked for, once it is certain,
    /// and from an event only.
    func sheetOpens(on id: WindowID, afterSheet: Bool = false) {
        typeAhead.begin(on: nsWindow(for: id), afterSheet: afterSheet)
    }

    /// From a sheet's `onDismiss`, with the `work` that can open the next one.
    func sheetClosed(on id: WindowID, then work: () -> Void = {}) {
        typeAhead.sheetClosed(on: nsWindow(for: id), then: work)
    }

    /// The user's command opens or closes `popover` on Window `id`. Returns
    /// whether it is shown from now on. Keys pressed after an opening are for
    /// it. Call once it is certain, and from an event only.
    func togglePopover(_ popover: TypeAheadPopover, isShown: Bool, on id: WindowID, opener: NSEvent? = NSApp?.currentEvent) -> Bool {
        if isShown {
            popoverCloses(popover, on: id)
            // A click leaves the key that was dropped just now.
            if opener?.type == .keyDown { typeAhead.noteOpeningKey(opener) }
        } else {
            typeAhead.takesShortcut = { [weak self] event in
                self.map { BattyShortcuts.handleInPopover(event, store: $0) } ?? false
            }
            typeAhead.begin(on: nsWindow(for: id), for: popover, opener: opener)
        }
        return !isShown
    }

    /// `isShown` of `popover` on Window `id`, for the popover itself and for its
    /// content: a change to false tells `typeAhead`, whether a key, a click
    /// outside or SwiftUI made it. Opens go through `togglePopover`.
    func popoverIsShown(_ popover: TypeAheadPopover, _ isShown: Binding<Bool>, on id: WindowID, closer: @escaping @MainActor () -> NSEvent? = { NSApp?.currentEvent }) -> Binding<Bool> {
        Binding(
            get: { isShown.wrappedValue },
            set: { [weak self] isOpen in
                let wasOpen = isShown.wrappedValue
                isShown.wrappedValue = isOpen
                guard let self, wasOpen, !isOpen else { return }
                // SwiftUI can report a close late. The current key can be the terminal's by then.
                let event = closer(), isPopoversKey = typeAhead.isKeyPressInPopover(event)
                popoverCloses(popover, on: id)
                if isPopoversKey { typeAhead.noteOpeningKey(event) }
            })
    }

    /// Something else than its toggle closes `popover` on Window `id`.
    func popoverCloses(_ popover: TypeAheadPopover, on id: WindowID) {
        typeAhead.popoverCloses(popover, on: nsWindow(for: id))
    }
}

extension View {
    /// Gives this sheet the keys that were pressed before it had the keyboard:
    /// once it is key, `isReady`, and one of its text fields is being edited.
    /// A sheet without such a field passes `inField: false`.
    func takesTypeAhead(when isReady: Bool = true, inField: Bool = true) -> some View {
        background {
            SheetKeyboardWatcher(isReady: isReady, inField: inField)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }

    /// The same for the content of a toolbar popover of the Window `host`:
    /// once it is key and `isReady`. With `search`, a letter typed on its list goes to that field.
    /// The Close Tab shortcut calls `close`.
    func takesTypeAhead(popover: TypeAheadPopover, in host: @escaping @MainActor () -> NSWindow?, when isReady: Bool = true, search: TypeAheadSearch? = nil, close: @escaping @MainActor () -> Void) -> some View {
        background {
            SheetKeyboardWatcher(isReady: isReady, inField: false, popover: popover, host: host, search: search, close: close)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }
}

extension EnvironmentValues {
    /// Test seam.
    @Entry var pickerTypeAhead = PickerTypeAhead.shared
}

/// Tells `PickerTypeAhead` when its window can take keys.
struct SheetKeyboardWatcher: NSViewRepresentable {
    var isReady = true
    var inField = true
    var popover: TypeAheadPopover?
    var host: @MainActor () -> NSWindow? = { nil }
    var search: TypeAheadSearch?
    var close: @MainActor () -> Void = {}

    func makeNSView(context: Context) -> WatcherView {
        let view = WatcherView()
        configure(view, context)
        return view
    }

    func updateNSView(_ nsView: WatcherView, context: Context) {
        configure(nsView, context)
        nsView.check()
    }

    private func configure(_ view: WatcherView, _ context: Context) {
        view.typeAhead = context.environment.pickerTypeAhead
        view.isReady = isReady
        view.inField = inField
        view.popover = popover
        view.host = host
        view.search = search
        view.close = close
    }

    final class WatcherView: NSView {
        var typeAhead = PickerTypeAhead.shared
        var isReady = true
        var inField = true
        var popover: TypeAheadPopover?
        var host: @MainActor () -> NSWindow? = { nil }
        var search: TypeAheadSearch?
        var close: @MainActor () -> Void = {}
        private var responder: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            responder = nil
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(check), name: NSWindow.didBecomeKeyNotification, object: window)
            responder = window.observe(\.firstResponder) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.check() }
            }
            check()
        }

        @objc func check() {
            guard let window else { return }
            if let popover {
                typeAhead.popoverIsHere(popover, of: host(), in: window, search: search, close: { [weak self] in self?.close() }, hasContent: { [weak self, weak window] in
                    window != nil && self?.window === window
                }) { [weak self] in self?.canTakeKeys == true }
                return
            }
            guard canTakeKeys else { return }
            typeAhead.sheetIsReady(window) { [weak self] in self?.canTakeKeys == true }
        }

        private var canTakeKeys: Bool {
            guard isReady, let window, window.isKeyWindow else { return false }
            return !inField || (window.firstResponder as? NSTextView)?.isFieldEditor == true
        }
    }
}
