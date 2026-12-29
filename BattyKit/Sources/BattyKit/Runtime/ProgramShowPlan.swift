// ProgramShowPlan.swift

import BattyChannelCore
import BelfryProtocol
import Foundation

/// What the Tab may do.
enum ShownAccess: Equatable {
    case type
    case watch(WatchReason)

    enum WatchReason: CaseIterable {
        /// The program asked for no more.
        case asked
        case otherDevice, otherTab, otherProgram, agent, notFromHere, notPermitted, noIfUncontrolled, signIn
    }

    var types: Bool { if case .watch = self { false } else { true } }

    var role: TerminalRole { types ? .controller : .observer }

    /// Whether Take Control is the user's in the new Tab, also when only the terminal's creator may
    /// control it: that is this Mac, and only this Mac's own state keeps the Tab from typing now.
    var leavesTakeControl: Bool { types || self == .watch(.otherTab) || self == .watch(.signIn) }

    /// What the Tab gets: what the rules say `now`, and never more than they said at first.
    func granted(now: ShownAccess) -> ShownAccess { types ? now : self }
}

extension ShownAccess.WatchReason {
    /// For the program, when it just started the terminal and the user has no Take Control in it: what
    /// `pane split` runs there would wait for nothing. Nil when it can still start.
    var neverStartsText: String? {
        switch self {
        case .notPermitted: "that Mac may only watch terminals on this server, so nobody could start it there"
        case .notFromHere: "another Mac opened this terminal, so the user could only watch a new one from it, and it would never start"
        case .asked, .otherDevice, .otherTab, .otherProgram, .agent, .noIfUncontrolled, .signIn: nil
        }
    }
}

/// Why one terminal isn't shown.
enum ShowRefusal: Equatable {
    case notListed, ended, unknownKind, changed
    /// It had a Tab in the Session at the first look, and has none any more.
    case left

    init?(_ found: RemoteTerminalLookup.Found?) {
        // First, so that the other answers don't tell that there is such a terminal.
        guard let found, found.access.maySee(found.terminal) else { self = .notListed; return }
        if case .exited = found.terminal.state { self = .ended; return }
        guard found.terminal.isAttachable else { self = .unknownKind; return }
        return nil
    }

    /// The same for a terminal that isn't there and one this Mac can't see.
    var programText: String {
        switch self {
        case .notListed: ChannelTerminalShow.notListedMessage
        case .ended: ChannelTerminalShow.endedMessage
        case .unknownKind: "that terminal is of a kind or in a state that this version of Batty doesn't know"
        case .changed: "that terminal isn't the same one any more"
        case .left: "its Tab isn't in this terminal's Session any more"
        }
    }

    var reason: ChannelTerminalsShown.Terminal.Reason {
        switch self {
        case .notListed: .notListed
        case .ended: .ended
        case .unknownKind: .unknownKind
        case .changed, .left: .changed
        }
    }
}

/// What one `terminal.show` leads to, terminal by terminal, in the order of the request. What
/// opens and the answers are made from it, so that they can't disagree.
struct ProgramShowPlan {
    /// A Tab that shows a terminal.
    struct Shown: Equatable {
        var tabID: UUID
        var paneID: UUID
        var role: TerminalRole
        var isNew = false
        /// Only for a new Session.
        var sessionID: UUID?
        /// For a new Session, and for the one that `terminal.show` brings to the front.
        var isFocused: Bool?
        /// For the program, when it should be in front and isn't.
        var whyNotFocused: String?
    }

    enum Item {
        case open(RemoteTerminalLookup.Found, ShownAccess)
        case shown(Shown)
        case refused(ShowRefusal)
    }

    struct Entry {
        let terminalID: String
        let item: Item
    }

    let entries: [Entry]
    /// Panes that a column gets. Decided once.
    let paneCount: Int

    static let lowestPaneRows = 8

    /// As many Panes as fit below each other in the height of one with `askingRows`, so that each
    /// has about five lines beside its Tab strip and status line. Not known counts as enough.
    static func paneCount(terminals: Int, askingRows: Int?) -> Int {
        guard let askingRows else { return terminals }
        return min(terminals, max(1, (askingRows + 2) / lowestPaneRows))
    }

    /// `items` in one group for each Pane, one below the other. The last takes what is left over.
    static func columns<Element>(_ items: [Element], paneCount: Int) -> [[Element]] {
        guard !items.isEmpty else { return [] }
        let single = items.prefix(max(0, min(paneCount, items.count) - 1)).map { [$0] }
        return single + [Array(items.dropFirst(single.count))]
    }

    var openCount: Int { openIDs.count }

    var openIDs: [String] {
        entries.compactMap { if case .open = $0.item { $0.terminalID } else { nil } }
    }

    // MARK: - Before it opens

    /// What becomes of an entry at the second look at the server: never more than at the first.
    static func recheck(
        _ item: Item, now found: RemoteTerminalLookup.Found?, shown: Shown?, access: (RemoteTerminalLookup.Found) -> ShownAccess
    ) -> Item {
        switch item {
        case .refused: return item
        case .shown: return shown.map { .shown($0) } ?? .refused(.left)
        case .open(let before, let allowed):
            if let shown { return .shown(shown) }
            if let refusal = ShowRefusal(found) { return .refused(refusal) }
            guard let found, isSameTerminal(found.terminal, before.terminal) else { return .refused(.changed) }
            return .open(found, allowed.granted(now: access(found)))
        }
    }

    /// What no program can change on a running terminal. Titles and folders
    /// change by themselves.
    static func isSameTerminal(_ a: TerminalInfo, _ b: TerminalInfo) -> Bool {
        a.id == b.id && a.createdAt == b.createdAt && a.creator == b.creator && a.client == b.client && a.parent == b.parent
            && a.command == b.command
    }

    // MARK: - For the program

    /// `ok` when any of them is shown. Nothing may be left to open.
    static func outcome(_ entries: [Entry]) -> RemoteRequestOutcome {
        let refusals = entries.compactMap { entry in if case .refused(let refusal) = entry.item { (entry.terminalID, refusal) } else { nil } }
        guard refusals.count < entries.count else {
            if refusals.count == 1 { return .failed(refusals[0].1.programText) }
            return .failed(refusals.map { "\($0.0): \($0.1.programText)" }.joined(separator: "; "))
        }
        return .ok(result(entries), message: nil)
    }

    static func result(_ entries: [Entry]) -> ChannelJSON? {
        try? ChannelJSON(encoding: ChannelTerminalsShown(terminals: entries.compactMap { entry in
            switch entry.item {
            case .open: nil
            case .shown(let shown):
                .init(terminalID: entry.terminalID, tabID: shown.tabID, paneID: shown.paneID, role: shown.role.rawValue, isNew: shown.isNew,
                      sessionID: shown.sessionID, focused: shown.isFocused, message: shown.whyNotFocused)
            case .refused(let refusal): .init(terminalID: entry.terminalID, notShown: refusal.reason, message: refusal.programText)
            }
        }))
    }
}
