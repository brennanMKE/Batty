// AppStateStore+CloseRemoteTab.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "CloseRemoteTab")

/// One close of a remote Tab, from the user's key, click or answer until the
/// Tab is gone or stays. It is about this bridge and this terminal only.
@MainActor
final class RemoteCloseRun {
    let tabID: UUID
    let bridge: RemoteTerminalBridge
    let terminalID: String
    let server: RemoteServerRef
    /// What had been typed when the user chose to close.
    let typedAtStart: UInt64
    let inputAtStart: Date?
    /// The end request is out.
    var isEnding = false
    var task: Task<Void, Never>?
    var look: RemoteForegroundLook?
    /// What the server last said about the terminal.
    var listed: (info: TerminalInfo, access: RemoteServerAccess)?
    /// Answers whatever the run waits for.
    var stopWaiting: (() -> Void)?
    private(set) var isDropped = false

    init?(tab: TabRuntime) {
        guard let bridge = tab.remoteBridge, let remote = tab.remote, let terminalID = remote.terminalID else { return nil }
        tabID = tab.id
        self.bridge = bridge
        self.terminalID = terminalID
        server = remote.server
        typedAtStart = bridge.typedSequence
        inputAtStart = remote.lastInputAt
    }

    /// The Tab closed, so later answers count for nothing.
    func drop() {
        isDropped = true
        stopWaiting?()
        stopWaiting = nil
    }
}

/// What the server and the Tab say about closing it.
enum RemoteCloseCheck: Equatable {
    case alone(ForegroundActivity)
    case notAlone
    /// The server has no such terminal, or it has ended.
    case gone
    /// Not both answers came, or not in time.
    case failed(needsSignIn: Bool)
}

enum RemoteCloseEnd: Equatable {
    /// The terminal has ended or was gone already, and the Tab is closed.
    case ended
    case noAnswer
    /// Batty quits, the Tab changed, or Remote Terminals or the pairing is off.
    case notSent
    case failed(RemoteTerminalError)
}

/// One answer of a server, for every terminal on it that is being closed.
struct RemoteCloseListing: Sendable {
    /// Nil when the server didn't say.
    var terminals: [TerminalInfo]?
    var access: RemoteServerAccess?
    var needsSignIn = false

    static let none = RemoteCloseListing()
}

/// What the checks of one close of several Tabs share.
struct RemoteCloseShared {
    var listing: Task<RemoteCloseListing, Never>
    /// Finished when the time is up.
    var limit: Task<Void, Never>
}

extension AppStateStore {
    /// For the list, the device and the process together.
    static let remoteCloseCheckLimit: Duration = .seconds(2)
    static let remoteCloseEndLimit: Duration = .seconds(10)
    /// From the server's yes until Batty closes the Tab itself.
    static let remoteCloseExitLimit: Duration = .seconds(2)
    /// What was typed just before the key may not have started yet.
    static let remoteCloseTypingSettles: TimeInterval = 1

    /// What the user's close of `tab` does, from what is known here already.
    /// Asks no server and writes nothing, so views may call it.
    func closeEffect(of tab: TabRuntime) -> RemoteCloseEffect {
        guard let remote = tab.remote, remote.keepsRunningOnServer else { return .onlyCloses }
        let pin = remote.server.pin
        let facts = closeFacts(of: tab)
        guard facts.isInControl, let terminalID = facts.terminalID, listedEndStillApplies(pin: pin),
              let known = remoteTerminalRegistry.known(pin: pin, terminalID: terminalID),
              RemoteCloseRule.isAlone(info: known.info, tab: facts, access: known.access, myClient: belfryClientName) else { return .disconnects }
        return .ends
    }

    private func closeFacts(of tab: TabRuntime) -> RemoteCloseRule.Tab {
        guard let remote = tab.remote, let bridge = tab.remoteBridge else {
            return RemoteCloseRule.Tab(terminalID: nil, isInControl: false, isShownTwice: false, isAgreed: false, isRunMember: false)
        }
        // The model follows the bridge a moment later.
        let isInControl = remote.connection == .live(.controller) && bridge.currentConnection == .live(.controller) && !remote.isSilent
        return RemoteCloseRule.Tab(
            terminalID: remote.terminalID,
            isInControl: isInControl,
            isShownTwice: isInControl && remoteTabs().contains {
                $0.id != tab.id && $0.remote?.server.pin == remote.server.pin && $0.remote?.terminalID == remote.terminalID
            },
            isAgreed: bridge.isAgreed,
            isRunMember: tab.runSlot != nil || bridge.isRunMember)
    }

    /// A close by an item or button that said `effect`. An open menu keeps its
    /// titles while the server's list changes, and one that said **Disconnect**
    /// never ends the terminal.
    func closeTab(id tabID: UUID, asShown effect: RemoteCloseEffect) {
        if effect == .disconnects {
            disconnectTab(id: tabID)
        } else {
            requestCloseTab(id: tabID)
        }
    }

    /// ⌘W, the close button or Close Tab on a remote Tab. Only
    /// `WindowRuntime.requestCloseTab` calls it. A second one while the first
    /// is under way does nothing.
    func closeRemoteTabForUser(_ tabID: UUID) {
        guard let tab = remoteTabs().first(where: { $0.id == tabID }), let window = window(holdingTab: tabID),
              remoteClosesInFlight[tabID] == nil else { return }
        guard closeEffect(of: tab) == .ends else { return window.closeTab(id: tabID) }
        // End Remote Terminal is doing it, or asks in a moment.
        guard remoteEndsInFlight[tabID] == nil else { return }
        startRemoteClose(of: tab) { store, run in
            await store.decideRemoteClose(run, isAnswer: false, looksAtProcess: true)
        }
    }

    /// **End Terminal** or **Sign In and End…** in the question.
    func confirmRemoteClose(_ request: PendingCloseRequest) {
        guard case .remoteTab(let tabID) = request.kind, let asked = request.remote,
              let tab = remoteTabs().first(where: { $0.id == tabID }), let bridge = tab.remoteBridge,
              ObjectIdentifier(bridge) == asked.bridge, tab.remote?.terminalID == asked.terminalID,
              remoteClosesInFlight[tabID] == nil else {
            logger.notice("close confirm dropped: the Tab changed while the question showed")
            return
        }
        startRemoteClose(of: tab) { store, run in
            if asked.needsSignIn {
                guard await store.signInToRemoteServer(run.server, recent: true) else { return }
            }
            // The question named no program, so one that runs by now is asked about.
            await store.decideRemoteClose(run, isAnswer: true, looksAtProcess: !asked.namesActivity)
        }
    }

    private func startRemoteClose(of tab: TabRuntime, _ work: @escaping @MainActor (AppStateStore, RemoteCloseRun) async -> Void) {
        guard let run = RemoteCloseRun(tab: tab) else { return }
        logger.notice("close of tab \(run.tabID, privacy: .public) is checked: terminal \(run.terminalID, privacy: .public)")
        remoteClosesInFlight[run.tabID] = run
        tab.remote?.isClosing = true
        run.task = Task { [weak self, weak tab] in
            guard let self else { return }
            await work(self, run)
            guard remoteClosesInFlight[run.tabID] === run else { return }
            remoteClosesInFlight[run.tabID] = nil
            tab?.remote?.isClosing = false
        }
    }

    /// `isAnswer`: the user chose to end the terminal in the question. Then the
    /// Tab stays, and says so, when that can't be done.
    private func decideRemoteClose(_ run: RemoteCloseRun, isAnswer: Bool, looksAtProcess: Bool) async {
        let check = await checkRemoteClose(run, looksAtProcess: looksAtProcess)
        guard let tab = tab(of: run), !isQuitting() else { return logger.notice("close dropped") }
        switch check {
        case .gone:
            logger.notice("close: the terminal is gone")
            closeTabUnrecorded(id: run.tabID)
            remoteTerminalRegistry.noteChanged(pin: run.server.pin)
        case .notAlone where isAnswer:
            tab.remote?.showRequestFailure(RemoteTabStatusText.notEndedUsedElsewhere(server: run.server.name))
        case .notAlone:
            logger.notice("close: the terminal isn't the user's alone and keeps running")
            closeTab(id: run.tabID)
        case .failed where isAnswer:
            tab.remote?.showRequestFailure(RemoteTabStatusText.notEndedCouldNotCheck(server: run.server.name))
        case .failed(let needsSignIn):
            askAboutRemoteClose(run, activity: .unknown, needsSignIn: needsSignIn || remoteSignInNeeded(pin: run.server.pin) != nil)
        case .alone(let activity):
            let needsSignIn = !isAnswer && remoteSignInNeeded(pin: run.server.pin) != nil
            if needsSignIn || (looksAtProcess && activity != .idle) {
                return askAboutRemoteClose(run, activity: activity, needsSignIn: needsSignIn)
            }
            switch await endRemoteTerminal(for: run) {
            case .ended, .notSent: break
            case .noAnswer: tab.remote?.showRequestFailure(RemoteTabStatusText.endNotAnswered(server: run.server.name))
            case .failed(let error) where !isAnswer && error.category == .needsSignIn:
                askAboutRemoteClose(run, activity: .idle, needsSignIn: true)
            case .failed(let error): tab.remote?.showRequestFailure(error.message)
            }
        }
    }

    /// The Tab the run is about, while it is still the same one.
    func tab(of run: RemoteCloseRun) -> TabRuntime? {
        guard !run.isDropped, let tab = remoteTabs().first(where: { $0.id == run.tabID }),
              tab.remoteBridge === run.bridge, tab.remote?.terminalID == run.terminalID else { return nil }
        return tab
    }

    /// In the Window that has the Tab now. Nothing happens when that one shows a sheet.
    private func askAboutRemoteClose(_ run: RemoteCloseRun, activity: ForegroundActivity, needsSignIn: Bool) {
        guard let tab = tab(of: run), let window = window(holdingTab: run.tabID),
              canAskAboutClose(in: window) else {
            logger.notice("close dropped: the window shows another sheet")
            return
        }
        window.pendingCloseRequest = PendingCloseRequest.closingRemote(
            tabID: run.tabID, title: TabTitleFormatter.chipTitle(for: tab), server: run.server.name, activity: activity,
            needsSignIn: needsSignIn, terminalID: run.terminalID, bridge: ObjectIdentifier(run.bridge))
    }

    func canAskAboutClose(in window: WindowRuntime) -> Bool {
        window.pendingCloseRequest == nil && window.pendingRemoteEnd == nil && window.pendingTakeOver == nil
            && window.remoteSheet == nil && !windowHasAttachedSheet(window.id)
    }

    /// Asks the server for its list, this Mac's access and the program in
    /// front, all after the user's key. Asks the user nothing and ends nothing.
    func checkRemoteClose(_ run: RemoteCloseRun, looksAtProcess: Bool, shared: RemoteCloseShared? = nil) async -> RemoteCloseCheck {
        let lookup = FirstAnswer<RemoteCloseListing>()
        let front = FirstAnswer<ForegroundActivity>()
        let giveUp = {
            lookup.give(.none)
            front.give(.unknown)
        }
        run.stopWaiting = giveUp
        if run.isDropped { giveUp() }
        let clock = remoteCloseClock
        let limit = Task {
            if let shared { await shared.limit.value } else { await clock.sleep(for: Self.remoteCloseCheckLimit) }
            if !Task.isCancelled { giveUp() }
        }
        Task { [weak self] in
            if let shared { return lookup.give(await shared.listing.value) }
            if let answer = await self?.lookUpForClose(server: run.server) { lookup.give(answer) }
        }
        let looking = looksAtProcess ? lookAtProcess(for: run, clock: clock, front) : nil
        defer {
            limit.cancel()
            looking?.cancel()
            run.look?.cancel()
            run.look = nil
            run.stopWaiting = nil
        }
        let listing = await lookup.get()
        run.listed = nil
        guard let terminals = listing.terminals else { return .failed(needsSignIn: listing.needsSignIn) }
        guard let info = terminals.first(where: { $0.id == run.terminalID }) else { return .gone }
        if case .exited = info.state { return .gone }
        guard let access = listing.access else { return .failed(needsSignIn: listing.needsSignIn) }
        run.listed = (info, access)
        guard isAlone(info, access: access, for: run) else { return .notAlone }
        guard looksAtProcess else { return .alone(.unknown) }
        let activity = await front.get()
        return stillHolds(.alone(activity), for: run)
    }

    /// `check` with what the Tab knows by now: control can have moved, or the
    /// user can have typed, since the server answered.
    func stillHolds(_ check: RemoteCloseCheck, for run: RemoteCloseRun) -> RemoteCloseCheck {
        guard case .alone(let activity) = check else { return check }
        guard let listed = run.listed, isAlone(listed.info, access: listed.access, for: run) else { return .notAlone }
        return .alone(hasTyped(since: run) ? .unknown : activity)
    }

    private func isAlone(_ info: TerminalInfo, access: RemoteServerAccess, for run: RemoteCloseRun) -> Bool {
        guard let tab = tab(of: run) else { return false }
        return RemoteCloseRule.isAlone(info: info, tab: closeFacts(of: tab), access: access, myClient: belfryClientName)
    }

    private func hasTyped(since run: RemoteCloseRun) -> Bool {
        run.bridge.typedSequence != run.typedAtStart || tab(of: run)?.remote?.lastInputAt != run.inputAtStart
    }

    /// Waits first when the user typed just before the key: that command may
    /// not have started yet.
    private func lookAtProcess(for run: RemoteCloseRun, clock: any SchedulingClock, _ front: FirstAnswer<ForegroundActivity>) -> Task<Void, Never> {
        let age = tab(of: run)?.remote?.secondsSinceInput ?? Self.remoteCloseTypingSettles
        let wait = Self.remoteCloseTypingSettles - max(0, age)
        let data = remoteViewData
        return Task {
            if wait > 0 { await clock.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return }
            let look = RemoteForegroundLook(data: data, server: run.server, terminalID: run.terminalID)
            run.look = look
            front.give(await look.result())
        }
    }

    /// One listing and one access check made now. Unlike `lookUpListedEnd`, no
    /// older access stands in for a device call that failed.
    func lookUpForClose(server: RemoteServerRef) async -> RemoteCloseListing {
        let calls = remoteCalls
        async let listing = RemoteTerminalQuery.terminals(calls, server.target)
        async let device = RemoteTerminalQuery.device(calls, server.target)
        let (terminals, deviceInfo) = await (listing, device)
        var found = RemoteCloseListing()
        func note(_ error: GatewayCallError) {
            let shown = RemoteTerminalError(error, operation: .terminate, serverName: server.name)
            logger.notice("close: \(server.logLabel, privacy: .public) couldn't be asked: \(shown.kind.rawValue, privacy: .public)")
            if shown.category == .needsSignIn { found.needsSignIn = true }
        }
        switch terminals {
        case .success(let listed): found.terminals = listed
        case .failure(let error): note(error)
        }
        switch deviceInfo {
        case .success(let device): found.access = RemoteServerAccess(server: nil, device: device, clientName: belfryClientName)
        case .failure(let error): note(error)
        }
        return found
    }

    /// Sends the end, unless something changed that forbids it, and closes the
    /// Tab once the terminal has ended. Says nothing to the user. Nothing is
    /// awaited between the caller's check and the send.
    func endRemoteTerminal(for run: RemoteCloseRun) async -> RemoteCloseEnd {
        guard let tab = tab(of: run), !isQuitting(), listedEndStillApplies(pin: run.server.pin) else {
            logger.notice("close: nothing is ended, since Batty quits or the server is gone")
            return .notSent
        }
        let clock = remoteCloseClock
        let answer = FirstAnswer<Result<Void, GatewayCallError>?>()
        run.stopWaiting = { answer.give(nil) }
        run.isEnding = true
        let sent = run.bridge.endOnServer(only: run.terminalID)
        Task { [weak self] in
            if let result = await self?.finishRemoteEnd(sent, tabID: run.tabID, pin: run.server.pin) { answer.give(result) }
        }
        let limit = Task {
            await clock.sleep(for: Self.remoteCloseEndLimit)
            if !Task.isCancelled { answer.give(nil) }
        }
        let result = await answer.get()
        limit.cancel()
        if run.isDropped { return .ended }
        switch result {
        case nil:
            run.isEnding = false
            return .noAnswer
        case .failure(let error)?:
            run.isEnding = false
            return .failed(RemoteTerminalError(error, operation: .terminate, serverName: run.server.name))
        case .success?:
            await closeOnceEnded(run, tab: tab, clock: clock)
            return .ended
        }
    }

    /// The exit closes a Tab that was shown. One that wasn't stays on "Ended",
    /// and an exit can be missed, so this closes the Tab then.
    private func closeOnceEnded(_ run: RemoteCloseRun, tab: TabRuntime, clock: any SchedulingClock) async {
        let over = FirstAnswer<Bool>()
        run.stopWaiting = { over.give(true) }
        tab.remote?.onEnded = { over.give(true) }
        if case .ended = run.bridge.currentConnection { over.give(true) }
        let limit = Task {
            await clock.sleep(for: Self.remoteCloseExitLimit)
            if !Task.isCancelled { over.give(true) }
        }
        _ = await over.get()
        limit.cancel()
        tab.remote?.onEnded = nil
        guard self.tab(of: run) != nil, !isQuitting() else { return }
        closeTabUnrecorded(id: run.tabID)
    }
}
