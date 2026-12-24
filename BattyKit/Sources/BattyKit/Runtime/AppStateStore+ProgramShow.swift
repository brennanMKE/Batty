// AppStateStore+ProgramShow.swift

import BattyChannelCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProgramShow")

/// `terminal.show`: a program in a remote terminal asks to show another terminal of the same
/// server. The program names only an id; what the question says about the terminal comes from the
/// server, asked when the request arrives and again on Allow.
extension AppStateStore {
    /// What the Tab may do, which the question says.
    enum ShownAccess: Equatable {
        case type
        case watch(WatchReason?)

        enum WatchReason { case otherDevice, otherTab, otherProgram, agent, signIn }

        var role: TerminalRole { self == .type ? .controller : .observer }
    }

    private enum ShowRefusal: Error {
        case notListed, ended, unknownKind, noAnswer, changed

        init?(_ answer: RemoteTerminalLookup.Answer) {
            switch answer {
            case .noAnswer: self = .noAnswer
            case .notListed: self = .notListed
            case .found(let found):
                // First, so that the other answers don't tell that there is such a terminal.
                guard found.access.maySee(found.terminal) else { self = .notListed; return }
                if case .exited = found.terminal.state { self = .ended; return }
                guard found.terminal.isAttachable else { self = .unknownKind; return }
                return nil
            }
        }

        /// The same for a terminal that isn't there and one this Mac can't see.
        var programText: String {
            switch self {
            case .notListed: ChannelTerminalShow.notListedMessage
            case .ended: "that terminal has ended"
            case .unknownKind: "that terminal is of a kind or in a state that this version of Batty doesn't know"
            case .noAnswer: "couldn't ask the server about it"
            case .changed: "that terminal isn't the one the question was about any more"
            }
        }

        func userText(server: String) -> String {
            switch self {
            case .notListed: String(localized: "The terminal couldn't be opened: \(server) doesn't list it any more.")
            case .ended: String(localized: "The terminal couldn't be opened: it has ended.")
            case .unknownKind: String(localized: "The terminal couldn't be opened: this version of Batty doesn't know its kind.")
            case .noAnswer: String(localized: "The terminal couldn't be opened: \(server) didn't answer.")
            case .changed: String(localized: "The terminal wasn't opened: it isn't the one you were asked about any more.")
            }
        }
    }

    /// What one request leaves behind until it ends.
    @MainActor
    private final class Attempt {
        var release: UUID?
        var lookup: RemoteTerminalLookup?
        var bellID: UUID?
    }

    /// Asks the server, then the user. The Tab's place for a request is taken before the lookup, so
    /// a second request is `busy`, and whatever ends a question ends the lookup too. Event-origin only.
    func askToShow(
        _ show: ChannelTerminalShow, requestID: UUID, requester: String?, at location: WindowRuntime.BellLocation,
        answer: @escaping @MainActor (RemoteRequestReply) -> Void
    ) {
        guard let remote = location.tab.remote else { return }
        let offers = remote.requestOffers
        let (tabID, server) = (location.tab.id, remote.server)
        // Before the lookup, so that nothing is learned from the answer.
        guard !offers.declinesShow(of: show.terminalID) else { return answer(.outcome(.declined)) }
        if let shown = shownAlready(show.terminalID, at: location) { return answer(.outcome(.ok(shown, message: nil))) }

        let attempt = Attempt()
        let reservation = offers.reserve(requestID: requestID, onEnd: { [weak self, weak remote] in
            if let release = attempt.release { TerminalHostStore.shared.removeReleaseObserver(release) }
            attempt.lookup?.cancel()
            if let bellID = attempt.bellID { self?.markBellSeen(id: bellID) }
            remote?.hideRequestNotice()
        }, answer: answer)
        guard let reservation else { return answer(.busy) }
        // Every way of closing a Tab releases its terminal view.
        attempt.release = TerminalHostStore.shared.addReleaseObserver(forTabID: tabID) { [weak offers] in
            offers?.withdraw()
            // `onEnd` won't come if the Tab goes while its terminal is opened.
            if let release = attempt.release { TerminalHostStore.shared.removeReleaseObserver(release) }
        }
        attempt.lookup = lookUp(show.terminalID, on: server, for: offers) { [weak self, weak offers] found in
            guard let self, let offers else { return }
            // Finds the Tab again: it may be in another Session by now.
            guard !isQuitting(), let location = controllingLocation(ofTab: tabID),
                  let remote = location.tab.remote, remote.server.pin == server.pin
            else { return offers.finish(reservation, nil) }
            if let refusal = ShowRefusal(found) { return offers.finish(reservation, .outcome(.failed(refusal.programText))) }
            guard case .found(let found) = found else { return }
            if let shown = shownAlready(show.terminalID, at: location) {
                return offers.finish(reservation, .outcome(.ok(shown, message: nil)))
            }
            let access = shownAccess(show.mode, found, on: server)
            guard offers.ask(
                reservation, serverName: remote.server.name, requester: requester,
                change: showing(show, found, access, from: location),
                prepare: { [weak self] in
                    guard let self, let location = controllingLocation(ofTab: tabID), location.tab.remote?.server.pin == server.pin
                    else { return .gone(nil) }
                    if let shown = shownAlready(show.terminalID, at: location) { return .done(shown) }
                    return .change(showing(show, found, access, from: location))
                })
            else { return }
            logger.info("program show: tab=\(tabID, privacy: .public) offered")
            remote.requestArrived(isShowing: isShowing(location))
            guard offers.mayRing else { return }
            attempt.bellID = recordProgramQuestion(
                tabID: tabID, message: String(localized: "A program on \(remote.server.name) asks to show another terminal"))
            if attempt.bellID != nil { offers.noteRang() }
        }
    }

    private func lookUp(
        _ terminalID: String, on server: RemoteServerRef, for offers: RemoteRequestOffers,
        finish: @escaping @MainActor (RemoteTerminalLookup.Answer) -> Void
    ) -> RemoteTerminalLookup {
        let lookup = RemoteTerminalLookup(terminalID: terminalID, server: server, calls: remoteCalls, clientName: belfryClientName,
                                          clock: offers.clock) { [weak self] answer in
            // The account it names decides whether typing needs a sign-in.
            if case .found(let found) = answer { self?.remoteServerDirectory.noteAccess(pin: server.pin, access: found.access) }
            finish(answer)
        }
        offers.latestLookup = lookup
        return lookup
    }

    /// The answer when the requesting Tab's Session shows the terminal. A Tab of another Session
    /// is never told, not even that there is one.
    private func shownAlready(_ terminalID: String, at location: WindowRuntime.BellLocation) -> ChannelJSON? {
        guard let pin = location.tab.remote?.server.pin else { return nil }
        for pane in location.session.tree.allPanes {
            for tab in pane.tabs {
                guard let remote = tab.remote, remote.server.pin == pin, remote.terminalID == terminalID,
                      remote.connection.isConnectedOrConnecting else { continue }
                let role = if case .live(let role) = remote.connection { role } else { tab.remoteBridge?.persistedRecord?.role ?? .observer }
                return Self.shownAnswer(terminalID, tab: tab.id, pane: pane.id, role: role, changed: false)
            }
        }
        return nil
    }

    private static func shownAnswer(_ terminalID: String, tab: UUID, pane: UUID, role: TerminalRole, changed: Bool) -> ChannelJSON? {
        try? ChannelJSON(encoding: ChannelTerminalShown(terminalID: terminalID, tabID: tab, paneID: pane, role: role.rawValue, changed: changed))
    }

    /// Whether the new Tab may type, by the rules its first attach follows
    /// (`RemoteTerminalBridge.probeRole`), so that the question promises no more than it gets.
    private func shownAccess(_ mode: ChannelTerminalShow.Mode, _ found: RemoteTerminalLookup.Found, on server: RemoteServerRef) -> ShownAccess {
        let (terminal, access) = (found.terminal, found.access)
        guard mode == .control, access.permissions.contains(.controlOwn), case .device(_, let creator) = terminal.creator,
              creator == access.deviceKeyHash else { return .watch(nil) }
        if remoteInputOwner(pin: server.pin, terminalID: terminal.id) == .person { return .watch(.otherTab) }
        switch RemoteAttachRole.control(of: terminal, myKeyHash: access.deviceKeyHash) {
        case .held: return .watch(.otherDevice)
        case .mine: return .watch(.otherProgram)
        case .free: break
        }
        // An agent types through Batty without holding control, so the server can't say so. Take
        // Control in the new Tab takes over from it.
        guard RemoteAgentLabels.of(terminal) == nil else { return .watch(.agent) }
        guard found.keepsControlOfOthers else { return .watch(nil) }
        return remoteSignInNeeded(pin: server.pin) == nil ? .type : .watch(.signIn)
    }

    // MARK: - The question

    private func showing(
        _ show: ChannelTerminalShow, _ found: RemoteTerminalLookup.Found, _ access: ShownAccess, from location: WindowRuntime.BellLocation
    ) -> PreparedProgramChange {
        let (tabID, remote) = (location.tab.id, location.tab.remote)
        let question = RemoteRequestQuestion(
            sessionID: location.session.id,
            title: String(localized: "A program on \(remote?.server.name ?? "") wants to show another terminal"),
            rows: Self.showRows(show, found, access, from: remote?.terminalID, home: remote?.home),
            note: String(localized: "Closing the new Tab doesn't end the terminal. Check what it shows before you type a password or approve anything."),
            action: .allow,
            kind: .show(terminalID: show.terminalID))
        return PreparedProgramChange(question: question) { [weak self] finish in
            guard let self, let remote else { return finish(.failed(nil)) }
            _ = lookUp(show.terminalID, on: remote.server, for: remote.requestOffers) { [weak self] now in
                finish(self?.openShown(show, asked: found, access, now: now, beside: tabID, on: remote.server) ?? .failed(nil))
            }
        }
    }

    /// Every value from the server or the program stands in a row of its own. The program's reason
    /// is last, so that it can't push a fact away.
    static func showRows(
        _ show: ChannelTerminalShow, _ found: RemoteTerminalLookup.Found, _ access: ShownAccess, from asking: String?, home: String?
    ) -> [RemoteRequestQuestion.Row] {
        let info = found.terminal
        func row(_ label: String, _ value: String) -> RemoteRequestQuestion.Row { .init(label: label, before: nil, after: value) }
        func cut(_ value: String?) -> String { ChannelText.shortenedInMiddle(ChannelText.clean(value ?? ""), to: 200) }
        // Stricter than `RemoteTerminalOwnership.isOwn`: any program on the server can take a local
        // client's name, and a missing name says nothing.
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
        let opens = switch show.placement {
        case .tab: String(localized: "In a new Tab beside this one")
        case .right: String(localized: "In a new Pane to the right")
        case .down: String(localized: "In a new Pane below")
        }
        let youCan = switch access {
        case .type: String(localized: "Type in it")
        case .watch(nil): String(localized: "Only watch it")
        case .watch(.otherDevice?): String(localized: "Only watch it: another device controls it")
        case .watch(.otherTab?): String(localized: "Only watch it: another Tab on this Mac controls it")
        case .watch(.otherProgram?): String(localized: "Only watch it: another program on this Mac controls it")
        case .watch(.agent?): String(localized: "Only watch it: an agent controls it")
        case .watch(.signIn?): String(localized: "Only watch it: typing in it needs a new sign-in")
        }
        var rows = [
            row(String(localized: "Terminal"), ChannelText.shortened(ChannelText.clean(RemoteTerminalRegistry.name(of: info)), to: ChannelLimits.tabTitle)),
            row(isCommandKnown ? String(localized: "Runs") : String(localized: "Says it runs"), cut(info.command)),
            row(String(localized: "Folder"), cut(info.workingDirectory.map { shownFolder($0, home: home) })),
            row(String(localized: "Started"), started),
            row(String(localized: "Opens"), opens),
            row(String(localized: "You can"), youCan),
        ]
        if let reason = show.reason { rows.append(row(String(localized: "The program says"), reason)) }
        return rows
    }

    private static func shownFolder(_ path: String, home: String?) -> String {
        guard let home, home.count > 1, path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    // MARK: - After Allow

    /// Opens the Tab, or nothing. By now it is the user's own action, so it goes on when the
    /// requesting terminal's connection or control went away; not when its Tab is gone, the server's
    /// setting became Never, or Batty is quitting.
    private func openShown(
        _ show: ChannelTerminalShow, asked: RemoteTerminalLookup.Found, _ access: ShownAccess, now: RemoteTerminalLookup.Answer,
        beside tabID: UUID, on server: RemoteServerRef
    ) -> RemoteRequestOutcome {
        guard !isQuitting(),
              RemoteHostRequestPolicyStore.programPolicy(pin: server.pin, defaults: preferences) != .never,
              let location = windows.lazy.compactMap({ $0.locate(tabID: tabID) }).first, let remote = location.tab.remote
        else { return .failed(nil) }
        if let shown = shownAlready(show.terminalID, at: location) { return .ok(shown, message: nil) }

        func refused(_ refusal: ShowRefusal) -> RemoteRequestOutcome {
            remote.showRequestFailure(refusal.userText(server: remote.server.name))
            return .failed(refusal.programText)
        }
        if let refusal = ShowRefusal(now) { return refused(refusal) }
        guard case .found(let found) = now else { return .failed(nil) }
        guard Self.isSameTerminal(found.terminal, asked.terminal) else { return refused(.changed) }

        let role: TerminalRole = access == .type ? shownAccess(show.mode, found, on: server).role : .observer
        var spec = remoteTabSpecFactory(remote.server, .attach(terminalID: show.terminalID, role: role))
        // Also when somebody took control since the question: the user agreed to type.
        spec.isAgreedToControl = access == .type
        spec.knownDescription = found.terminal.description
        guard let opened = showRemoteTerminal(spec, beside: tabID, placement: show.placement) else { return .failed(nil) }
        logger.notice("program show: tab=\(tabID, privacy: .public) opened tab=\(opened.tab.id, privacy: .public) role=\(role.rawValue, privacy: .public)")
        return .ok(Self.shownAnswer(show.terminalID, tab: opened.tab.id, pane: opened.pane.id, role: role, changed: true), message: nil)
    }

    /// What the question said and no program can change on a running terminal. Titles and folders
    /// change by themselves.
    private static func isSameTerminal(_ a: TerminalInfo, _ b: TerminalInfo) -> Bool {
        a.id == b.id && a.createdAt == b.createdAt && a.creator == b.creator && a.client == b.client && a.parent == b.parent
            && a.command == b.command
    }
}
