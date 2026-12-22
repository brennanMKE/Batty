// RemoteTabModel.swift

import AppKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import GhosttyTerminal
import Observation
import OSLog
import SwiftUI

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteTabModel")

/// A remote Tab's connection as the UI reads it. Written only from the
/// bridge's state changes (event-origin), hopped to the main actor.
@MainActor
@Observable
public final class RemoteTabModel {
    /// Connecting and reconnecting show in the Pane only after this long,
    /// so a quick reconnect doesn't flash.
    static let stripDelay: Duration = .seconds(2)
    /// Refused input closes its burst after this long without more.
    static let burstQuiet: Duration = .seconds(3)
    static let readOnlyHintDuration: Duration = .seconds(4)
    static let linkNoticeDuration: Duration = .seconds(4)
    static let requestNoticeDuration: Duration = .seconds(8)
    /// At most one request notice in this long, so a program that asks again and again can't keep it up.
    static let requestNoticeInterval: TimeInterval = 60
    /// How long the missed-output sentence stays after a reconnect.
    static let missedOutputDuration: Duration = .seconds(10)
    /// A demotion this soon after a key interrupted typing.
    static let typingWindow: TimeInterval = 10
    /// An unanswered link offer is declined after this long: under
    /// Belfry's 10 s wait for an `open/1` answer, after which the server
    /// answers no-answer itself and the program gives up.
    static let linkAskTimeout: Duration = .seconds(8)
    /// Where link answers go; set once by `TabRuntime`.
    @ObservationIgnored weak var linkBridge: RemoteTerminalBridge?
    /// Links opened without asking, per Tab, within `linkRateWindow`.
    static let linkRateLimit = 5
    static let linkRateWindow: TimeInterval = 60
    /// Notifications that programs asked for, per Tab, within `notificationRateWindow`.
    static let notificationRateLimit = 5
    static let notificationRateWindow: TimeInterval = 10

    public private(set) var server: RemoteServerRef
    /// The create request's folder on the server; nil for an attach.
    public let requestedWorkingDirectory: String?
    public private(set) var terminalID: String?
    public private(set) var connection: RemoteConnectionState = .connecting
    /// The controller's grid, from `geometry`.
    public private(set) var lastGrid: TerminalGrid?
    /// The grid this Tab draws at while it observes: `lastGrid` while the
    /// stream is or was last an observer's, nil while controlling. A Tab
    /// that reconnects, stops or ends keeps it, so its screen stays right.
    public private(set) var observedGrid: TerminalGrid?
    public private(set) var metadata: TerminalMetadata?
    /// The server user's home, when a create reply showed it.
    public private(set) var home: String?
    /// Kept for the remote terminals list; never shown in the Session row.
    public private(set) var status: TerminalStatusReport?
    /// How a Project slot found its terminal; nil for other Tabs and until
    /// the bridge resolves it.
    public private(set) var slotResolution: SlotResolution?
    /// The Project slot terminal another device or the server started, while
    /// this Tab observes it; nil otherwise. Offers Start My Own.
    public private(set) var observedSlot: ObservedSlot?
    /// Why the last Start My Own went back to observing.
    public private(set) var startOwnError: GatewayCallError?
    /// Why the last Take Control went back to observing.
    public private(set) var takeControlError: RemoteStopReason?
    /// Who controls the terminal, as last looked up while observing.
    public private(set) var control: RemoteControlInfo?
    /// Why the last Forget failed, while the Tab stays ended.
    public private(set) var forgetError: GatewayCallError?
    /// The Pane's one-line strip; nil while live.
    public private(set) var stripText: String?
    /// Bumped once per demotion and once per burst of refused input; the
    /// chip pulses its glyph on each change.
    public private(set) var glyphPulse = 0
    /// The once-per-Mac read-only callout under the chip.
    public private(set) var readOnlyHintVisible = false
    /// The last screen is dimmed: reconnecting, can't connect or gone, once
    /// the strip shows, so a quick reconnect doesn't flash. Clears with it.
    public private(set) var dimsScreen = false
    /// A link a remote program asked to open, waiting for the user.
    private(set) var pendingLinkOffer: RemoteLinkOffer?
    /// A Show or Change request waiting for the user.
    let requestOffers: RemoteRequestOffers
    /// One short line over the Pane while this Tab is in front: a ⌘-clicked path was copied, or a
    /// program is asking.
    private(set) var notice: String?

    @ObservationIgnored private let clock: any SchedulingClock
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let linkOpener: any URLOpening
    @ObservationIgnored private var linkOfferAnswer: (@MainActor (RemoteLinkAnswer) -> Void)?
    /// Declines the offer when it times out; tests await it.
    @ObservationIgnored private(set) var linkOfferTask: Task<Void, Never>?
    @ObservationIgnored private var recentLinkOpens: [Date] = []
    @ObservationIgnored private var recentNotifications: [Date] = []
    /// The pending delayed strip write; tests await it.
    @ObservationIgnored private(set) var stripTask: Task<Void, Never>?
    /// Called once the server refuses to let this Mac create the terminal.
    @ObservationIgnored var onCreateRefused: (@MainActor (RemoteServerRef) -> Void)?
    /// One-shot waiters for the first reported folder. Ignored by
    /// observation: registering one must not invalidate views.
    @ObservationIgnored private var workingDirectoryWaiters: [UUID: @MainActor (String?) -> Void] = [:]
    /// One-shot callbacks waiting for `terminalID`, keyed by their token.
    @ObservationIgnored private var terminalIDWaiters: [UUID: @MainActor (String?) -> Void] = [:]
    @ObservationIgnored private var lastAppliedSequence: UInt64 = 0
    @ObservationIgnored private var lastDemotion: RemoteDemotion?
    @ObservationIgnored private var lastMissedOutput: RemoteMissedOutput?
    /// When the user last aimed a key, paste or drop at this Tab.
    @ObservationIgnored private(set) var lastInputAt: Date?
    /// Open while a burst of refused input lasts; tests await it.
    @ObservationIgnored private(set) var burstTask: Task<Void, Never>?
    /// Hides the read-only callout; tests await it.
    @ObservationIgnored private(set) var hintTask: Task<Void, Never>?
    /// Hides the notice; tests await it.
    @ObservationIgnored private(set) var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var noticeIsForRequest = false
    @ObservationIgnored private var lastRequestNoticeAt: Date?
    @ObservationIgnored var copyPath: @MainActor (String) -> Void = { HyperlinkOpener.copyToPasteboard($0) }
    @ObservationIgnored var announceNotice: @MainActor (String) -> Void = {
        AccessibilityNotification.Announcement($0).post()
    }
    /// Another client took control while the user was typing here; gets
    /// who took it, when the server said.
    @ObservationIgnored var onDemotionWhileTyping: (@MainActor (String?) -> Void)?
    /// Says *Read-only* to VoiceOver, once per burst.
    @ObservationIgnored var announceReadOnly: @MainActor () -> Void = {
        AccessibilityNotification.Announcement(String(localized: "Read-only")).post()
    }
    /// Called when `dimsScreen` changes, from a stream event or the strip's delay.
    @ObservationIgnored var onDimsScreenChange: (@MainActor (Bool) -> Void)?
    /// Called from `apply` when `observedGrid` changes.
    @ObservationIgnored var onObservedGridChange: (@MainActor (TerminalGrid?) -> Void)?
    @ObservationIgnored private var displaysAsObserver = false
    @ObservationIgnored private let localNetworkHint: @MainActor (String) -> RemoteLocalNetworkHint?
    /// Read only, never computed, from `statusLine` and the strip: those run in view bodies.
    @ObservationIgnored private(set) var currentHint: RemoteLocalNetworkHint?
    @ObservationIgnored private var slotResolutionWaiters: [@MainActor (SlotResolution?) -> Void] = []

    /// `terminalID` is the terminal an attach or restore already names, so a
    /// Process Status following this Tab finds it before the Tab first shows.
    /// `knownDescription` is the terminal's description as the Remote
    /// Terminals list knows it, so a Reconnect Tab is titled at once.
    init(server: RemoteServerRef, requestedWorkingDirectory: String? = nil, terminalID: String? = nil, clock: any SchedulingClock = SystemClock(),
         knownDescription: String? = nil,
         localNetworkHint: @escaping @MainActor (String) -> RemoteLocalNetworkHint? = { _ in nil },
         defaults: UserDefaults = .standard,
         linkOpener: any URLOpening = NSWorkspace.shared) {
        self.server = server
        self.defaults = defaults
        self.linkOpener = linkOpener
        self.localNetworkHint = localNetworkHint
        self.requestedWorkingDirectory = requestedWorkingDirectory
        self.terminalID = terminalID
        self.clock = clock
        requestOffers = RemoteRequestOffers(clock: clock)
        if let knownDescription { metadata = TerminalMetadata(description: knownDescription) }
    }

    /// A link request from the server, decided by the server's policy.
    /// `answer` is called exactly once. Event-origin only.
    func receiveLinkRequest(_ request: RemoteLinkRequest, answer: @escaping @MainActor (RemoteLinkAnswer) -> Void) {
        switch RemoteHostRequestPolicyStore.policy(.openLink, pin: server.pin, defaults: defaults) {
        case .never:
            answer(.declined)
        case .open:
            let now = clock.now
            recentLinkOpens.removeAll { now.timeIntervalSince($0) >= Self.linkRateWindow }
            guard recentLinkOpens.count < Self.linkRateLimit else {
                answer(.declined)
                return
            }
            recentLinkOpens.append(now)
            answer(HyperlinkOpener.openRemoteLink(request.url, workspace: linkOpener) ? .opened : .declined)
        case .ask:
            // Behind an open question the link's 8 s would run out unseen.
            guard pendingLinkOffer == nil, !requestOffers.isQuestionOpen else {
                answer(.declined)
                return
            }
            let id = UUID().uuidString
            pendingLinkOffer = RemoteLinkOffer(id: id, url: request.url, serverName: server.name)
            linkOfferAnswer = answer
            let clock = clock
            linkOfferTask = Task { [weak self] in
                await clock.sleep(for: Self.linkAskTimeout)
                guard !Task.isCancelled, let self, pendingLinkOffer?.id == id else { return }
                finishLinkOffer(.declined)
            }
        }
    }

    /// Nil when a program may post a notification now, which then counts; otherwise the seconds
    /// until it may. A reconnect doesn't start it over.
    func admitNotification() -> Int? {
        let now = clock.now
        // A time in the future means that the clock was set back.
        recentNotifications.removeAll { !(0..<Self.notificationRateWindow).contains(now.timeIntervalSince($0)) }
        if recentNotifications.count >= Self.notificationRateLimit, let oldest = recentNotifications.first {
            return Int((Self.notificationRateWindow - now.timeIntervalSince(oldest)).rounded(.up))
        }
        recentNotifications.append(now)
        return nil
    }

    /// The user's choice on the popover of offer `id`, or its dismissal. Does nothing once that
    /// offer has ended, whatever is waiting by then. Event-origin only.
    func resolveLinkOffer(_ id: RemoteLinkOffer.ID, open: Bool) {
        guard let offer = pendingLinkOffer, offer.id == id else { return }
        let opened = open && HyperlinkOpener.openRemoteLink(offer.url, workspace: linkOpener)
        finishLinkOffer(opened ? .opened : .declined)
    }

    /// Declines a waiting offer, for a Tab closing or a stream going away.
    func cancelLinkOffer() {
        guard pendingLinkOffer != nil else { return }
        finishLinkOffer(.declined)
    }

    private func finishLinkOffer(_ result: RemoteLinkAnswer) {
        linkOfferTask?.cancel()
        let answer = linkOfferAnswer
        linkOfferAnswer = nil
        pendingLinkOffer = nil
        answer?(result)
    }

    /// A link the user ⌘-clicked: web links open on this Mac, a path is
    /// copied because its file is on the server. Event-origin only.
    func openLink(_ text: String, kind: TerminalOpenURLKind) {
        switch RemoteTabLink.remoteTabLink(text, kind: kind) {
        case .open(let url):
            _ = linkOpener.open(url)
        case .copyPath(let path):
            copyPath(path)
            showNotice(RemoteTabStatusText.pathCopied(server: server.name), for: Self.linkNoticeDuration)
        case .refuse:
            logger.warning("refused a link in a remote Tab")
        }
    }

    private func showNotice(_ text: String, for duration: Duration, isForRequest: Bool = false) {
        notice = text
        noticeIsForRequest = isForRequest
        announceNotice(text)
        noticeTask?.cancel()
        let clock = clock
        noticeTask = Task { [weak self] in
            await clock.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            notice = nil
        }
    }

    /// What a new request does besides showing its mark, and the only place that decides it. It
    /// doesn't open the question: a popover takes the keyboard, so keys meant for the terminal
    /// would go to the question. `isShowing` says that the user can see this Tab's terminal.
    /// Event-origin only.
    func requestArrived(isShowing: Bool) {
        guard isShowing else { return }
        let now = clock.now
        if let lastRequestNoticeAt, now.timeIntervalSince(lastRequestNoticeAt) < Self.requestNoticeInterval { return }
        lastRequestNoticeAt = now
        showNotice(RemoteTabStatusText.requestNotice(server: server.name), for: Self.requestNoticeDuration, isForRequest: true)
    }

    /// Takes the request notice down early, once the bubble it points to is gone or was clicked.
    func hideRequestNotice() {
        guard notice != nil, noticeIsForRequest else { return }
        noticeTask?.cancel()
        notice = nil
    }

    /// The user went to the question: the mark, the Tab's menu or VoiceOver. A link offer that is
    /// up comes first. Event-origin only.
    func openRequestQuestion() {
        guard pendingLinkOffer == nil else { return }
        requestOffers.openQuestion()
        hideRequestNotice()
    }

    /// What the popover on this Tab's chip shows. A question never opens over a link offer, and a
    /// link is declined while a question is open, so there is at most one.
    var chipQuestion: RemoteChipQuestion? {
        if let pendingLinkOffer { return .link(pendingLinkOffer) }
        if requestOffers.isQuestionOpen, let offer = requestOffers.offer { return .request(offer) }
        return nil
    }

    /// The user closed the popover that showed `question` (a click elsewhere, Escape). That is
    /// Don't Open for a link and no answer to a request. Does nothing if something else is up by
    /// now. Event-origin only.
    func dismissChipQuestion(_ question: RemoteChipQuestion) {
        guard question.id == chipQuestion?.id else { return }
        switch question {
        case .link(let offer): resolveLinkOffer(offer.id, open: false)
        case .request: requestOffers.closeQuestion()
        }
    }

    /// A restored Tab knows only its server's pin until the paired servers
    /// load; this gives it the short name. Event-origin only.
    func updateServerName(_ name: String) {
        guard server.name != name else { return }
        server.name = name
        guard stripText != nil else { return }
        // A live Tab's strip, the missed-output sentence, names no server.
        if case .live = connection { return }
        stripText = strip(for: connection)
    }

    /// The strip for `state`; an ended Tab whose Forget failed says why.
    private func strip(for state: RemoteConnectionState) -> String {
        if case .ended = state, let forgetError { return RemoteTabStatusText.forgetText(forgetError, server: server.name) }
        return RemoteTabStatusText.strip(state, server: server.name, hint: currentHint)
    }

    /// Calls `body` once with the server-reported folder, once the stream is
    /// live, or with nil if the terminal stops or ends first. A folder from a
    /// create reply or terminal list is known before any stream opens, and
    /// a startup command typed then would be dropped, so the answer waits
    /// for a live stream.
    func whenWorkingDirectoryKnown(_ body: @escaping @MainActor (String?) -> Void) -> UUID {
        let token = UUID()
        workingDirectoryWaiters[token] = body
        return token
    }

    func cancelWorkingDirectoryWait(_ token: UUID) {
        workingDirectoryWaiters[token] = nil
    }

    var hasWorkingDirectoryWaitersForTesting: Bool { !workingDirectoryWaiters.isEmpty }
    var hasTerminalIDWaitersForTesting: Bool { !terminalIDWaiters.isEmpty }

    private func notifyWorkingDirectoryWaiters() {
        guard !workingDirectoryWaiters.isEmpty else { return }
        let answer: String?
        if case .live = connection, let folder = metadata?.workingDirectory, !folder.isEmpty {
            answer = folder
        } else if hasStoppedOrEnded {
            answer = nil
        } else {
            return
        }
        let waiters = workingDirectoryWaiters.values
        workingDirectoryWaiters.removeAll()
        for waiter in waiters { waiter(answer) }
    }

    public var isConnectedOrConnecting: Bool { connection.isConnectedOrConnecting }

    public var statusLine: String {
        RemoteTabStatusText.statusLine(
            connection, server: server.name, observedSlot: observedSlot, startOwnError: startOwnError,
            takeControlError: takeControlError, control: control, forgetError: forgetError, hint: currentHint)
    }

    /// What the terminal is for (its Belfry description), ready to show; nil
    /// when it has none.
    public var terminalDescription: String? { RemoteTerminalDescription.display(metadata?.description) }

    /// The agent terminal's name and reason; nil for any other terminal.
    public var agent: RemoteAgentLabels? { control?.agent }

    /// The agent terminal's reason, under the status line.
    public var statusSubtitle: String? { RemoteTabStatusText.statusSubtitle(control: control) }

    /// Take Control or Observe Only, when one applies.
    func controlAction(gateOpen: Bool, canControlOnServer: Bool) -> RemoteTabControl.Action? {
        RemoteTabControl.available(
            connection: connection, observedSlot: observedSlot, control: control,
            gateOpen: gateOpen, canControlOnServer: canControlOnServer)
    }

    /// True while a live stream can end the terminal.
    public var canEndRemoteTerminal: Bool { RemoteTabControl.canEnd(connection, terminalID: terminalID) }

    /// Try Again applies.
    public var canRetry: Bool { RemoteTabControl.canRetry(connection) }
    var retryTitle: String { RemoteTabControl.retryTitle(connection) }

    /// Every per-Tab remote action that applies now.
    func offers(gateOpen: Bool, canControlOnServer: Bool) -> RemoteTabOffers {
        RemoteTabControl.offers(
            connection: connection, terminalID: terminalID, observedSlot: observedSlot, control: control,
            serverName: server.name, gateOpen: gateOpen, canControlOnServer: canControlOnServer)
    }

    /// The chip's glyph, its motion and tint, the title's dimming, and the
    /// tooltips, for a chip titled `title`.
    public func chipIndicator(title: String) -> BattyTabChip.RemoteIndicator {
        let (symbol, dimmed, rotates, titleDimmed, tint): (String, Bool, Bool, Bool, BattyTabChip.RemoteIndicator.Tint) = switch connection {
        case .live(.controller): (agent == nil ? "network" : "person.fill", false, false, false, .secondary)
        case .live(.observer), .live(.unknown): ("eye", false, false, false, .secondary)
        case .connecting, .reconnecting: ("arrow.triangle.2.circlepath", true, true, true, .secondary)
        case .stopped(.released), .stopped(.displaced): ("network.slash", false, false, true, .secondary)
        case .stopped, .unreachable: ("network.slash", false, false, true, .warning)
        case .ended: ("stop.circle", true, false, true, .secondary)
        }
        return BattyTabChip.RemoteIndicator(
            systemImage: symbol, dimmed: dimmed, rotates: rotates, titleDimmed: titleDimmed, tint: tint,
            help: RemoteTabStatusText.chipHelp(title: title, connection: connection, server: server.name, control: control),
            closeHelp: keepsRunningOnServer || connection == .stopped(.released) || connection == .stopped(.displaced) ? RemoteTabStatusText.closeHelp(server: server.name) : nil)
    }

    /// Whether the terminal still runs on its server once this Tab closes:
    /// live, connecting, reconnecting or unreachable.
    public var keepsRunningOnServer: Bool { connection.isConnectedOrConnecting }

    /// Calls `body` once, from a later `apply`, with the terminal id as soon
    /// as it is known, or with nil if the terminal stops or ends first. A
    /// caller that already sees an id or a stopped connection doesn't wait.
    func whenTerminalIDKnown(_ body: @escaping @MainActor (String?) -> Void) -> UUID {
        let token = UUID()
        terminalIDWaiters[token] = body
        return token
    }

    func cancelTerminalIDWait(_ token: UUID) {
        terminalIDWaiters[token] = nil
    }

    var hasStoppedOrEnded: Bool {
        switch connection {
        case .stopped, .ended: true
        default: false
        }
    }

    private func notifyTerminalIDWaiters() {
        guard !terminalIDWaiters.isEmpty else { return }
        let answer: String?
        if let terminalID {
            answer = terminalID
        } else if hasStoppedOrEnded {
            answer = nil
        } else {
            return
        }
        let waiters = terminalIDWaiters.values
        terminalIDWaiters.removeAll()
        for waiter in waiters { waiter(answer) }
    }

    /// Calls `body` once with how a Project slot found its terminal, or with
    /// nil if the Tab stops or ends first. Immediately when already known.
    func whenSlotResolved(_ body: @escaping @MainActor (SlotResolution?) -> Void) {
        if let slotResolution {
            body(slotResolution)
        } else if hasStoppedOrEnded {
            body(nil)
        } else {
            slotResolutionWaiters.append(body)
        }
    }

    private func notifySlotResolutionWaiters() {
        guard !slotResolutionWaiters.isEmpty, slotResolution != nil || hasStoppedOrEnded else { return }
        let waiters = slotResolutionWaiters
        slotResolutionWaiters.removeAll()
        for waiter in waiters { waiter(slotResolution) }
    }

    func apply(_ snapshot: RemoteTerminalSnapshot) {
        if snapshot.sequence != 0 {
            guard snapshot.sequence > lastAppliedSequence else { return }
            lastAppliedSequence = snapshot.sequence
        }
        defer { notifyWorkingDirectoryWaiters() }
        defer { notifySlotResolutionWaiters() }
        defer { notifyTerminalIDWaiters() }
        if terminalID != snapshot.terminalID { terminalID = snapshot.terminalID }
        if lastGrid != snapshot.grid { lastGrid = snapshot.grid }
        if metadata != snapshot.metadata { metadata = snapshot.metadata }
        if home != snapshot.home { home = snapshot.home }
        if status != snapshot.status { status = snapshot.status }
        if slotResolution != snapshot.slotResolution { slotResolution = snapshot.slotResolution }
        if observedSlot != snapshot.observedSlot { observedSlot = snapshot.observedSlot }
        if takeControlError != snapshot.takeControlError { takeControlError = snapshot.takeControlError }
        if control != snapshot.control { control = snapshot.control }
        if forgetError != snapshot.forgetError {
            forgetError = snapshot.forgetError
            if case .ended = connection, connection == snapshot.connection { stripText = strip(for: connection) }
        }
        if let demotion = snapshot.demotion, demotion != lastDemotion {
            lastDemotion = demotion
            glyphPulse += 1
            if let lastInputAt, clock.now.timeIntervalSince(lastInputAt) <= Self.typingWindow {
                onDemotionWhileTyping?(demotion.controllerName)
            }
        }
        if startOwnError != snapshot.startOwnError {
            startOwnError = snapshot.startOwnError
            if let error = startOwnError,
               RemoteTerminalError(error, operation: .create, serverName: server.name).kind == .cantCreate {
                onCreateRefused?(server)
            }
        }
        let missedOutput = snapshot.missedOutput.flatMap { $0 != lastMissedOutput ? $0 : nil }
        if let missedOutput { lastMissedOutput = missedOutput }
        if connection != snapshot.connection {
            switch snapshot.connection {
            case .unreachable, .stopped: currentHint = localNetworkHint(server.pin)
            default: currentHint = nil
            }
            connection = snapshot.connection
            updateStrip()
            if case .live = connection {} else { cancelLinkOffer() }
            if connection != .live(.controller) { requestOffers.withdraw() }
            if case .stopped(.createFailed(let error)) = connection,
               RemoteTerminalError(error, operation: .create, serverName: server.name).kind == .cantCreate {
                onCreateRefused?(server)
            }
        }
        if missedOutput != nil, case .live = connection { showMissedOutput() }
        updateObservedGrid(snapshot)
    }

    /// A live stream says which role draws; while not live, the role being
    /// attached does when it is an observer's (so a `geometry` before the
    /// replay sizes the surface first), and the last one holds otherwise.
    private func updateObservedGrid(_ snapshot: RemoteTerminalSnapshot) {
        switch snapshot.connection {
        case .live(let role): displaysAsObserver = role == .observer
        default: if snapshot.role == .observer { displaysAsObserver = true }
        }
        let grid = displaysAsObserver ? snapshot.grid : nil
        guard grid != observedGrid else { return }
        observedGrid = grid
        onObservedGridChange?(grid)
    }

    /// Says in the strip, for a while, that a reconnect's replay couldn't
    /// cover everything since the Tab last saw output.
    private func showMissedOutput() {
        stripTask?.cancel()
        stripText = RemoteTabStatusText.missedOutput
        let clock = clock
        stripTask = Task { [weak self] in
            await clock.sleep(for: Self.missedOutputDuration)
            guard !Task.isCancelled, let self, case .live = connection else { return }
            stripText = nil
        }
    }

    /// A key, paste or drop the user aimed at this Tab. On an observer it is
    /// refused: the glyph pulses and VoiceOver hears *Read-only* once per
    /// burst, which closes after `burstQuiet` without input; `showHint` is
    /// asked once per burst whether the one-time callout shows. Event-origin
    /// only.
    func noteUserInput(showHint: () -> Bool) {
        lastInputAt = clock.now
        guard case .live(.observer) = connection else { return }
        if burstTask == nil {
            glyphPulse += 1
            announceReadOnly()
            if showHint() { showReadOnlyHint() }
        }
        burstTask?.cancel()
        let clock = clock
        burstTask = Task { [weak self] in
            await clock.sleep(for: Self.burstQuiet)
            guard !Task.isCancelled, let self else { return }
            burstTask = nil
        }
    }

    private func showReadOnlyHint() {
        readOnlyHintVisible = true
        hintTask?.cancel()
        let clock = clock
        hintTask = Task { [weak self] in
            await clock.sleep(for: Self.readOnlyHintDuration)
            guard !Task.isCancelled, let self else { return }
            readOnlyHintVisible = false
        }
    }

    private func updateStrip() {
        stripTask?.cancel()
        stripTask = nil
        let state = connection
        defer { updateDimsScreen() }
        switch state {
        case .live:
            stripText = nil
        case .stopped, .ended, .unreachable:
            stripText = strip(for: state)
        case .connecting, .reconnecting:
            // Already showing: a later attempt keeps the strip up.
            if stripText != nil {
                stripText = RemoteTabStatusText.strip(state, server: server.name)
                return
            }
            let clock = clock
            stripTask = Task { [weak self] in
                await clock.sleep(for: Self.stripDelay)
                guard !Task.isCancelled, let self, connection == state else { return }
                stripText = RemoteTabStatusText.strip(state, server: server.name)
                updateDimsScreen()
            }
        }
    }

    private func updateDimsScreen() {
        let dims: Bool = switch connection {
        case .reconnecting, .unreachable, .stopped: stripText != nil
        case .connecting, .live, .ended: false
        }
        guard dims != dimsScreen else { return }
        dimsScreen = dims
        onDimsScreenChange?(dims)
    }
}

/// The popover on a remote Tab's chip.
enum RemoteChipQuestion: Identifiable, Equatable {
    case link(RemoteLinkOffer)
    case request(RemoteRequestOffer)

    /// Another offer is another popover, so a question's text never changes in place.
    var id: String {
        switch self {
        case .link(let offer): "link.\(offer.id)"
        case .request(let offer): "request.\(offer.id)"
        }
    }
}
