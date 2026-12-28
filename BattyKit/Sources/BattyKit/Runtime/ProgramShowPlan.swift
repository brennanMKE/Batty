// ProgramShowPlan.swift

import BattyChannelCore
import BelfryProtocol
import Foundation

/// What the Tab may do, which the question says.
enum ShownAccess: Equatable {
    case type
    /// Another Tab of this Mac controls the terminal, and watches from Allow on.
    case typeMovingControl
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

    /// What the Tab gets on Allow: what the rules say `now`, and never more than the question said.
    func granted(now: ShownAccess) -> ShownAccess {
        switch (self, now) {
        case (.watch, _): self
        // The question didn't say that control moves.
        case (.type, .typeMovingControl): .watch(.otherTab)
        case (.type, _), (.typeMovingControl, _): now
        }
    }

    func words(afterSignIn: Bool) -> String {
        switch (self, afterSignIn) {
        case (.type, false): String(localized: "Type in it")
        case (.type, true): String(localized: "Type in it, after you sign in")
        case (.typeMovingControl, false): String(localized: "Type in it. Control moves here from another Tab on this Mac.")
        case (.typeMovingControl, true): String(localized: "Type in it, after you sign in. Control moves here from another Tab on this Mac.")
        case (.watch(let reason), _): reason.words.map { String(localized: "Only watch it: \($0)") } ?? String(localized: "Only watch it")
        }
    }
}

extension ShownAccess.WatchReason {
    /// Nil when there is nothing to explain.
    var words: String? {
        switch self {
        case .asked: nil
        case .otherDevice: String(localized: "another device controls it")
        case .otherTab: String(localized: "another Tab on this Mac controls it")
        case .otherProgram: String(localized: "another program on this Mac controls it")
        case .agent: String(localized: "an agent controls it")
        case .notFromHere: String(localized: "it wasn't started from this Mac")
        case .notPermitted: String(localized: "this Mac may only watch on this server")
        // The server may only have failed to say so.
        case .noIfUncontrolled: String(localized: "Belfry on the server may need an update")
        case .signIn: String(localized: "typing in it needs a new sign-in")
        }
    }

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
    case notListed, ended, unknownKind, changed, declined
    /// It had a Tab in the Session when the question was asked, and has none any more.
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
        case .ended: "that terminal has ended"
        case .unknownKind: "that terminal is of a kind or in a state that this version of Batty doesn't know"
        case .changed: "that terminal isn't the same one any more"
        case .declined: "the user chose Don't Allow for it less than 10 minutes ago"
        case .left: "its Tab isn't in this terminal's Session any more"
        }
    }

    var reason: ChannelTerminalsShown.Terminal.Reason {
        switch self {
        case .notListed: .notListed
        case .ended: .ended
        case .unknownKind: .unknownKind
        case .changed, .left: .changed
        case .declined: .declined
        }
    }

    /// In the question, before anything was tried.
    func questionText(server: String) -> String {
        switch self {
        case .notListed: String(localized: "\(server) doesn't list it, or this Mac may not see it")
        case .ended: String(localized: "It has ended")
        case .unknownKind: String(localized: "This version of Batty doesn't know its kind")
        case .changed: String(localized: "It isn't the one you were asked about any more")
        case .declined: String(localized: "You chose Don't Allow for it less than 10 minutes ago")
        case .left: String(localized: "Its Tab isn't in this Session any more")
        }
    }

    /// After Allow, in a list of several terminals.
    fileprivate func shortText(server: String) -> String {
        switch self {
        case .notListed: String(localized: "\(server) doesn't list it any more")
        case .ended: String(localized: "it has ended")
        case .unknownKind: String(localized: "this version of Batty doesn't know its kind")
        case .changed: String(localized: "it isn't the one you were asked about any more")
        case .declined: String(localized: "you chose Don't Allow for it")
        case .left: String(localized: "its Tab isn't in this Session any more")
        }
    }

    /// After Allow, when the question was about this one only.
    fileprivate func userText(server: String) -> String {
        switch self {
        case .notListed: String(localized: "The terminal couldn't be opened: \(server) doesn't list it any more.")
        case .ended: String(localized: "The terminal couldn't be opened: it has ended.")
        case .unknownKind: String(localized: "The terminal couldn't be opened: this version of Batty doesn't know its kind.")
        case .changed, .declined, .left: String(localized: "The terminal wasn't opened: it isn't the one you were asked about any more.")
        }
    }
}

/// What one `terminal.show` leads to, terminal by terminal, in the order of the request. The
/// question, what Allow opens and the answers are all made from it, so that they can't disagree.
struct ProgramShowPlan {
    /// A Tab that shows a terminal.
    struct Shown: Equatable {
        var tabID: UUID
        var paneID: UUID
        var role: TerminalRole
        /// The Tab's title, for a terminal that the server doesn't list.
        var title = ""
        var isNew = false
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
    /// Panes that a column gets. Decided once, for the question.
    let paneCount: Int
    /// Typing in any terminal of this server needs a sign-in first.
    var needsSignIn = false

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

    /// Whether Allow opens anything to type in.
    var opensToType: Bool {
        entries.contains { if case .open(_, let access) = $0.item { access.types } else { false } }
    }

    var openIDs: [String] {
        entries.compactMap { if case .open = $0.item { $0.terminalID } else { nil } }
    }

    // MARK: - On Allow

    /// What becomes of an entry on Allow: never more than the question said.
    static func onAllow(
        _ item: Item, now found: RemoteTerminalLookup.Found?, shown: Shown?, access: (RemoteTerminalLookup.Found) -> ShownAccess
    ) -> Item {
        switch item {
        case .refused: return item
        case .shown: return shown.map { .shown($0) } ?? .refused(.left)
        case .open(let asked, let said):
            if let shown { return .shown(shown) }
            if let refusal = ShowRefusal(found) { return .refused(refusal) }
            guard let found, isSameTerminal(found.terminal, asked.terminal) else { return .refused(.changed) }
            return .open(found, said.granted(now: access(found)))
        }
    }

    /// What the question said and no program can change on a running terminal. Titles and folders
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
                .init(terminalID: entry.terminalID, tabID: shown.tabID, paneID: shown.paneID, role: shown.role.rawValue, isNew: shown.isNew)
            case .refused(let refusal): .init(terminalID: entry.terminalID, notShown: refusal.reason, message: refusal.programText)
            }
        }))
    }

    // MARK: - For the user

    /// What Allow does less than the question said, or nil. `now` has an entry for each of `entries`,
    /// from `onAllow`.
    func shortfall(_ now: [Entry], server: String) -> String? {
        var notOpened: [(Entry, ShowRefusal)] = []
        var onlyWatched: [String] = []
        for (said, now) in zip(entries, now) {
            switch (said.item, now.item) {
            case (.refused, _): continue
            case (_, .refused(let refusal)): notOpened.append((said, refusal))
            case (.open(_, let asked), .open(_, .watch(let reason))) where asked.types:
                onlyWatched.append("\(Self.name(of: said, limit: ChannelLimits.shortTabTitle)) (\(reason.words ?? ""))")
            default: continue
            }
        }
        if entries.count == 1, !notOpened.isEmpty { return notOpened[0].1.userText(server: server) }
        let list = notOpened.map { "\(Self.name(of: $0.0, limit: ChannelLimits.shortTabTitle)) (\($0.1.shortText(server: server)))" }
        let sentences = [
            list.isEmpty ? nil : String(localized: "Not opened: \(list.joined(separator: ", "))."),
            onlyWatched.isEmpty ? nil : String(localized: "Only to watch: \(onlyWatched.joined(separator: ", "))."),
        ].compactMap(\.self)
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }

    private static func name(of entry: Entry, limit: Int = ChannelLimits.tabTitle) -> String {
        let name = switch entry.item {
        case .open(let found, _): RemoteTerminalRegistry.name(of: found.terminal)
        case .shown(let shown): shown.title
        case .refused: ""
        }
        let clean = ChannelText.shortened(ChannelText.clean(name), to: limit)
        return clean.isEmpty ? entry.terminalID : clean
    }

    /// `asking`: the requesting terminal. `home`: the home folder on the server.
    func question(
        _ show: ChannelTerminalShow, server: String, sessionID: UUID, asking: String?, home: String?
    ) -> RemoteRequestQuestion {
        let reason = show.reason.map { Self.row(String(localized: "The program says"), $0) }
        let opens = Self.row(String(localized: "Opens"), opensText(show.placement))
        let isOne = openCount == 1
        let title = isOne
            ? String(localized: "A program on \(server) wants to show another terminal")
            : String(localized: "A program on \(server) wants to show \(openCount) terminals")
        let note = if isOne {
            String(localized: "Closing the new Tab doesn't end the terminal. Check what it shows before you type a password or approve anything.")
        } else if show.placement == .tab {
            String(localized: "Closing a Tab doesn't end its terminal. Check what each one shows before you type a password or approve anything.")
        } else {
            String(localized: "Closing a Pane doesn't end its terminal. Check what each one shows before you type a password or approve anything.")
        }
        var rows = [opens]
        var groups: [RemoteRequestQuestion.Group] = []
        if entries.count == 1, case .open(let found, let access) = entries[0].item {
            let name = ChannelText.shortened(ChannelText.clean(RemoteTerminalRegistry.name(of: found.terminal)), to: ChannelLimits.tabTitle)
            rows = [Self.row(String(localized: "Terminal"), name)] + Self.facts(found, asking: asking, home: home) + [opens, youCan(access)]
        } else {
            groups = entries.map { group($0, server: server, asking: asking, home: home) }
        }
        return RemoteRequestQuestion(
            sessionID: sessionID, title: title, rows: rows + (reason.map { [$0] } ?? []), groups: groups, note: note, action: .allow,
            kind: .show(terminalIDs: show.terminalIDs))
    }

    private func group(_ entry: Entry, server: String, asking: String?, home: String?) -> RemoteRequestQuestion.Group {
        let rows = switch entry.item {
        case .open(let found, let access): [youCan(access)] + Self.facts(found, asking: asking, home: home)
        case .shown(let shown):
            [Self.row(String(localized: "Open already"), shown.role == .controller
                    ? String(localized: "In this Session. It stays there, and you can type in it.")
                    : String(localized: "In this Session. It stays there, and you can only watch it."))]
        case .refused(let refusal): [Self.row(String(localized: "Not shown"), refusal.questionText(server: server))]
        }
        return .init(title: Self.name(of: entry), rows: rows)
    }

    private func opensText(_ placement: ChannelTerminalShow.Placement) -> String {
        let count = openCount
        switch placement {
        case .tab:
            return count == 1 ? String(localized: "In a new Tab beside this one") : String(localized: "In \(count) new Tabs beside this one")
        case .down: return String(localized: "In a new Pane below")
        case .right:
            let last = count - paneCount + 1
            return switch (paneCount, last) {
            case (_, 1) where count == 1: String(localized: "In a new Pane to the right")
            case (1, _): String(localized: "In a new Pane to the right, with \(count) Tabs")
            case (_, 1): String(localized: "In \(count) new Panes to the right, one below the other")
            default: String(localized: "In \(paneCount) new Panes to the right, one below the other. The last one has \(last) Tabs.")
            }
        }
    }

    private static func row(_ label: String, _ value: String) -> RemoteRequestQuestion.Row { .init(label: label, before: nil, after: value) }

    private func youCan(_ access: ShownAccess) -> RemoteRequestQuestion.Row {
        Self.row(String(localized: "You can"), access.words(afterSignIn: needsSignIn))
    }

    /// Every value from the server stands in a row of its own.
    private static func facts(_ found: RemoteTerminalLookup.Found, asking: String?, home: String?) -> [RemoteRequestQuestion.Row] {
        let info = found.terminal
        func cut(_ value: String?, to limit: Int = 200) -> String { ChannelText.shortenedInMiddle(ChannelText.clean(value ?? ""), to: limit) }
        // Stricter than `RemoteTerminalOwnership.isOwn`: a missing name says nothing.
        let isBattys = if case .device(_, let creator) = info.creator {
            creator == found.access.deviceKeyHash && info.client == found.access.clientName
        } else { false }
        let date = info.createdAt.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        // `parent` first: such a terminal has this Mac's key too, and Belfry alone sets it.
        let started = switch info.parent {
        case let parent? where parent == asking: String(localized: "\(date), from this terminal")
        case _?: String(localized: "\(date), from another terminal")
        case nil: isBattys ? String(localized: "\(date), by Batty on this Mac") : String(localized: "\(date), by another program")
        }
        // Belfry has the real command only of what a device started itself. On the server the program
        // that starts a terminal chooses the text (`belfry create --display`).
        let isCommandKnown = if case .device = info.creator { info.parent == nil } else { false }
        return [
            row(isCommandKnown ? String(localized: "Runs") : String(localized: "Says it runs"), cut(info.command, to: ChannelPane.commandLimit)),
            row(String(localized: "Folder"), cut(info.workingDirectory.map { shownFolder($0, home: home) })),
            row(String(localized: "Started"), started),
        ]
    }

    private static func shownFolder(_ path: String, home: String?) -> String {
        guard let home, home.count > 1, path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }
}
