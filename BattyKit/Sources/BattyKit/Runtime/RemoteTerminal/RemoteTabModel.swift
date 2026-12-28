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
    /// The notice about a server that doesn't answer stays at least this
    /// long, so that a slow link doesn't make it flash.
    static let silenceShown: Duration = .seconds(2)
    static let readOnlyHintDuration: Duration = .seconds(4)
    static let linkNoticeDuration: Duration = .seconds(4)
    static let linkNotOpenedNoticeDuration: Duration = .seconds(10)
    static let fileNoticeDuration: Duration = .seconds(10)
    static let signInNoticeDuration: Duration = .seconds(30)
    static let requestNoticeDuration: Duration = .seconds(8)
    static let requestFailureNoticeDuration: Duration = .seconds(10)
    static let requestListNoticeDuration: Duration = .seconds(30)
    /// At most one request notice in this long, so a program that asks again and again can't keep it up.
    static let requestNoticeInterval: TimeInterval = 60
    /// How long the sentences about missed output and lost typing stay after
    /// a reconnect.
    static let reconnectNoticeDuration: Duration = .seconds(10)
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
    /// The create request's folder on the server, or `RemoteTabSpec.knownFolder`;
    /// nil for an attach.
    public let requestedWorkingDirectory: String?
    public private(set) var terminalID: String?
    public private(set) var connection: RemoteConnectionState = .connecting
    /// The terminal is over, though `connection` is `.connecting` until the Tab is shown.
    public private(set) var isKnownOver = false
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
    /// The slot's terminal may be a new one whose startup command nobody
    /// typed; only with `.reconnected`.
    @ObservationIgnored private(set) var isNewTerminalUncertain = false
    /// The Project slot terminal another device started, while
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
    /// What became of the last output of a terminal that ended while this
    /// Tab was away; nil until known.
    public private(set) var endedOutput: RemoteEndedOutput?
    /// What became of the running Project whose terminal this Tab showed, when
    /// the server said that it doesn't run any more.
    private(set) var projectEnd: RemoteProjectEnd?
    /// The Tab was to join a running Project that isn't saved on this Mac, so
    /// there is nothing here to open once that has ended.
    @ObservationIgnored var joinsUnsavedProject = false
    /// Why the server refused the last try, while the Tab keeps trying.
    public private(set) var refusal: String?
    /// Why the Tab can't get further by itself, when Batty knows it.
    public private(set) var trouble: RemoteTabTrouble?
    /// The Tab is live, but its server has stopped answering.
    public private(set) var isSilent = false
    /// A close is being checked, or is ending the terminal. Written by the
    /// store only, from a key, a click or an answer.
    var isClosing = false
    /// Set while the server allows no new terminal yet, and this Tab waits
    /// for its own. Nothing runs on the server for it.
    public private(set) var createWait: RemoteCreateWait?
    /// The Pane's one-line strip; nil while live, except for a sentence about
    /// the last reconnect or a startup command that didn't run.
    public private(set) var stripText: String?
    /// Bumped once per demotion and once per burst of refused input; the
    /// chip pulses its glyph on each change.
    public private(set) var glyphPulse = 0
    /// The once-per-Mac read-only callout under the chip.
    public private(set) var readOnlyHintVisible = false
    /// The last screen is dimmed: reconnecting, can't connect or gone, once
    /// the strip shows, so a quick reconnect doesn't flash. Clears with it.
    /// Also with `silenceNotice`.
    public private(set) var dimsScreen = false
    /// A link a remote program asked to open, waiting for the user.
    private(set) var pendingLinkOffer: RemoteLinkOffer?
    /// A Show or Change request waiting for the user.
    let requestOffers: RemoteRequestOffers
    /// A short text over the Pane while this Tab is in front: what became of a link, or that a
    /// program is asking.
    private(set) var paneNotice: PaneNotice?
    var notice: String? { paneNotice?.text }
    /// Says that the server of this live Tab has stopped answering. Not in the strip: that takes
    /// a line, so each stutter of a link would resize a terminal this Tab controls, twice. It
    /// stays through a quick reconnect, until the strip says more.
    private(set) var silenceNotice: PaneNotice?
    var visibleNotice: PaneNotice? { silenceNotice ?? paneNotice }

    @ObservationIgnored private let clock: any SchedulingClock
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let linkOpener: any URLOpening
    @ObservationIgnored private var linkOfferAnswer: (@MainActor (RemoteLinkAnswer) -> Void)?
    /// Declines the offer when it times out; tests await it.
    @ObservationIgnored private(set) var linkOfferTask: Task<Void, Never>?
    /// Set while the offer is for a localhost link's page on the tailnet.
    @ObservationIgnored private var linkOfferLoopback: LoopbackLink?
    @ObservationIgnored private let localhostResolver: any RemoteLocalhostResolving
    /// Looks for the page of a ⌘-clicked localhost link; tests await it.
    @ObservationIgnored private(set) var linkCheckTask: Task<Void, Never>?
    /// The same for a program's request; tests await it.
    @ObservationIgnored private(set) var linkRequestCheckTask: Task<Void, Never>?
    /// The answer that request still waits for; nil when no check runs for one.
    @ObservationIgnored private var linkRequestCheckAnswer: (@MainActor (RemoteLinkAnswer) -> Void)?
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
    @ObservationIgnored private var lastLostInput: RemoteLostInput?
    /// What a live Tab's strip says while it shows.
    @ObservationIgnored private var reconnectNotice: ReconnectNotice?
    /// The user typed in the Tab after the strip said that the startup command
    /// didn't run.
    @ObservationIgnored private var commandNoteIsDone = false
    /// When `silenceNotice` came up.
    @ObservationIgnored private var silenceShownAt: Duration = .zero
    /// Takes `silenceNotice` down after an early answer; tests await it.
    @ObservationIgnored private(set) var silenceTask: Task<Void, Never>?
    private struct ReconnectNotice {
        var lostInput: RemoteLostInput?
        var missedOutput: Bool

        func text(server: String) -> String {
            [lostInput.map { $0.keptReturn ? RemoteTabStatusText.keptReturn(server: server) : RemoteTabStatusText.lostInput(server: server) }, missedOutput ? RemoteTabStatusText.missedOutput : nil]
                .compactMap(\.self).joined(separator: " ")
        }
    }
    /// When the user last aimed a key, paste or drop at this Tab.
    @ObservationIgnored private(set) var lastInputAt: Date?
    /// Seconds since then, on this Tab's own clock.
    var secondsSinceInput: TimeInterval? { lastInputAt.map { clock.now.timeIntervalSince($0) } }
    /// The terminal ended. A Tab that was never shown doesn't close by itself then.
    @ObservationIgnored var onEnded: (@MainActor () -> Void)?
    /// Open while a burst of refused input lasts; tests await it.
    @ObservationIgnored private(set) var burstTask: Task<Void, Never>?
    /// Hides the read-only callout; tests await it.
    @ObservationIgnored private(set) var hintTask: Task<Void, Never>?
    /// Hides the notice; tests await it.
    @ObservationIgnored private(set) var noticeTask: Task<Void, Never>?
    private enum NoticeKind { case plain, request, looking, stayed }
    @ObservationIgnored private var noticeKind = NoticeKind.plain
    @ObservationIgnored private var lastRequestNoticeAt: Date?
    @ObservationIgnored var copyPath: @MainActor (String) -> Void = { HyperlinkOpener.copyToPasteboard($0) }
    @ObservationIgnored var announceNotice: @MainActor (String) -> Void = {
        AccessibilityNotification.Announcement($0).post()
    }
    /// Another client took control while the user was typing here; gets
    /// who took it, when the server said.
    @ObservationIgnored var onDemotionWhileTyping: (@MainActor (String?) -> Void)?
    /// A `batty/1` request from a program, or the end of one. Set by `AppStateStore.wireProgramRequests`.
    @ObservationIgnored var onProgramRequest: (@MainActor (RemoteProgramRequestEvent) -> Void)?
    /// The Tab's bridge found alerts while it listened. Set by `TabRuntime`.
    @ObservationIgnored var onAlerts: (@MainActor () -> Void)?
    /// What rang while Batty was closed. Set by `TabRuntime`.
    @ObservationIgnored var onMissedAlerts: (@MainActor (MissedAlertReport) -> Void)?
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
         linkOpener: any URLOpening = NSWorkspace.shared,
         localhostResolver: any RemoteLocalhostResolving = RemoteLocalhostResolver.shared) {
        self.server = server
        self.defaults = defaults
        self.linkOpener = linkOpener
        self.localhostResolver = localhostResolver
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
        let policy = RemoteHostRequestPolicyStore.policy(.openLink, pin: server.pin, defaults: defaults)
        guard policy != .never else {
            answer(.declined)
            return
        }
        // Behind an open question the link's 8 s would run out unseen.
        if policy == .ask, pendingLinkOffer != nil || requestOffers.isQuestionOpen {
            answer(.declined)
            return
        }
        let loopback = LoopbackLink(request.url).flatMap { localhostResolver.isThisMac(pin: server.pin) ? nil : $0 }
        // Under Ask First too, a localhost link looks and can show a notice before any question.
        if policy == .open || loopback != nil, !admitLinkOpen() {
            answer(.declined)
            return
        }
        if let loopback {
            checkRequestedLink(loopback, asks: policy == .ask, answer: answer)
        } else if policy == .ask {
            offerLink(request.url, loopback: nil, timeout: Self.linkAskTimeout, answer: answer)
        } else {
            answer(openRequestedLink(request.url, loopback: nil) ? .opened : .declined)
        }
    }

    private func admitLinkOpen() -> Bool {
        let now = clock.now
        recentLinkOpens.removeAll { now.timeIntervalSince($0) >= Self.linkRateWindow }
        guard recentLinkOpens.count < Self.linkRateLimit else { return false }
        recentLinkOpens.append(now)
        return true
    }

    private func offerLink(_ url: URL, loopback: LoopbackLink?, timeout: Duration, answer: @escaping @MainActor (RemoteLinkAnswer) -> Void) {
        let id = UUID().uuidString
        pendingLinkOffer = RemoteLinkOffer(id: id, url: url, serverName: server.name)
        linkOfferLoopback = loopback
        linkOfferAnswer = answer
        let clock = clock
        linkOfferTask = Task { [weak self] in
            await clock.sleep(for: timeout)
            guard !Task.isCancelled, let self, pendingLinkOffer?.id == id else { return }
            finishLinkOffer(.declined)
        }
    }

    /// Opens `url` and says what the user should know about it. `loopback` is the localhost link
    /// it stands for, if any.
    private func openRequestedLink(_ url: URL, loopback: LoopbackLink?) -> Bool {
        guard HyperlinkOpener.openRemoteLink(url, workspace: linkOpener) else { return false }
        noteLinkOpened(url, loopback: loopback)
        return true
    }

    private func noteLinkOpened(_ url: URL, loopback: LoopbackLink?) {
        if let loopback {
            showNotice(RemoteTabStatusText.openedOnTailnet(loopback, server: server.name), for: Self.linkNoticeDuration)
        } else if LoopbackLink.returnsToLoopback(url), !localhostResolver.isThisMac(pin: server.pin) {
            showNotice(RemoteTabStatusText.signInReturnsToLocalhost(server: server.name), for: Self.signInNoticeDuration)
        }
    }

    private func checkRequestedLink(_ link: LoopbackLink, asks: Bool, answer: @escaping @MainActor (RemoteLinkAnswer) -> Void) {
        guard linkRequestCheckAnswer == nil else {
            answer(.declined)
            return
        }
        linkRequestCheckAnswer = answer
        let started = clock.now
        linkRequestCheckTask = check(link) { model, page in
            guard let answer = model.linkRequestCheckAnswer else { return }
            model.linkRequestCheckAnswer = nil
            guard let page else {
                answer(.declined)
                return
            }
            guard asks else {
                answer(model.openRequestedLink(page, loopback: link) ? .opened : .declined)
                return
            }
            // A question can have opened during the lookup.
            guard model.pendingLinkOffer == nil, !model.requestOffers.isQuestionOpen else {
                answer(.declined)
                return
            }
            let elapsed = max(0, model.clock.now.timeIntervalSince(started))
            model.offerLink(page, loopback: link, timeout: max(.zero, Self.linkAskTimeout - .seconds(elapsed)), answer: answer)
        }
    }

    /// Finds the page for a localhost link, or says why nothing opens. `body` gets the page, or
    /// nil, and isn't called if the check was cancelled or this Tab is gone.
    private func check(_ link: LoopbackLink, then body: @escaping @MainActor (RemoteTabModel, URL?) -> Void) -> Task<Void, Never>? {
        guard link.canUseTailnet else {
            showNotice(RemoteTabStatusText.localhostNotOpened(link, server: server.name), for: Self.linkNotOpenedNoticeDuration)
            body(self, nil)
            return nil
        }
        showNotice(RemoteTabStatusText.lookingForLocalhost(link, server: server.name), for: nil, kind: .looking)
        let resolver = localhostResolver
        let server = server
        return Task { [weak self] in
            let result = await resolver.resolve(link, server: server)
            guard !Task.isCancelled, let self else { return }
            switch result {
            case .open(let page):
                hideNotice(.looking)
                body(self, page)
            case .notShared:
                showNotice(RemoteTabStatusText.localhostNotOpened(link, server: self.server.name), for: Self.linkNotOpenedNoticeDuration)
                body(self, nil)
            case .noAnswer:
                showNotice(RemoteTabStatusText.localhostNoAnswer(link, server: self.server.name), for: Self.linkNotOpenedNoticeDuration)
                body(self, nil)
            }
        }
    }

    /// Stops looking for localhost links, so nothing opens later, and declines a waiting request.
    /// For a Tab closing; writes no observed state.
    func cancelLinkChecks() {
        linkCheckTask?.cancel()
        linkRequestCheckTask?.cancel()
        let answer = linkRequestCheckAnswer
        linkRequestCheckAnswer = nil
        answer?(.declined)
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
        let opened = open && openRequestedLink(offer.url, loopback: linkOfferLoopback)
        finishLinkOffer(opened ? .opened : .declined)
    }

    /// Declines a waiting offer or request and stops looking for links, for a Tab closing or a
    /// stream going away.
    func cancelLinkOffer() {
        cancelLinkChecks()
        hideNotice(.looking)
        guard pendingLinkOffer != nil else { return }
        finishLinkOffer(.declined)
    }

    private func finishLinkOffer(_ result: RemoteLinkAnswer) {
        linkOfferTask?.cancel()
        let answer = linkOfferAnswer
        linkOfferAnswer = nil
        linkOfferLoopback = nil
        pendingLinkOffer = nil
        answer?(result)
    }

    /// A link the user ⌘-clicked: web links open on this Mac, the server's
    /// localhost at its tailnet address, and a path is copied because its
    /// file is on the server. The last click wins. Event-origin only.
    func openLink(_ text: String, kind: TerminalOpenURLKind) {
        linkCheckTask?.cancel()
        if linkRequestCheckAnswer == nil { hideNotice(.looking) }
        switch RemoteTabLink.remoteTabLink(text, kind: kind) {
        case .open(let url):
            if linkOpener.open(url) { noteLinkOpened(url, loopback: nil) }
        case .localhost(let link, let url):
            guard !localhostResolver.isThisMac(pin: server.pin) else {
                _ = linkOpener.open(url)
                return
            }
            linkCheckTask = check(link) { model, page in
                guard let page, model.linkOpener.open(page) else { return }
                model.noteLinkOpened(page, loopback: link)
            }
        case .copyPath(let path):
            copyPath(path)
            showNotice(RemoteTabStatusText.pathCopied(server: server.name), for: Self.linkNoticeDuration)
        case .refuse:
            logger.warning("refused a link in a remote Tab")
        }
    }

    /// Without a `duration` the notice stays until another replaces it or `hideNotice` is called.
    private func showNotice(_ text: String, for duration: Duration?, kind: NoticeKind = .plain) {
        showNotice(PaneNotice(message: text), for: duration, kind: kind)
    }

    private func showNotice(_ notice: PaneNotice, for duration: Duration?, kind: NoticeKind = .plain) {
        paneNotice = notice
        noticeKind = kind
        announceNotice(notice.text)
        noticeTask?.cancel()
        guard let duration else { return }
        let clock = clock
        noticeTask = Task { [weak self] in
            await clock.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            paneNotice = nil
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
        showNotice(RemoteTabStatusText.requestNotice(server: server.name), for: Self.requestNoticeDuration, kind: .request)
    }

    /// The user allowed something that couldn't be done. Event-origin only.
    /// `isList`: it names several terminals, and nothing else says what became of them, so it is
    /// shown whole and for longer.
    func showRequestFailure(_ text: String, isList: Bool = false) {
        showNotice(PaneNotice(message: text, lineLimit: isList ? 12 : nil),
                   for: isList ? Self.requestListNoticeDuration : Self.requestFailureNoticeDuration)
    }

    /// Why this Tab stayed when others closed. It is often not in front, so the
    /// notice stays until the user types in the Tab. Event-origin only.
    func showWhyItStayed(_ text: String) {
        showNotice(text, for: nil, kind: .stayed)
    }

    /// A file for this Tab can't be on the server, so nothing was inserted. Event-origin only.
    func fileIsOnlyOnThisMac() {
        showNotice(RemoteTabStatusText.fileOnlyOnThisMac(server: server.name), for: Self.fileNoticeDuration)
    }

    /// Takes the request notice down early, once the bubble it points to is gone or was clicked.
    func hideRequestNotice() {
        hideNotice(.request)
    }

    private func hideNotice(_ kind: NoticeKind) {
        guard notice != nil, noticeKind == kind else { return }
        noticeTask?.cancel()
        paneNotice = nil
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

    /// A restored Tab has its server's saved name, or none, until the paired
    /// servers load; this gives it the current one. Event-origin only.
    func updateServerName(_ name: String) {
        guard server.name != name else { return }
        let showedCommandNote = showsCommandNote
        server.name = name
        if silenceNotice != nil { silenceNotice = PaneNotice(message: RemoteTabStatusText.silent(server: name)) }
        guard stripText != nil else { return }
        if case .live = connection {
            stripText = liveStrip
            return
        }
        stripText = showedCommandNote ? commandNote : strip(for: connection)
    }

    /// Stays while the Tab is live, until the user types in it.
    private var commandNote: String? {
        metadata?.inputNotTyped == nil || commandNoteIsDone ? nil : RemoteTabStatusText.commandNotRun(server: server.name)
    }

    private var showsCommandNote: Bool { stripText != nil && stripText == commandNote }

    /// More about what the strip says, for its tooltip.
    var stripDetail: String? {
        showsCommandNote ? metadata?.inputNotTyped.map(RemoteTabStatusText.commandNotRunDetail) : nil
    }

    private var liveStrip: String? { reconnectNotice?.text(server: server.name) ?? commandNote }

    /// The strip for `state`; an ended Tab whose Forget failed says why, and
    /// one whose last output isn't all there says so.
    private func strip(for state: RemoteConnectionState) -> String {
        if case .ended = state, let forgetError { return RemoteTabStatusText.forgetText(forgetError, server: server.name) }
        return RemoteTabStatusText.strip(state, server: server.name, endedOutput: endedOutput, refusal: refusal, createWait: createWait, hint: currentHint, trouble: trouble, projectEnd: projectEndToShow)
    }

    private var projectEndToShow: RemoteProjectEnd? {
        if joinsUnsavedProject, case .stopped(.createFailed(let error)) = connection, error.meansRunEnded {
            return projectEnd ?? RemoteProjectEnd(reason: .ended, canOpen: false)
        }
        return projectEnd
    }

    /// What became of a running Project comes last in the strip, with what to do
    /// about it, so it must not be cut in a narrow Pane.
    /// So does why a Tab never started.
    var stripShowsAll: Bool { (projectEnd != nil && hasStoppedOrEnded) || isNotStarted }

    var isNotStarted: Bool { if case .stopped(.notStarted) = connection { true } else { false } }

    /// Nil when the Project runs. Event-origin only.
    func noteProjectEnd(_ end: RemoteProjectEnd?) {
        guard projectEnd != end else { return }
        projectEnd = end
        if hasStoppedOrEnded, stripText != nil { stripText = strip(for: connection) }
    }

    /// Calls `body` once with the server-reported folder, once the stream is
    /// live, or with nil if the Tab gives up first. A folder from a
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
        } else if hasGivenUp {
            answer = nil
        } else {
            return
        }
        let waiters = workingDirectoryWaiters.values
        workingDirectoryWaiters.removeAll()
        for waiter in waiters { waiter(answer) }
    }

    public var isConnectedOrConnecting: Bool { connection.isConnectedOrConnecting && createWait == nil }

    public var statusLine: String {
        RemoteTabStatusText.statusLine(
            connection, server: server.name, observedSlot: observedSlot, startOwnError: startOwnError,
            takeControlError: takeControlError, control: control, forgetError: forgetError, endedOutput: endedOutput, refusal: refusal, createWait: createWait, hint: currentHint, trouble: trouble, isSilent: isSilent, projectEnd: projectEndToShow)
    }

    /// What the terminal is for (its Belfry description), ready to show; nil
    /// when it has none.
    public var terminalDescription: String? { RemoteTerminalDescription.display(metadata?.description) }

    /// The agent terminal's name and reason; nil for any other terminal.
    public var agent: RemoteAgentLabels? { control?.agent }

    /// Under the status line: the agent terminal's reason, or that the startup
    /// command didn't run, which the strip can cut off.
    public var statusSubtitle: String? {
        RemoteTabStatusText.statusSubtitle(control: control) ?? stripDetail.map { [stripText ?? "", $0].joined(separator: " ") }
    }

    /// Take Control or Observe Only, when one applies.
    func controlAction(gateOpen: Bool, canControlOnServer: Bool) -> RemoteTabControl.Action? {
        RemoteTabControl.available(
            connection: connection, observedSlot: observedSlot, control: control,
            gateOpen: gateOpen, canControlOnServer: canControlOnServer)
    }

    /// True while a live stream can end the terminal.
    public var canEndRemoteTerminal: Bool { RemoteTabControl.canEnd(connection, terminalID: terminalID) }

    /// Try Again applies.
    public var canRetry: Bool { RemoteTabControl.canRetry(connection, createWait: createWait) }
    var retryTitle: String { RemoteTabControl.retryTitle(connection) }

    /// Every per-Tab remote action that applies now.
    func offers(gateOpen: Bool, canControlOnServer: Bool, canRestart: Bool = false) -> RemoteTabOffers {
        RemoteTabControl.offers(
            connection: connection, terminalID: terminalID, observedSlot: observedSlot, control: control,
            serverName: server.name, gateOpen: gateOpen, canControlOnServer: canControlOnServer, createWait: createWait, trouble: trouble,
            canRestart: canRestart)
    }

    /// The chip's glyph, its motion and tint, the title's dimming, and the
    /// tooltips, for a chip titled `title`.
    /// `closeEffect` is what the close button does.
    func chipIndicator(title: String, closeEffect: RemoteCloseEffect) -> BattyTabChip.RemoteIndicator {
        // The exit code isn't known yet, and nothing here says it.
        let connection = isKnownOver ? .ended(exitCode: 0) : connection
        let (symbol, dimmed, rotates, titleDimmed, tint): (String, Bool, Bool, Bool, BattyTabChip.RemoteIndicator.Tint) = switch connection {
        case .live(.controller): (agent == nil ? "network" : "person.fill", false, false, false, .secondary)
        case .live(.observer), .live(.unknown): ("eye", false, false, false, .secondary)
        case .connecting, .reconnecting: ("arrow.triangle.2.circlepath", true, true, true, .secondary)
        case .stopped(.released), .stopped(.displaced): ("network.slash", false, false, true, .secondary)
        case .stopped(.notStarted): ("stop.circle", true, false, true, .secondary)
        case .stopped, .unreachable: ("network.slash", false, false, true, .warning)
        case .ended: ("stop.circle", true, false, true, .secondary)
        }
        let isRunning = keepsRunningOnServer || connection == .stopped(.released) || connection == .stopped(.displaced)
        return BattyTabChip.RemoteIndicator(
            systemImage: symbol, dimmed: dimmed || isClosing, rotates: rotates, titleDimmed: titleDimmed || isClosing, tint: tint,
            help: isClosing ? RemoteTabStatusText.closing : RemoteTabStatusText.chipHelp(title: title, connection: connection, server: server.name, control: control, createWait: createWait),
            closeHelp: isRunning && !isClosing ? RemoteTabStatusText.closeHelp(closeEffect, server: server.name) : nil)
    }

    /// Whether the terminal still runs on its server once this Tab closes:
    /// live, connecting, reconnecting or unreachable, and not known to be over.
    public var keepsRunningOnServer: Bool { isConnectedOrConnecting && !isKnownOver }

    /// Calls `body` once, from a later `apply`, with the terminal id as soon
    /// as it is known, or with nil if the Tab gives up first. A caller that
    /// already sees an id, or a Tab that has given up, doesn't wait.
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

    /// Stopped or ended for good. After a stop that Try Again can fix, the
    /// Tab may still get its terminal.
    var hasGivenUp: Bool { hasStoppedOrEnded && !canRetry }

    private func notifyTerminalIDWaiters() {
        guard !terminalIDWaiters.isEmpty else { return }
        let answer: String?
        if let terminalID {
            answer = terminalID
        } else if hasGivenUp {
            answer = nil
        } else {
            return
        }
        let waiters = terminalIDWaiters.values
        terminalIDWaiters.removeAll()
        for waiter in waiters { waiter(answer) }
    }

    /// Calls `body` once with how a Project slot found its terminal, or with
    /// nil if the Tab gives up first. Immediately when already known.
    func whenSlotResolved(_ body: @escaping @MainActor (SlotResolution?) -> Void) {
        if let slotResolution {
            body(slotResolution)
        } else if hasGivenUp {
            body(nil)
        } else {
            slotResolutionWaiters.append(body)
        }
    }

    private func notifySlotResolutionWaiters() {
        guard !slotResolutionWaiters.isEmpty, slotResolution != nil || hasGivenUp else { return }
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
        if terminalID != snapshot.terminalID {
            terminalID = snapshot.terminalID
            commandNoteIsDone = false
        }
        if lastGrid != snapshot.grid { lastGrid = snapshot.grid }
        if metadata != snapshot.metadata { metadata = snapshot.metadata }
        if isKnownOver != snapshot.isKnownOver { isKnownOver = snapshot.isKnownOver }
        if home != snapshot.home { home = snapshot.home }
        if status != snapshot.status { status = snapshot.status }
        isNewTerminalUncertain = snapshot.isNewTerminalUncertain
        if slotResolution != snapshot.slotResolution { slotResolution = snapshot.slotResolution }
        if observedSlot != snapshot.observedSlot { observedSlot = snapshot.observedSlot }
        if takeControlError != snapshot.takeControlError { takeControlError = snapshot.takeControlError }
        if control != snapshot.control { control = snapshot.control }
        if forgetError != snapshot.forgetError || endedOutput != snapshot.endedOutput {
            if forgetError != snapshot.forgetError { forgetError = snapshot.forgetError }
            if endedOutput != snapshot.endedOutput { endedOutput = snapshot.endedOutput }
            if case .ended = connection, connection == snapshot.connection { stripText = strip(for: connection) }
        }
        // Changes only together with the connection, which updates the strip.
        if refusal != snapshot.refusal { refusal = snapshot.refusal }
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
        let lostInput = snapshot.lostInput.flatMap { $0 != lastLostInput ? $0 : nil }
        if let lostInput { lastLostInput = lostInput }
        let waitChanged = createWait != snapshot.createWait
        let troubleChanged = trouble != snapshot.trouble
        if troubleChanged { trouble = snapshot.trouble }
        if waitChanged { createWait = snapshot.createWait }
        let silenceChanged = isSilent != snapshot.isSilent
        if silenceChanged { isSilent = snapshot.isSilent }
        if connection != snapshot.connection {
            switch snapshot.connection {
            case .unreachable, .stopped: currentHint = localNetworkHint(server.pin)
            default: currentHint = nil
            }
            connection = snapshot.connection
            updateStrip()
            if case .live = connection {} else { cancelLinkOffer() }
            if case .ended = connection { onEnded?() }
            if connection != .live(.controller) { requestOffers.withdraw() }
            if case .stopped(.createFailed(let error)) = connection,
               RemoteTerminalError(error, operation: .create, serverName: server.name).kind == .cantCreate {
                onCreateRefused?(server)
            }
        } else if waitChanged || troubleChanged {
            updateStrip()
        }
        if silenceChanged { updateSilence() }
        if missedOutput != nil || lostInput != nil, case .live = connection {
            // Lost typing can be known a moment after missed output.
            showReconnectNotice(ReconnectNotice(lostInput: lostInput, missedOutput: missedOutput != nil || reconnectNotice?.missedOutput == true))
        }
        if case .live = connection, stripText != liveStrip { stripText = liveStrip }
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

    /// Says in the strip, for a while, that typing may not have arrived, or
    /// that a reconnect's replay couldn't cover everything since the Tab last
    /// saw output.
    private func showReconnectNotice(_ notice: ReconnectNotice) {
        stripTask?.cancel()
        reconnectNotice = notice
        stripText = notice.text(server: server.name)
        let clock = clock
        stripTask = Task { [weak self] in
            await clock.sleep(for: Self.reconnectNoticeDuration)
            guard !Task.isCancelled, let self, case .live = connection else { return }
            reconnectNotice = nil
            stripText = liveStrip
        }
    }

    /// The server of a live Tab stopped answering, or answers again.
    private func updateSilence() {
        silenceTask?.cancel()
        silenceTask = nil
        if isSilent {
            guard silenceNotice == nil else { return }
            silenceShownAt = clock.uptime
            silenceNotice = PaneNotice(message: RemoteTabStatusText.silent(server: server.name))
            updateDimsScreen()
            return
        }
        // While it reconnects, `updateStrip` decides.
        guard silenceNotice != nil, case .live = connection else { return }
        let left = Self.silenceShown - (clock.uptime - silenceShownAt)
        guard left > .zero else {
            endSilence()
            updateDimsScreen()
            return
        }
        let clock = clock
        silenceTask = Task { [weak self] in
            await clock.sleep(for: left)
            guard !Task.isCancelled, let self else { return }
            endSilence()
            updateDimsScreen()
        }
    }

    private func endSilence() {
        silenceTask?.cancel()
        silenceTask = nil
        silenceNotice = nil
    }

    /// A key, paste or drop the user aimed at this Tab. On an observer it is
    /// refused: the glyph pulses and VoiceOver hears *Read-only* once per
    /// burst, which closes after `burstQuiet` without input; `showHint` is
    /// asked once per burst whether the one-time callout shows. While the
    /// Tab connects or reconnects, keys go nowhere, so the strip and the
    /// dimmed screen stop waiting for `stripDelay`. Event-origin only.
    func noteUserInput(showHint: () -> Bool) {
        lastInputAt = clock.now
        hideNotice(.stayed)
        switch connection {
        case .connecting, .reconnecting:
            guard stripText == nil || showsCommandNote else { return }
            stripTask?.cancel()
            stripTask = nil
            stripText = strip(for: connection)
            endSilence()
            updateDimsScreen()
            return
        case .live where showsCommandNote:
            commandNoteIsDone = true
            stripText = nil
        default: break
        }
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
        reconnectNotice = nil
        let state = connection
        defer { updateDimsScreen() }
        switch state {
        case .live:
            stripText = liveStrip
            // An answer that came early leaves it up for a moment.
            if !isSilent, silenceTask == nil { endSilence() }
        case .stopped, .ended, .unreachable:
            stripText = strip(for: state)
            endSilence()
        case .connecting, .reconnecting:
            // Already showing: a later attempt keeps the strip up. A wait is
            // no quick reconnect, so it shows at once.
            if (stripText != nil && !showsCommandNote) || createWait != nil || trouble != nil {
                stripText = strip(for: state)
                endSilence()
                return
            }
            let clock = clock
            stripTask = Task { [weak self] in
                await clock.sleep(for: Self.stripDelay)
                guard !Task.isCancelled, let self, connection == state else { return }
                stripText = strip(for: state)
                endSilence()
                updateDimsScreen()
            }
        }
    }

    private func updateDimsScreen() {
        let dims: Bool = switch connection {
        // Nothing was on screen yet.
        case .reconnecting where createWait != nil: false
        case .reconnecting, .unreachable, .stopped: (stripText != nil && !showsCommandNote) || silenceNotice != nil
        case .live, .connecting: silenceNotice != nil
        case .ended: false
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
