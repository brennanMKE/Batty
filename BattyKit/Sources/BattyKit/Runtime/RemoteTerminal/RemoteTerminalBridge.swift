// RemoteTerminalBridge.swift

import BattyChannelCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import GhosttyTerminal
import HostProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteTerminalBridge")

/// The surface side of a remote Tab.
nonisolated protocol RemoteSurfaceSink: HostSurfaceSink {
    /// Bytes from `offset` on are output this Tab never saw: their bells and
    /// notifications ring once the replay is parsed.
    func receiveReplay(_ data: Data, unseenFrom offset: Int)
}

nonisolated extension InMemoryTerminalSession: RemoteSurfaceSink {}

nonisolated protocol RemoteStreamHandle: Sendable {
    func send(_ frame: StreamFrame)
    /// Whether every frame sent so far has been handed to the server's connection.
    func flushed() async -> Bool
    /// Detaches; no `ended` event follows, and frames that still wait are dropped.
    func close()
    /// The bridge has stored the handle and handled what came before that. Only tests use it:
    /// from here on an event is handled before its call returns.
    func bridgeHasIt()
}

nonisolated extension RemoteStreamHandle {
    func bridgeHasIt() {}
}

nonisolated extension GatewayStreamHandle: RemoteStreamHandle {}

/// Keeps a stream's events until its handle is stored: they come on another
/// thread, and without a handle the size and the terminal's answers are lost.
nonisolated private final class EarlyStreamEvents: @unchecked Sendable {
    private let lock = NSLock()
    /// Nil once released: events then go straight through.
    private var waiting: [GatewayStreamEvent]? = []
    private let handle: @Sendable (GatewayStreamEvent) -> Void

    init(handle: @escaping @Sendable (GatewayStreamEvent) -> Void) {
        self.handle = handle
    }

    func receive(_ event: GatewayStreamEvent) {
        let waits = lock.withLock { () -> Bool in
            waiting?.append(event)
            return waiting != nil
        }
        if !waits { handle(event) }
    }

    /// Events that arrive meanwhile still wait, so none overtakes another.
    func release() {
        while true {
            let batch = lock.withLock { () -> [GatewayStreamEvent] in
                guard let events = waiting, !events.isEmpty else {
                    waiting = nil
                    return []
                }
                waiting = []
                return events
            }
            if batch.isEmpty { return }
            batch.forEach(handle)
        }
    }
}

/// What the bridge needs from the gateway channel: `GatewayClient` in
/// production, a scripted fake in tests.
nonisolated protocol RemoteGatewayChannel: Sendable {
    func awaitConnected() async -> GatewayClient.Status
    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, since: UInt64?, advertisement: ClientAdvertisement?, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle
    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply
    /// Which start of the server answered last (`ServerInfo.instanceID`), if known.
    func lastInstanceID(pin: String) -> String?
    /// Whether the server's details, as last heard here, list `capability`.
    func offers(_ capability: String, pin: String) -> Bool
    /// Whether the server, as last heard here, names the program that it
    /// started in the terminal (`TerminalInfo.executable`).
    func namesProgram(terminalID: String, pin: String) -> Bool
}

nonisolated extension RemoteGatewayChannel {
    func lastInstanceID(pin: String) -> String? { nil }
    func offers(_ capability: String, pin: String) -> Bool { false }
    func namesProgram(terminalID: String, pin: String) -> Bool { false }
}

nonisolated extension GatewayClient: RemoteGatewayChannel {
    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, since: UInt64?, advertisement: ClientAdvertisement?, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle {
        openStream(target: target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, resume: since != nil, accepts: advertisement?.accepts ?? [], app: advertisement?.app, events: events)
    }
}

/// What a remote Tab shows about its connection, sent on every change.
nonisolated struct RemoteTerminalSnapshot: Sendable, Equatable {
    var terminalID: String?
    var connection: RemoteConnectionState
    var grid: TerminalGrid?
    var metadata: TerminalMetadata?
    var status: TerminalStatusReport?
    /// Set once for a Project slot, before its first attach.
    var slotResolution: SlotResolution? = nil
    /// Set together with `.reconnected` when the terminal may be a new one
    /// whose startup command nobody typed.
    var isNewTerminalUncertain = false
    /// Set while observing a Project slot's terminal that another device or
    /// the server started.
    var observedSlot: ObservedSlot? = nil
    /// The create error of a Start My Own that went back to observing.
    var startOwnError: GatewayCallError? = nil
    /// Why the last Take Control went back to observing.
    var takeControlError: RemoteStopReason? = nil
    /// Who controls the terminal, looked up while observing.
    var control: RemoteControlInfo? = nil
    /// Why the last Forget of an ended terminal failed; cleared by the next.
    var forgetError: GatewayCallError? = nil
    /// What became of the last output of a terminal that ended while the Tab
    /// was away; nil until known.
    var endedOutput: RemoteEndedOutput? = nil
    /// Why the server refused the last try, while the Tab keeps trying.
    var refusal: String? = nil
    /// Why the Tab can't get further by itself, when that is known.
    var trouble: RemoteTabTrouble? = nil
    /// The Tab is live, but its server has stopped answering. Typing is still sent.
    var isSilent = false
    /// Set while the server allows no new terminal yet, and the Tab waits
    /// for its own. Nothing was started for it.
    var createWait: RemoteCreateWait? = nil
    /// The last time another client took control from this Tab.
    var demotion: RemoteDemotion? = nil
    /// The last reconnect whose replay couldn't cover everything since the
    /// Tab last saw output.
    var missedOutput: RemoteMissedOutput? = nil
    /// The last reconnect after which typing may not have arrived.
    var lostInput: RemoteLostInput? = nil
    /// Lock order of the bridge's snapshots, from 1; the main actor applies
    /// them in whatever order its hops land, so it drops an older one. Zero
    /// is a snapshot made outside a bridge, always applied.
    var sequence: UInt64 = 0
    /// The role of the stream attached or being attached; nil for a
    /// snapshot made outside a bridge.
    var role: TerminalRole? = nil
    /// The server user's home, when a create reply showed it.
    var home: String? = nil
    /// The server said that the terminal is over, and the Tab hasn't been shown
    /// since. `connection` is still `.connecting`: the first showing asks again.
    var isKnownOver = false
}

/// Joins one remote Tab's `.inMemory` surface to a Belfry stream relayed by
/// the gateway. The surface calls `handleWrite`/`handleResize` from its own
/// threads, and stream events arrive on the gateway client's queue, so state
/// is lock-guarded.
///
/// Replay chunks collect until `replayEnd` and go to the surface in one
/// `receiveReplay`. A reconnect keeps the screen, its history and the modes
/// the program set: only what follows the offset this Tab last drew is
/// appended (`ReplayJoin.append`), or, when the server no longer has all of
/// that, what it still has goes below the old screen (`.gap`). When the
/// reply can't be placed, a reset (RIS) goes in front and the screen is
/// rebuilt (`.rebuild`). Surface writes are dropped until then, and always as
/// an observer. Replay bytes this Tab never drew are marked unseen, so the
/// bells and notifications raised while it was away ring once. Likewise the
/// clipboard: a screen drawn again has its old copies and reads taken out,
/// while a copy in appended output runs, once.
///
/// When older output is lost, a server that follows the terminal's modes says
/// what they were where its reply starts (`RemoteServerModes`), and the screen
/// is put into them before the reply.
///
/// An observer's replay is held at `replayEnd` until its surface has the
/// controller's grid (`geometry`), so a full-screen program's screen isn't
/// parsed at the Pane's grid and then damaged by the resize. A server with
/// `stream.geometryFirst` sends `geometry` before the replay, so the grid is
/// usually in place by `replayEnd` and nothing waits. A hold always ends:
/// once `heldOutputLimit` bytes queue behind it, or `heldReplayFallback`
/// after `replayEnd`, the replay is drawn at whatever grid the surface has.
///
/// A restored Tab, or one of a running Project, that hasn't been shown listens: it attaches without a size,
/// as controller only when nobody else is, and its output is read for alerts
/// and modes and then dropped (`RemoteOutputListener`). At the first size a Tab
/// in control keeps its stream, and with it whatever a program asked for, and a
/// second one fetches the history (`RemoteShowing`). Any other Tab, and one
/// whose streams can't be joined, opens a new stream that draws everything.
nonisolated final class RemoteTerminalBridge: @unchecked Sendable {
    /// After this many bytes go to the surface, the gateway queue waits for
    /// the parser, which pushes back to the gateway and then to Belfry.
    static let backpressureChunk = 256 * 1024
    /// Output queued behind a held replay past this releases it, so a held
    /// stream never buffers more than one backpressure chunk unparsed.
    static let heldOutputLimit = backpressureChunk
    /// A held replay is drawn this long after `replayEnd` even if the
    /// surface never reaches the grid (a background Tab, or a surface that
    /// never publishes); the Tab letterboxes on its next show.
    static let heldReplayFallback: Duration = .seconds(2)
    /// A write goes out in frames of at most this: a frame past the wire's
    /// limit closes the gateway connection for every remote Tab.
    static let inputChunk = 256 * 1024
    static let backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30)]
    /// The waits before the second and third read of an ended terminal's output.
    static let endedOutputRetries: [Duration] = [.seconds(1), .seconds(2)]
    static let reset = Data("\u{1B}c".utf8)
    /// The pinned libghostty-spm fork keeps at most this many bytes of live
    /// output for a surface not yet attached and drops the oldest
    /// (`InMemoryTerminalSurfaceAccess.pendingWriteByteLimit`); replays are
    /// exempt. Past it, the screen is rebuilt from a replay on attach.
    static let detachedOutputCap = 1 << 20

    let tabID: UUID
    /// Its name is the one the Tab started with; `serverName` is the current one.
    let server: RemoteServerRef
    private let writeLock = NSLock()
    /// Taken before `lock`: keeps a new stream's replay out of a held one
    /// that another thread is still feeding. Never held while waiting for the
    /// parser: that can need the main thread, which takes this lock
    /// (`observerLayoutSettled`).
    private let deliveryLock = NSRecursiveLock()
    private let request: RemoteTerminalRequest
    /// The Project slot this Tab was opened for, if any.
    var projectSlot: ProjectSlotRequest? {
        if case .projectSlot(let slot) = request { return slot }
        return nil
    }
    private let clientName: String
    private let channel: any RemoteGatewayChannel
    private let clock: any SchedulingClock
    private let onStateChange: @Sendable (RemoteTerminalSnapshot) -> Void
    private let onLinkRequest: @Sendable (RemoteLinkRequest) -> Void
    /// The link request waiting for an answer, and the stream it came on.
    private var pendingLinkRequest: (id: String, generation: Int)?
    /// Hears of `batty/1` requests, in order. Can be called under `lock`, so it must only queue.
    private let onProgramRequest: @Sendable (RemoteProgramRequestEvent) -> Void
    private var programRequests = RemoteProgramRequestInbox()
    /// Whether this Batty takes `batty/1` requests. If false, no server is told of them and one
    /// that sends them anyway is answered `unsupported`.
    static let takesProgramRequests = true
    private let acceptsProgramRequests: Bool
    /// Alerts that the listener found. Of a drawn Tab only the notifications:
    /// its surface rings the bells, but drops notifications that come too fast.
    private let alerts: TerminalAlertRelay
    /// Hears what rang while Batty was closed. Called under `lock`, so it must
    /// only queue.
    private let onMissedAlerts: @Sendable (MissedAlertReport) -> Void
    /// A restored Tab still has to say whether there was anything.
    private var owesMissedAlerts = false
    /// When the terminal last printed, by the server's list. Belfry gives no
    /// time for an alert, and a program that waits prints nothing after it.
    private var lastOutputAt: Date?
    /// What a controller attach advertises (Belfry 0168, 0187).
    static let controllerAdvertisement = advertisement(acceptsProgramRequests: takesProgramRequests)

    private static func advertisement(acceptsProgramRequests: Bool) -> ClientAdvertisement {
        ClientAdvertisement(accepts: [RemoteLinkRequest.token] + (acceptsProgramRequests ? [ChannelLimits.token] : []), app: appName)
    }
    static var appName: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return "Batty/\(version ?? "0")"
    }
    /// This Mac's name as every answer gives it to a program, or nil when nothing is left of it.
    static func shownMacName(_ mac: String = ServerShortName.thisMacName()) -> String? {
        let name = ChannelText.clean(mac)
        return name.isEmpty ? nil : name
    }
    private let controls: RemoteControlRegistry?
    /// The line this Tab waits in for a new terminal.
    private let creates: RemoteCreateQueue
    private let network: RemoteNetworkCoordinator?
    private let lock = NSLock()
    private var serverName: String
    private var sink: (any RemoteSurfaceSink)?
    private var terminalID: String?
    /// The terminal the user allowed this Tab for (`RemoteTabSpec.isAgreed`).
    /// Start My Own clears it, and it means nothing for any other terminal.
    private var agreedTerminalID: String?
    /// Means nothing once `agreedTerminalID` isn't the Tab's terminal.
    private let isAgreedToControl: Bool
    /// The user asked only to watch this terminal of a running Project.
    private let watchesRunMember: Bool
    private var role: TerminalRole
    private var connection: RemoteConnectionState = .connecting {
        didSet {
            overWasShown = Self.isOver(connection) && onScreen
            if case .live = connection {} else {
                isSilent = false
                waitsThroughSilence = false
            }
            switch connection {
            case .unreachable, .reconnecting: missedAlertsWaitLocked()
            case .stopped: tellMissedAlertsLocked()
            case .connecting, .live, .ended: break
            }
            endAnsweredTryLocked()
        }
    }
    /// The helper hears nothing from the server on the current stream.
    private var isSilent = false
    private var onScreen = false
    /// The Tab has been on screen since `connection` came to an end
    /// (`isOver`), or it closes by itself now.
    private var overWasShown = false
    private var grid: TerminalGrid?
    private var metadata: TerminalMetadata?
    /// The server user's home, when a create reply showed it.
    private var home: String?
    private var status: TerminalStatusReport?
    private var viewport: TerminalGrid?
    private var requested = false
    private var begun = false
    private var closed = false
    /// `opening` lasts until the first `replayEnd`: a failure before it leaves
    /// the Tab as it was, and only the queue hears of it.
    private enum Listening { case none, opening, on }
    private var listening = Listening.none {
        didSet { if listening == .none { listener.stopFollowingModes() } }
    }
    private var listener = RemoteOutputListener()
    private var listenDone: (@Sendable (RemoteListenOutcome) -> Void)?
    /// Set while `listening` is `on` and the Tab is being shown.
    private var showing: RemoteShowing?
    private var showings = 0
    /// How many of the stream's next bytes are drawn already.
    private var drawnAhead: UInt64 = 0
    /// The user chose the role while the Tab listened, so its first showing
    /// comes back in that role instead of the saved one.
    private var roleIsChosen = false
    /// Closing forgets the terminal. For one that ended while the Tab was
    /// away, only once its last output is drawn: the server's is the only copy.
    private var exitedAsController = false
    /// Forget removed the record, so closing sends no second forget.
    private var forgotten = false
    private var forgetError: GatewayCallError?
    private var endedOutput: RemoteEndedOutput?
    /// The role to forget by once the output is read, for a terminal that
    /// ended while the Tab was away; nil for any other.
    private var endedSavedRole: TerminalRole?
    /// Its output is being read.
    private var readsEndedOutput = false
    /// A network or helper event came during that read.
    private var readsEndedOutputAgain = false
    /// The server or the helper can't read it out, so the server's next
    /// answer is no reason to ask again.
    private var endedOutputWasRefused = false
    private var hasAttached = false
    /// A reply went to the surface. A held one that was dropped didn't.
    private var hasDrawn = false
    private var replayDone = false
    private var pendingReplay = Data()
    /// An observer's replay waiting for its surface to have `grid`, and the
    /// output that arrived meanwhile; nil when nothing is held.
    private var heldReplay: Data?
    private var heldUnseenFrom: Int?
    private var heldJoin: ReplayJoin = .rebuild
    /// `tracker` once the held replay is drawn.
    private var heldTracker: OutputModeTracker?
    private var heldOutput: [Data] = []
    /// A release is feeding the surface; output keeps queueing behind it,
    /// and counts into `outputOffset` once the release loop takes it.
    private var releasingHeld = false
    private var heldGeneration = 0
    private var heldBytes = 0
    /// The output offset just past the held bytes; `outputOffset` stays at
    /// the last byte delivered to the surface until the hold is released.
    private var heldOffset: UInt64?
    private var heldFallback: Task<Void, Never>?
    private var bytesSinceWait = 0
    private var failures = 0
    /// The server's reason when it was reached and refused the last attach.
    private var attachRefusal: String?
    /// A restored Tab asks the server before every attach until its first
    /// replay completes.
    private var restoring = false
    /// The snapshot keeps controller, though the Tab is an observer, because
    /// only the restore's probe or a 4002 lowered it; a later launch asks again.
    private var keepsSavedController = false
    /// What this Tab knows of its own stream as controller. Only a Tab of a
    /// running Project asks. How long ago the stream was lost matters only when
    /// the server gives it no name (before Belfry 0.4.2): control by this Mac's key
    /// can then be another program's.
    private enum OwnControl {
        /// Never had it, or gave it up or lost it to somebody.
        case none
        /// An attach as controller that the server hasn't confirmed. `since` is
        /// when it was sent, or when the stream before it dropped. `had`: an
        /// earlier stream of this Tab was confirmed.
        case opening(since: RemoteSentCreate.Moment, had: Bool)
        case held
        /// The connection dropped, and nobody is known to have taken it.
        case dropped(since: RemoteSentCreate.Moment, had: Bool)
    }
    private var ownControl = OwnControl.none
    /// Belfry pings a stream every 20 s and drops it when no answer comes in
    /// 10 s, so it doesn't count a lost one for longer than this.
    static let lostStreamLimit: TimeInterval = 45
    /// How long a server can have stood still before the helper says so: it asks
    /// every 15 s, and waits 5 s for the answer.
    static let silenceNoticeLimit: TimeInterval = 20
    /// Since when the server, back after a longer absence, says that this
    /// Mac's key has control. It may still count this Tab's old stream.
    private var ownKeySeenAt: RemoteSentCreate.Moment?
    /// A Tab of a running Project watches since then, because this Mac's key had
    /// control. If that was the lost stream of a Tab closed here, the server
    /// soon says that nobody has it.
    private var watchesOwnKeySince: RemoteSentCreate.Moment?
    /// The server went silent during that time. One that stands still doesn't
    /// notice that a stream was lost, so the time starts anew when it goes on.
    private var waitsThroughSilence = false
    /// A Tab of a running Project that listens and found its terminal in use
    /// asks for control again when it is first shown.
    private var asksAgainWhenShown = false
    /// A Tab of a running Project had control when Batty quit, and nobody is
    /// known to have taken it since. Until its first stream as controller is
    /// confirmed; from then on `ownControl` says it.
    private var keepsRestoredControl = false
    private var slotResolution: SlotResolution?
    private var isNewTerminalUncertain = false
    private var observedSlot: ObservedSlot?
    private var startOwnError: GatewayCallError?
    private var takeControlError: RemoteStopReason?
    private var control: RemoteControlInfo?
    /// Counts the `control` frames taken into `control`. An answer to a
    /// question asked before the last one can be older than it.
    private var controlFrames = 0
    /// Set by Take Control until its stream's `replayEnd`; a stream that
    /// ends first sends the Tab back to observing, never retrying control.
    private var takingControl = false
    private var controlLookup: Task<Void, Never>?
    /// By this Mac's clock, which can be off, so `recentStart` is generous.
    private var startedLately = false
    private static let recentStart: TimeInterval = 60
    private var demotion: RemoteDemotion?
    /// Demoted by the server; reported once a `control` frame or the lookup
    /// names who took control.
    /// Take Control and Observe Only drop it, so a lookup that turned stale
    /// never reports it later.
    private var pendingDemotion = false
    /// The server demoted this stream and hasn't said yet to whom.
    private var wasDemoted = false
    /// Control went to another stream of this app that no Tab here has: an
    /// attach given up before, whose request the server got late.
    private var lostToOwnStream = false
    /// This Mac's device key hash, as of the last attach.
    private var myKeyHash: String?
    /// Bumped on every attach; events from an older stream are ignored.
    private var generation = 0
    private var sequence: UInt64 = 0
    private var afterEventGate: (@Sendable () -> Void)?
    private var streamHandle: (any RemoteStreamHandle)?
    /// False from a network-offline signal until the network is back:
    /// a drop parks as `.unreachable` instead of backing off.
    private var networkOnline = true
    /// Set when the network comes back or a parked Tab's server answered,
    /// until the next attempt ends: a network failure then parks the Tab.
    private var afterNetworkBack = false
    /// Set during a try that the server's answer started (`serverAnswered`),
    /// and called once that try has an outcome. Called under the lock, so it
    /// must only queue.
    private var answeredTryDone: (@Sendable () -> Void)?
    /// The Tab may have waited for long since the user chose its role, so it
    /// asks who has control even if it was never live.
    private var asksWhoControls = false
    /// Why the last probe failed, when it was for a network reason.
    private var probeNetworkFailure: GatewayCallError?
    /// `.untrusted` is set each time the Tab parks as `.unreachable`, and `.helperUnavailable` by a
    /// failed try until the helper is back; means nothing in another state (`troubleLocked`).
    private var trouble: RemoteTabTrouble?
    /// Set while the last try found the helper out of reach.
    private var helperOutage: RemoteHelperOutage?
    /// The failed try from which a Tab says that the helper is out of reach: it may just be starting.
    static let helperOutageShownAfter = 3
    /// A 1013 reconnected at once; the next one before live backs off.
    private var reconnectedNowSinceLive = false
    /// The current terminal was live in this Tab once: an automatic
    /// controller reconnect probes first, and a demotion found then is saved.
    private var wasLive = false
    /// The terminal's output offset just past the last byte drawn for this
    /// Tab; the next attach's `since`. It takes a stream's replay offset only
    /// at `replayEnd`, or for a held observer replay when the hold is
    /// released (from `heldOffset`), so a stream that fails mid-replay asks
    /// from the same offset again, and it advances as live output is delivered.
    private var outputOffset: UInt64?
    /// The modes of what this Tab drew, at `outputOffset`; nil while that
    /// isn't known. A new surface gets them with its replay, since the
    /// server's buffer may have lost the sequences that set them.
    private var tracker: OutputModeTracker?
    /// The modes from before Batty was reopened, until the first replay is drawn.
    private var savedModes: SavedTerminalModes?
    /// The current stream's `since`, and whether it came from `outputOffset`.
    private var streamSince: UInt64?
    /// The current stream's offset past the last replay byte received, once
    /// it reported its `replayPosition`.
    private var streamOffset: UInt64?
    /// The current stream's `replayPosition`; nil from a server that sends none.
    private var streamPosition: ReplayPosition?
    /// The helper passes on what a server says about modes and typed input. One
    /// from before Belfry 0.4 drops it, and silence then means nothing.
    private var helperPassesModes = false
    private var helperConfirmsSends = false
    /// The current stream's `refusal` frame, read by the `ended` that follows.
    private var streamRefusal: StreamRefusal?
    private var streamSentSavedOffset = false
    private var streamDroppedBytes: UInt64?
    private var missedOutput: RemoteMissedOutput?
    /// Typed input is numbered, and the server answers each number once its
    /// bytes are written to the terminal. It remembers the highest number of
    /// this Mac's key for each terminal, over all streams, so a number is the
    /// time in microseconds: another Tab, or Batty before a relaunch, never
    /// used it, and `belfry`, which counts from 1, never gets there.
    private var nextInputSeq: UInt64 = 1
    private var lastTypedSeq: UInt64 = 0
    private var highestAck: UInt64 = 0
    /// Said at the next `replayEnd`, or just after it when the server first
    /// tells how far typing got (`inputWait`).
    private var inputLoss = RemoteInputLoss.none
    private var inputWait: InputWait?
    /// How long a live Tab waits for that. The server sends it at once.
    static let inputProgressLimit = Duration.seconds(1)
    /// The server refused a numbered frame of the current stream. A later
    /// number that was accepted then doesn't prove that all arrived.
    private var streamRefusedInput = false
    private var lostInput: RemoteLostInput?
    private var typedLines = RemoteTypedLines()
    private var lineGuard = LostLineGuard()
    /// The server refused a `since`; after the second, attaches send none.
    private var sinceRefusals = 0
    private var sinceDisabled = false
    private var lastIfUncontrolled = false
    /// The create, attach or delayed reconnect in flight; one at a time.
    private var retryTask: Task<Void, Never>?
    /// The uptime at which the lookup or attach under way began, until the
    /// server answers it. Nil also while Start My Own creates its terminal,
    /// which a network change must not start again.
    private var unansweredSince: Duration?
    /// A create is on its way. A cancelled one may still have started a
    /// terminal, so network events and Try Again leave `retryTask` alone
    /// until it is answered. `close()` cancels it only until it is sent.
    private var creating = false
    /// A create was sent and isn't answered. Closing the Tab then leaves
    /// `retryTask` alone, so the answer still tells what the server started,
    /// and a Project's Tab keeps its turn: the next one could otherwise look
    /// for the same terminal before it is listed, and make a second.
    private var createSent = false
    /// `detach()`: nothing is reported any more. A launch asks every server.
    private var quitting = false
    /// A create of this Tab may have reached the server, and got no answer.
    /// While `terminalID` is nil, the server may run a terminal that this Tab
    /// doesn't know.
    private var createUnanswered = false
    /// `createUnanswered` was passed to the registry; false again with the
    /// next create without an answer.
    private var unansweredReported = false
    /// The create on its way, or the last one.
    private var sentCreate: RemoteSentCreate?
    private var serverNoteTask: Task<Void, Never>?
    /// The first create without an answer for the terminal that this Tab still
    /// wants. Until the Tab has one of its own, a New Remote Terminal sends
    /// nothing but this create again.
    private var lostCreate: RemoteSentCreate?
    /// The slot's terminal was made for a Tab that closed before the answer.
    private var foundUnseen = false
    private var createWait: RemoteCreateWait?
    /// The Tab was told that it waits for a restart to end, so its server may
    /// not listen for a moment.
    private var waitsOutRestart = false
    /// Bumped when the Tab asks for a turn to create, and when that ask is
    /// over: what the queue says of an earlier one is out of date.
    private var askSerial = 0
    /// The newest `order` the queue gave.
    private var lastWaitOrder: UInt64 = 0
    /// False until the surface first attaches.
    private var surfaceHasAttached = false
    /// Live bytes handed to the sink since the last replay while no surface
    /// was attached.
    private var liveBytesUnattached = 0
    /// More live output than the detached cap went to an unattached
    /// surface, so its oldest bytes were dropped, or a new surface replaced
    /// the one that drew the screen: nothing can be joined to it.
    private var needsCleanReplay = false
    private var closeForgetTask: Task<Void, Never>?
    /// Makes sure that a terminal found after a lost answer joined its Project.
    private var runJoinTask: Task<Void, Never>?
    /// `close()` leaves the ended terminal's record on the server.
    private var keepsRecord = false
    /// The user ended the terminal, in this Tab or elsewhere in this app.
    private var endAsked = false
    private var serverEndTask: Task<Result<Void, GatewayCallError>, Never>?
    /// The server said that the terminal is over, and this Tab hasn't been
    /// looked at since, so `connection` doesn't say it yet. A stream that goes
    /// live, or a new terminal, proves it wrong or out of date.
    private var foundOver = false
    /// The terminal ended while this Tab had control, so the Tab closes by
    /// itself: whether it was on screen, or the user had ended it. Nil for any
    /// other end.
    private var ownExitWasSeen: Bool?
    /// The server's description as last heard (create or list reply, a
    /// `metadata` frame or an update's answer); nil while unknown,
    /// `.some(nil)` when it has none.
    private var serverDescription: String??
    /// Whether the current stream itself told the folder, or the description
    /// was told while it was open. Belfry sends them only when they change, so
    /// what came before the stream may be out of date.
    private var heardFolder = false
    private var heardDescription = false
    /// A rename committed before the terminal had an id: sent with the
    /// create, or as an update once an existing terminal is found.
    private var pendingDescription: String??
    /// The description update in flight; each waits for the one before.
    private var descriptionTask: Task<Void, Never>?
    /// The value the last queued update sends, while updates are queued or
    /// in flight; nil once the last one queued finishes, sent or not, so the
    /// next rename is compared with `serverDescription` again. An earlier
    /// update failing leaves it set, since a later one still decides what
    /// the server ends with.
    private var queuedDescription: String??
    /// Counts scheduled updates, so only the last one to finish clears
    /// `queuedDescription`.
    private var descriptionSerial = 0

    /// The attach in flight, so tests can await it.
    var pendingAttach: Task<Void, Never>? { lock.withLock { retryTask } }
    /// The question which start of the server gets the last create, so tests
    /// can await it. It ends once the answer is stored.
    var pendingServerNote: Task<Void, Never>? { lock.withLock { serverNoteTask } }
    /// The read of an ended terminal's last output, so tests can await it.
    var pendingEndedOutput: Task<Void, Never>? {
        lock.withLock { if case .ended = connection { retryTask } else { nil } }
    }
    /// The who-controls lookup in flight, so tests can await it.
    var pendingControlLookup: Task<Void, Never>? { lock.withLock { controlLookup } }
    /// The wait for how far typing got, so tests can await it.
    var pendingInputWait: Task<Void, Never>? { lock.withLock { inputWait?.timer } }
    /// The fallback release of a held replay, so tests can await it.
    var pendingHeldRelease: Task<Void, Never>? { lock.withLock { heldFallback } }
    /// The forget `close()` started, nil when it sent none, so tests can await it.
    var closeForget: Task<Void, Never>? { lock.withLock { closeForgetTask } }
    /// The last end that was sent to the server; nil when none was.
    var serverEnd: Task<Result<Void, GatewayCallError>, Never>? { lock.withLock { serverEndTask } }
    var pendingRunJoin: Task<Void, Never>? { lock.withLock { runJoinTask } }
    /// The last description update started, so tests can await it.
    var pendingDescriptionUpdate: Task<Void, Never>? { lock.withLock { descriptionTask } }

    init(tabID: UUID, server: RemoteServerRef, request: RemoteTerminalRequest, channel: any RemoteGatewayChannel, clock: any SchedulingClock = SystemClock(), controls: RemoteControlRegistry? = nil, network: RemoteNetworkCoordinator? = nil, clientName: String = BelfryTerminalTags.currentClientName, knownDescription: String? = nil, savedModes: SavedTerminalModes? = nil, alertsReportedTo: UInt64? = nil, isAgreed: Bool = false, isAgreedToControl: Bool = false, watchesRunMember: Bool = false, restoredRole: TerminalRole? = nil, acceptsProgramRequests: Bool = RemoteTerminalBridge.takesProgramRequests, onStateChange: @escaping @Sendable (RemoteTerminalSnapshot) -> Void = { _ in }, onLinkRequest: @escaping @Sendable (RemoteLinkRequest) -> Void = { _ in }, onProgramRequest: @escaping @Sendable (RemoteProgramRequestEvent) -> Void = { _ in }, onAlerts: @escaping @Sendable () -> Void = {}, onMissedAlerts: @escaping @Sendable (MissedAlertReport) -> Void = { _ in }) {
        self.tabID = tabID
        self.alerts = TerminalAlertRelay(clock: clock, announce: onAlerts)
        self.onMissedAlerts = onMissedAlerts
        listener = RemoteOutputListener(alertsReportedTo: alertsReportedTo)
        self.savedModes = savedModes
        self.onLinkRequest = onLinkRequest
        self.acceptsProgramRequests = acceptsProgramRequests
        self.onProgramRequest = onProgramRequest
        if let knownDescription { metadata = TerminalMetadata(description: knownDescription) }
        self.clientName = clientName
        self.server = server
        serverName = server.name
        self.request = request
        let watchesRunMember = watchesRunMember || (restoredRole.map { $0 != .controller } ?? false)
        self.channel = channel
        self.clock = clock
        self.onStateChange = onStateChange
        self.controls = controls
        creates = controls?.creates ?? RemoteCreateQueue(clock: clock)
        self.network = network
        switch request {
        case .create:
            role = .controller
        case .attach(let id, let role):
            terminalID = id
            self.role = role
        case .restore(let id, let savedRole):
            terminalID = id
            role = savedRole
            restoring = true
            owesMissedAlerts = alertsReportedTo != nil
        case .projectSlot:
            role = .controller
        case .runMember(let id):
            terminalID = id
            role = watchesRunMember ? .observer : .controller
            keepsRestoredControl = restoredRole == .controller
            owesMissedAlerts = alertsReportedTo != nil
        case .runSlot(_, let reason):
            role = .controller
            connection = .stopped(.notStarted(reason))
        }
        if isAgreed { agreedTerminalID = terminalID }
        self.isAgreedToControl = isAgreedToControl
        self.watchesRunMember = watchesRunMember
        controls?.register(self)
        if let terminalID { controls?.noteTerminal(pin: server.pin, terminalID: terminalID) }
        // There is nothing to reconnect.
        if let network, startsPlace == nil {
            networkOnline = network.isOnline
            network.register(self)
        }
    }

    deinit {
        network?.unregister(id: ObjectIdentifier(self))
        if listensUnshown { controls?.listens.leave(pin: server.pin, tabID: tabID) }
        _ = programRequests.endStream()
        controlLookup?.cancel()
        inputWait?.timer.cancel()
        retryTask?.cancel()
        streamHandle?.close()
        showing?.history?.close()
        alerts.close()
        answeredTryDone?()
    }

    static func makeLive(tabID: UUID, server: RemoteServerRef, request: RemoteTerminalRequest, channel: any RemoteGatewayChannel = GatewayClient.shared, clock: any SchedulingClock = SystemClock(), controls: RemoteControlRegistry? = nil, network: RemoteNetworkCoordinator? = nil, knownDescription: String? = nil, savedModes: SavedTerminalModes? = nil, alertsReportedTo: UInt64? = nil, isAgreed: Bool = false, isAgreedToControl: Bool = false, watchesRunMember: Bool = false, restoredRole: TerminalRole? = nil, acceptsProgramRequests: Bool = RemoteTerminalBridge.takesProgramRequests, onStateChange: @escaping @Sendable (RemoteTerminalSnapshot) -> Void, onLinkRequest: @escaping @Sendable (RemoteLinkRequest) -> Void = { _ in }, onProgramRequest: @escaping @Sendable (RemoteProgramRequestEvent) -> Void = { _ in }, onAlerts: @escaping @Sendable () -> Void = {}, onMissedAlerts: @escaping @Sendable (MissedAlertReport) -> Void = { _ in }) -> (RemoteTerminalBridge, InMemoryTerminalSession) {
        let bridge = RemoteTerminalBridge(tabID: tabID, server: server, request: request, channel: channel, clock: clock, controls: controls, network: network, knownDescription: knownDescription, savedModes: savedModes, alertsReportedTo: alertsReportedTo, isAgreed: isAgreed, isAgreedToControl: isAgreedToControl, watchesRunMember: watchesRunMember, restoredRole: restoredRole, acceptsProgramRequests: acceptsProgramRequests, onStateChange: onStateChange, onLinkRequest: onLinkRequest, onProgramRequest: onProgramRequest, onAlerts: onAlerts, onMissedAlerts: onMissedAlerts)
        let session = InMemoryTerminalSession(
            write: { [weak bridge] data in bridge?.handleWrite(data) },
            resize: { [weak bridge] viewport in bridge?.handleResize(viewport) }
        )
        bridge.setSink(session)
        return (bridge, session)
    }

    func setSink(_ sink: any RemoteSurfaceSink) {
        lock.withLock { self.sink = sink }
    }

    var snapshot: RemoteTerminalSnapshot {
        lock.withLock { snapshotLocked() }
    }

    /// The connection now, ahead of the main actor's copy.
    var currentConnection: RemoteConnectionState {
        lock.withLock { connection }
    }

    /// Whether any of the terminal's text went to the surface. Until then an
    /// empty screen says nothing about its program.
    var hasDrawnText: Bool {
        lock.withLock { hasDrawn }
    }

    /// Every snapshot is made under the lock, so its sequence is lock order.
    private func snapshotLocked() -> RemoteTerminalSnapshot {
        sequence += 1
        return RemoteTerminalSnapshot(terminalID: terminalID, connection: connection, grid: grid, metadata: metadata, status: status, slotResolution: slotResolution, isNewTerminalUncertain: isNewTerminalUncertain, observedSlot: observedSlot, startOwnError: startOwnError, takeControlError: takeControlError, control: control, forgetError: forgetError, endedOutput: endedOutput, refusal: attachRefusal, trouble: troubleLocked, isSilent: isSilent && listening == .none, createWait: createWait, demotion: demotion, missedOutput: missedOutput, lostInput: lostInput, sequence: sequence, role: role, home: home, isKnownOver: foundOver && connection == .connecting)
    }

    private var troubleLocked: RemoteTabTrouble? {
        switch (connection, trouble) {
        case (.unreachable, .untrusted?), (.reconnecting, .helperUnavailable?): trouble
        default: nil
        }
    }

    /// Under the lock: the user allowed this Tab for its terminal.
    private var isAgreedLocked: Bool {
        terminalID != nil && agreedTerminalID == terminalID
    }

    /// The user allowed a program's request to open this Tab for its terminal.
    var isAgreed: Bool { lock.withLock { isAgreedLocked } }

    /// Grows with each key or paste sent to the terminal, whoever sent it.
    var typedSequence: UInt64 { lock.withLock { lastTypedSeq } }

    /// Under the lock: whether events of stream `generation` still apply.
    private func isCurrentLocked(_ generation: Int?) -> Bool {
        !closed && (generation == nil || generation == self.generation)
    }

    /// Runs right after an event passes the first generation check and the
    /// lock is released, so a test can bump the generation inside that window.
    var afterEventGateForTesting: (@Sendable () -> Void)? {
        get { lock.withLock { afterEventGate } }
        set { lock.withLock { afterEventGate = newValue } }
    }

    /// Makes the current stream stale, as an attach starting would.
    func invalidateStreamForTesting() {
        lock.withLock { generation += 1 }
    }

    var logLabel: String {
        let (name, terminalID) = lock.withLock { (serverName, terminalID) }
        return "tab \(tabID) server \(RemoteServerRef(pin: server.pin, name: name).logLabel) terminal \(terminalID ?? "-")"
    }

    /// The server's current short name, for the log.
    func rename(_ name: String) {
        lock.withLock { serverName = name }
    }

    /// Connects once the surface has a size, so a create gets the Pane's grid.
    /// Until then a Tab whose program may run already waits for its turn to listen.
    func start() {
        guard startsPlace == nil else { return }
        let (ready, waits) = lock.withLock { () -> (Bool, Bool) in
            guard !requested, !closed else { return (false, false) }
            requested = true
            return (viewport != nil, viewport == nil && listensUnshown)
        }
        if ready { begin() }
        if waits { controls?.listens.add(self, pin: server.pin, tabID: tabID) }
    }

    /// The Tab's program may be running already, so it listens for bells
    /// before it is shown.
    private var listensUnshown: Bool {
        switch request {
        case .restore, .runMember: true
        case .create, .attach, .projectSlot, .runSlot: false
        }
    }

    /// The place of a running Project that this Tab stands for, without a terminal.
    var startsPlace: String? {
        if case .runSlot(let slot, _) = request { slot } else { nil }
    }

    var isRunMember: Bool {
        if case .runMember = request { true } else { false }
    }

    /// The running Project that this Tab's create asks the server to add its
    /// terminal to.
    private var joinedRun: RunJoin? {
        if case .create(_, _, let labels, _, _) = request { RunJoin(labels: labels) } else { nil }
    }

    private func begin() {
        let (snapshot, showing) = lock.withLock { () -> (RemoteTerminalSnapshot?, Int?) in
            guard requested, !begun, !closed else { return (nil, nil) }
            begun = true
            if let showing = startShowingLocked() { return (nil, showing) }
            return (connectToDrawLocked(), nil)
        }
        if listensUnshown { controls?.listens.leave(pin: server.pin, tabID: tabID) }
        if let snapshot { onStateChange(snapshot) }
        if let showing { openHistory(showing: showing) }
    }

    /// Under the lock: connects as the Tab was asked for, and draws everything.
    /// A stream it listened on ends; then the snapshot tells so.
    private func connectToDrawLocked() -> RemoteTerminalSnapshot? {
        let listened = listening == .on
        guard endListeningLocked() else { return nil }
        startTryLocked()
        return listened ? snapshotLocked() : nil
    }

    /// Under the lock: a first try from its beginning, in place of one under way.
    private func startTryLocked() {
        let takesControl = takingControl
        unansweredSince = clock.uptime
        retryTask?.cancel()
        // Made under the lock, so a stop or retry it causes replaces it, not the reverse.
        retryTask = Task { [self] in
            guard await obtainTerminal() else { return }
            if takesControl {
                await attach(role: .controller)
            } else {
                await connect(role: lock.withLock { role })
            }
        }
    }

    /// Under the lock, when the network is back or changed: starts a first try
    /// over that the server hasn't answered, since it may wait at an address
    /// that is gone. The signal comes `settle` after the last change, so a
    /// younger try began on the network as it is now and goes on. One that got
    /// an answer goes on too, and so does a create.
    private func startOverLocked() -> Bool {
        guard !creating, terminalID != nil || projectSlot != nil,
              let began = unansweredSince, clock.uptime - began >= RemoteNetworkCoordinator.settle else { return false }
        streamHandle?.close()
        streamHandle = nil
        noteStreamDroppedLocked()
        // 0 tells the probe that no stream was ever opened.
        if generation > 0 { generation += 1 }
        if listening == .opening {
            restoreSavedRoleLocked()
        } else {
            askSerial += 1
            afterNetworkBack = true
        }
        startTryLocked()
        return true
    }

    /// The request makes a terminal, so a Tab without one can still get it.
    private var makesTerminal: Bool {
        switch request {
        case .create, .projectSlot: true
        case .attach, .restore, .runMember, .runSlot: false
        }
    }

    /// The one way to a Tab's first terminal: finds the slot's, or the one of
    /// a create without an answer, or waits for a turn and creates one. A Tab
    /// that had to wait looks again before it creates, while no other Tab here
    /// can create. False when the Tab stopped, closed, parked or tries again
    /// later, or a newer try replaced this one.
    private func obtainTerminal() async -> Bool {
        guard makesTerminal, lock.withLock({ terminalID }) == nil else { return true }
        // Read before the lookup starts: a create that ends during it may
        // have made the slot's terminal after the server answered.
        let finishedTurns = creates.finishedTurns(pin: server.pin)
        switch await lookFirst() {
        case .found: return true
        case .none: break
        case .over: return false
        }
        var refusedBefore = false
        while let turn = await takeTurn() {
            var outcome = RemoteCreateQueue.Outcome.other
            defer { creates.finish(turn, outcome) }
            if turn.waited || refusedBefore || turn.finishedTurns != finishedTurns {
                // A create sent now would fail for good on New Remote Terminal.
                if parkIfOffline() { return false }
                switch await lookFirst() {
                case .found: return true
                case .none: break
                case .over: return false
                }
            }
            switch await create() {
            case .made(let usage):
                outcome = .created(usage)
                return lock.withLock { !closed }
            case .hold(let hold):
                outcome = .refusedForNow(hold)
                refusedBefore = true
            case .over:
                return false
            }
        }
        return false
    }

    private func lookFirst() async -> SlotLookup {
        if let projectSlot { return await resolveSlot(projectSlot) }
        guard let lost = lock.withLock({ lostCreate }) else { return .none }
        return await resolveLostCreate(lost)
    }

    /// Waits for this Tab's turn to create on its server. Nil when the Tab
    /// closed or a newer try replaced this one.
    private func takeTurn() async -> RemoteCreateQueue.Turn? {
        let ask = lock.withLock { () -> Int? in
            guard !closed, !Task.isCancelled else { return nil }
            askSerial += 1
            return askSerial
        }
        guard let ask else { return nil }
        let turn = await creates.turn(pin: server.pin, tabID: tabID, kind: projectSlot == nil ? .byHand : .projectSlot) { [weak self] wait, order in
            self?.waitToCreate(wait, order: order, ask: ask)
        }
        guard let turn else { return nil }
        let goesOn = lock.withLock { () -> Bool in
            guard !closed, !Task.isCancelled else { return false }
            askSerial += 1
            return true
        }
        guard goesOn else {
            creates.finish(turn, .other)
            return nil
        }
        return turn
    }

    private func waitToCreate(_ wait: RemoteCreateWait, order: UInt64, ask: Int) {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed, ask == askSerial, order > lastWaitOrder else { return nil }
            lastWaitOrder = order
            // The server answered, so failures from before it don't count.
            failures = 0
            attachRefusal = nil
            if parksLocked(networkFailure: nil) { return snapshotLocked() }
            createWait = wait
            waitsOutRestart = wait.reason == .restarting
            connection = .reconnecting(attempt: 0)
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) waits to create: \(String(describing: wait.reason), privacy: .public), about \(wait.seconds, privacy: .public) s")
        onStateChange(snapshot)
    }

    private func parkIfOffline() -> Bool {
        let (parked, snapshot) = lock.withLock { () -> (Bool, RemoteTerminalSnapshot?) in
            guard !closed, !Task.isCancelled else { return (true, nil) }
            guard !networkOnline else { return (false, nil) }
            return (parksLocked(networkFailure: nil), snapshotLocked())
        }
        if let snapshot { onStateChange(snapshot) }
        return parked
    }

    /// Under the lock: the Tab doesn't wait for its turn to create any more.
    private func endCreateWaitLocked() {
        askSerial += 1
        createWait = nil
    }

    /// Under the lock: the Tab has its terminal and attaches for the first time.
    private func terminalObtainedLocked() {
        if createWait != nil { connection = .connecting }
        unansweredSince = clock.uptime
        endCreateWaitLocked()
    }

    /// Whether this Tab's terminal is on screen, which decides whose turn to
    /// create comes first, and whether the user has seen how it ended.
    func setOnScreen(_ onScreen: Bool) {
        lock.withLock {
            self.onScreen = onScreen
            if onScreen, Self.isOver(connection) { overWasShown = true }
            if onScreen, ownExitWasSeen == false { ownExitWasSeen = true }
        }
        if listensUnshown { controls?.listens.setOnScreen(onScreen, pin: server.pin, tabID: tabID) }
        guard makesTerminal, lock.withLock({ !closed && terminalID == nil }) else { return }
        creates.setOnScreen(onScreen, tabID: tabID)
    }

    private enum CreateStep {
        case made(TerminalUsage?)
        /// Refused for now: nothing was started.
        case hold(RemoteCreateFailure.Hold)
        /// The Tab stopped, closed or tries again later.
        case over
    }

    private func create() async -> CreateStep {
        let slot = projectSlot
        let workingDirectory: String?, command: String?, labels: [String: String], tags: [String], terminalDescription: String?
        switch request {
        case .create(let folder, let run, let its, let given, let text):
            (workingDirectory, command, labels, tags, terminalDescription) = (folder, run, its, given, text)
        case .projectSlot(let slot):
            (workingDirectory, command, labels, tags, terminalDescription) = (slot.workingDirectory, nil, slot.labels, slot.tags, slot.terminalDescription)
        case .attach, .restore, .runMember, .runSlot:
            return .over
        }
        // A try is cancelled under the same lock, so either before its
        // create starts or not at all.
        let starts = lock.withLock { () -> (Bool, repeats: Bool) in
            guard !closed, !Task.isCancelled else { return (false, false) }
            creating = true
            return (true, createUnanswered)
        }
        guard starts.0 else { return .over }
        switch await requestCreate(workingDirectory: workingDirectory, command: command, labels: labels, tags: tags, terminalDescription: terminalDescription) {
        case .success((let terminal, let usage)):
            // The answer may be an earlier create's, and is what was true then:
            // the terminal may have been used since, or have ended.
            if let slot, starts.repeats {
                let isOpen = lock.withLock { () -> Bool in
                    guard !closed else { return false }
                    creating = false
                    createSent = false
                    return true
                }
                if isOpen {
                    switch await resolveSlot(slot) {
                    case .found: return .made(usage)
                    case .over: return .over
                    case .none: break
                    }
                }
            }
            let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
                creating = false
                guard !closed else { return nil }
                createSent = false
                createUnanswered = false
                lostCreate = nil
                asksWhoControls = starts.repeats
                if slot != nil {
                    slotResolution = starts.repeats ? .reconnected : .created
                    isNewTerminalUncertain = starts.repeats
                }
                terminalObtainedLocked()
                // It reached the server, so a drop that follows isn't a
                // server missing from this network.
                afterNetworkBack = false
                terminalID = terminal.id
                // The opening frames carry no metadata, and Belfry reports a
                // folder only once it changes, so the reply's folder is the
                // only word of where a new terminal starts.
                seedFromInfoLocked(terminal)
                home = RemoteHome.derive(requested: workingDirectory, resolved: terminal.workingDirectory) ?? home
                sendPendingDescriptionLocked()
                return snapshotLocked()
            }
            guard let snapshot else {
                createAnsweredTooLate(terminal.id)
                return .made(usage)
            }
            controls?.createEnded(tabID: tabID, pin: server.pin, terminalID: terminal.id)
            creates.leave(pin: server.pin, tabID: tabID)
            logger.notice("\(self.logLabel, privacy: .public) \(starts.repeats ? "create answered when repeated" : "created", privacy: .public)")
            onStateChange(snapshot)
            // Should the server have started a second one after all, it is found.
            if starts.repeats { controls?.createStaysUnanswered(pin: server.pin) }
            return .made(usage)
        case .failure(var error):
            if let run = joinedRun, case .belfry(.http(let status, _)) = error {
                if status >= 500 { return await lookAfterFailedJoin(error) }
                if RemoteCreateFailure.of(error) == .refused, let ended = await run.refusal(of: error, on: server.target, channel) { error = ended }
            }
            // The new server isn't up yet, and no terminal can be running
            // unseen. A slot looks again anyway.
            if slot == nil, error.provesNothingWasSent, lock.withLock({ waitsOutRestart }) {
                lock.withLock { creating = false }
                return .hold(.restarting)
            }
            switch RemoteCreateFailure.of(error) {
            case .hold(let hold):
                lock.withLock { creating = false }
                return .hold(hold)
            case .unanswered where slot != nil || lock.withLock({ lostCreate != nil }):
                // Not sent again as such: the retry first looks for the
                // terminal that this one may have started.
                // The server was reached a moment ago, or never asked before,
                // so this is no network failure that parks the Tab.
                scheduleSlotRetry(networkFailure: nil)
            case .unanswered, .retryable, .refused:
                // Nothing was sent, or it would fail again.
                stop(.createFailed(error))
            }
            return .over
        }
    }

    /// The server failed after it may have started the terminal, for example
    /// because it couldn't save that it belongs to the running Project. It is
    /// looked for, and never asked for again: the server has forgotten the
    /// create.
    private func lookAfterFailedJoin(_ error: GatewayCallError) async -> CreateStep {
        let lost = lock.withLock { () -> RemoteSentCreate? in
            creating = false
            guard var lost = lostCreate ?? sentCreate else { return nil }
            lost.carriesID = false
            lost.error = lost.error ?? error
            lostCreate = lost
            createUnanswered = true
            unansweredReported = closed
            return lost
        }
        guard let lost, !lock.withLock({ closed }) else {
            controls?.createStaysUnanswered(pin: server.pin)
            return .over
        }
        if case .found = await resolveLostCreate(lost) { return .made(nil) }
        return .over
    }

    /// The create's terminal is there, but the Tab closed meanwhile or, for
    /// Start My Own, shows something else. It runs on, as after closing any
    /// remote Tab, and the registry hears of it.
    private func createAnsweredTooLate(_ terminalID: String) {
        let (quits, unanswered) = lock.withLock { () -> (Bool, Bool) in
            createSent = false
            // An earlier create of this Tab may have made another one.
            return (quitting, closed && takeUnansweredReportLocked())
        }
        if !quits { logger.notice("\(self.logLabel, privacy: .public) created \(terminalID, privacy: .public) after the tab closed") }
        controls?.createEnded(tabID: tabID, pin: server.pin, terminalID: terminalID, isUnseen: !quits)
        if unanswered { controls?.createStaysUnanswered(pin: server.pin) }
    }

    /// Under the lock, once the Tab stopped or closed: whether the server may
    /// run a terminal of this Tab that nobody here knows. True once; not
    /// while the answer that decides it is still to come.
    private func takeUnansweredReportLocked() -> Bool {
        guard createUnanswered, !unansweredReported, terminalID == nil, !createSent, !quitting else { return false }
        unansweredReported = true
        return true
    }

    /// The server sent no answer. It may have acted on the call, unless the
    /// error proves that nothing was sent.
    static func isUnanswered(_ error: GatewayCallError) -> Bool {
        RemoteCreateFailure.of(error) == .unanswered
    }

    /// Under the lock: stores the folder, the description and an untyped startup
    /// command that a create reply or terminal list reported, except one that something newer told. Returns
    /// whether it changed anything.
    @discardableResult
    private func seedFromInfoLocked(_ info: TerminalInfo?, folder: Bool = true, description: Bool = true) -> Bool {
        guard let info else { return false }
        var changed = folder && seedWorkingDirectoryLocked(info.workingDirectory)
        // The list says it for as long as the terminal is there. Once somebody typed in it, it is old news.
        if !Self.wasTypedIn(info), noteInputNotTypedLocked(info.inputNotTyped) { changed = true }
        if description {
            serverDescription = .some(info.description)
            if mergeDescriptionLocked(info.description.map { .set($0) } ?? .cleared, quietWhenAbsent: true) { changed = true }
        }
        return changed
    }

    /// How long after a terminal's start its server can still give up on typing the startup command.
    private static let startupTypingLimit: TimeInterval = 10

    /// Input until `startupTypingLimit` may have come before the server gave up, and a terminal's own
    /// replies count as input, so it says nothing. Both times are the server's.
    private static func wasTypedIn(_ info: TerminalInfo) -> Bool {
        info.lastInputAt.map { $0 >= info.createdAt.addingTimeInterval(startupTypingLimit) } ?? false
    }

    /// Under the lock: the server left a running Project's startup command
    /// untyped. Returns whether that is new.
    private func noteInputNotTypedLocked(_ skipped: InputNotTyped?) -> Bool {
        guard isRunMember, let skipped, metadata?.inputNotTyped != skipped else { return false }
        var merged = metadata ?? TerminalMetadata()
        merged.inputNotTyped = skipped
        metadata = merged
        logger.notice("\(self.tabID, privacy: .public): the server left the startup command untyped, \(skipped.bytes, privacy: .public) bytes")
        return true
    }

    /// Under the lock: puts a description change into `metadata`. With
    /// `quietWhenAbsent`, a clear of a description never shown changes
    /// nothing. Returns whether it changed anything.
    private func mergeDescriptionLocked(_ change: TerminalMetadata.DescriptionChange, quietWhenAbsent: Bool = false) -> Bool {
        var merged = metadata ?? TerminalMetadata()
        switch change {
        case .set(let text):
            merged.description = text
            merged.descriptionCleared = nil
        case .cleared:
            if quietWhenAbsent, merged.description == nil { return false }
            merged.description = nil
            merged.descriptionCleared = true
        }
        guard merged != metadata else { return false }
        metadata = merged
        return true
    }

    /// Under the lock: stores a folder a create reply or terminal list
    /// reported. One without a folder means that the server doesn't know.
    /// Returns whether it changed anything.
    private func seedWorkingDirectoryLocked(_ folder: String?) -> Bool {
        guard let folder, !folder.isEmpty else { return false }
        guard metadata?.workingDirectory != folder else { return false }
        var merged = metadata ?? TerminalMetadata()
        merged.workingDirectory = folder
        metadata = merged
        return true
    }

    /// Every create is sent here, Start My Own's included, and only while the
    /// Tab still wants it; `generation` is Start My Own's. One without an
    /// answer that asked for the same is sent again with its id. The caller
    /// tells the registry of a terminal it got.
    private func requestCreate(generation: Int? = nil, workingDirectory: String?, command: String?, labels: [String: String], tags: [String], terminalDescription: String?) async -> Result<(TerminalInfo, TerminalUsage?), GatewayCallError> {
        // A rename committed before now goes in the create; one committed
        // while it is in flight is sent once the reply names the terminal.
        // So is one that a repeat meets: its answer has the first description.
        let isByHand = generation == nil && projectSlot == nil
        let (viewport, pending, again) = lock.withLock { () -> (TerminalGrid?, String??, RemoteSentCreate?) in
            let again = lostCreate.flatMap { lost in
                isByHand || (lost.isRemembered(at: .init(clock)) && lost.asksFor(workingDirectory: workingDirectory, labels: labels)) ? lost : nil
            }
            defer { if again == nil { pendingDescription = nil } }
            return (viewport, pendingDescription, again)
        }
        let size = viewport ?? TerminalGrid(columns: 80, rows: 24)
        let body = CreateTerminalRequest(
            workingDirectory: workingDirectory, command: command, columns: Int(size.columns), rows: Int(size.rows),
            pixelWidth: Int(size.pixelWidth), pixelHeight: Int(size.pixelHeight), labels: labels, purpose: .interactive,
            client: clientName, tags: BelfryTerminalTags.sanitized(tags),
            description: pending ?? RemoteTerminalDescription.normalized(terminalDescription)
        )
        let result: Result<GatewayReply, GatewayCallError>
        var sending: RemoteSentCreate?
        if case .connected(let ack) = await channel.awaitConnected() {
            let known = channel.lastInstanceID(pin: server.pin)
            sending = lock.withLock {
                guard isCurrentLocked(generation), !Task.isCancelled else { return nil }
                if let again {
                    // Time passed, or the helper was replaced, since the check.
                    guard again.isRemembered(at: .init(clock)), ack.passesCreateIDs || !isByHand else { return nil }
                }
                createSent = true
                let create = again ?? RemoteSentCreate(body: body, sentAt: .init(clock), carriesID: ack.passesCreateIDs, instanceID: known)
                sentCreate = create
                return create
            }
        }
        if let sending {
            // Before the server can list what it starts.
            controls?.createStarted(tabID: tabID, pin: server.pin, labels: labels, folder: workingDirectory)
            // Only a New Remote Terminal depends on it.
            if again == nil, sending.carriesID, isByHand { noteServer(of: sending) }
            do throws(GatewayCallError) {
                result = .success(try await channel.call(.create(server.target, sending.body)))
            } catch {
                result = .failure(error)
            }
        } else {
            result = .failure(.gatewayUnavailable(reason: "The Remote Terminals helper isn't connected."))
        }
        if case .success(.created(let terminal, let usage)) = result { return .success((terminal, usage)) }
        // A refusal started nothing, but a create before it may have.
        let mayHaveStarted = if case .failure(let error) = result { sending != nil && Self.isUnanswered(error) && !error.provesNothingWasSent } else { false }
        let (startedNone, reports) = lock.withLock { () -> (Bool, Bool) in
            createSent = false
            // Kept from the first sending on: the server counts from there.
            if mayHaveStarted, again == nil {
                lostCreate = sentCreate
                if case .failure(let error) = result { lostCreate?.error = error }
            }
            // Start My Own goes back to observing, whatever became of it.
            guard creating else { return (!mayHaveStarted, mayHaveStarted && !quitting) }
            if mayHaveStarted {
                createUnanswered = true
                unansweredReported = false
            }
            // For the terminal a slot's next lookup finds or creates.
            if pendingDescription == nil, again == nil { pendingDescription = pending }
            // An open Tab looks again, or says so when it stops.
            return (!createUnanswered, closed && takeUnansweredReportLocked())
        }
        if startedNone { controls?.createEnded(tabID: tabID, pin: server.pin, terminalID: nil) }
        if reports { controls?.createStaysUnanswered(pin: server.pin) }
        switch result {
        case .success: return .failure(.other("The server answered a create with something else."))
        case .failure(let error): return .failure(error)
        }
    }

    /// Asks which start of the server gets the create, without making it wait.
    private func noteServer(of create: RemoteSentCreate) {
        let task = Task { [weak self, channel, server, clock] in
            guard case .info(let info)? = try? await channel.call(.info(server.target)) else { return }
            let now = RemoteSentCreate.Moment(clock)
            guard let self else { return }
            lock.withLock {
                if self.sentCreate?.id == create.id { self.sentCreate?.noteServer(info, at: now) }
                if self.lostCreate?.id == create.id { self.lostCreate?.noteServer(info, at: now) }
            }
        }
        lock.withLock { serverNoteTask = task }
    }

    /// Finds the terminal of a New Remote Terminal's create that got no answer.
    /// `.none` when it isn't there and this server is sure to answer a repeat
    /// without starting a second one. In doubt the Tab stops, as #1204 has it.
    private func resolveLostCreate(_ lost: RemoteSentCreate) async -> SlotLookup {
        guard case .connected(let ack) = await awaitHelper() else {
            scheduleSlotRetry(networkFailure: nil)
            return .over
        }
        let details: ServerInfo, list: [TerminalInfo]
        do throws(GatewayCallError) {
            // The list last: what it doesn't show has to hold until the repeat.
            guard case .info(let info) = try await channel.call(.info(server.target)),
                  case .terminals(let terminals) = try await channel.call(.terminals(server.target, labels: [RemoteSentCreate.label: lost.id])) else {
                stop(.createFailed(lost.error ?? .other("The server answered with something else.")))
                return .over
            }
            (details, list) = (info, terminals)
        } catch {
            guard !Task.isCancelled else { return .over }
            switch RemoteStopReason.classify(.failed(error)) {
            case .stop(let reason): stop(reason)
            case .retry, .observe, .reconnectNow: scheduleSlotRetry(networkFailure: Self.networkFailure(error))
            }
            return .over
        }
        guard !Task.isCancelled else { return .over }
        if let found = lostTerminal(lost, in: list, ack) {
            let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
                guard !closed else { return nil }
                createUnanswered = false
                lostCreate = nil
                afterNetworkBack = false
                asksWhoControls = true
                terminalID = found.id
                terminalObtainedLocked()
                seedFromInfoLocked(found)
                sendPendingDescriptionLocked()
                return snapshotLocked()
            }
            guard let snapshot else { return .over }
            controls?.createEnded(tabID: tabID, pin: server.pin, terminalID: found.id)
            creates.leave(pin: server.pin, tabID: tabID)
            logger.notice("\(self.logLabel, privacy: .public) found the terminal of its unanswered create")
            onStateChange(snapshot)
            if let run = joinedRun {
                let (target, channel, clock) = (server.target, channel, clock)
                // It goes on when the Tab closes: the terminal runs all the same.
                let task = Task { await run.addIfMissing(found.id, on: target, channel, clock: clock) }
                lock.withLock { runJoinTask = task }
            }
            return .found
        }
        // Read again: the server may have said since which start of it that was.
        let known = lock.withLock { lostCreate } ?? lost
        guard ack.passesCreateIDs, known.canBeRepeated(on: details, at: .init(clock)) else {
            logger.notice("\(self.logLabel, privacy: .public) can't repeat its create safely")
            stop(.createFailed(lost.error ?? .other("The server didn't answer.")))
            return .over
        }
        lock.withLock {
            afterNetworkBack = false
            if !Task.isCancelled { unansweredSince = nil }
        }
        return .none
    }

    private func lostTerminal(_ lost: RemoteSentCreate, in list: [TerminalInfo], _ ack: GatewayHelloAck) -> TerminalInfo? {
        guard case .ready(let key) = ack.key else { return nil }
        return list.first {
            $0.labels[RemoteSentCreate.label] == lost.id && RemoteTerminalOwnership.isOwn($0, myKeyHash: key.pin, myClient: clientName)
        }
    }

    private enum SlotLookup {
        case found
        case none
        /// The Tab stopped or tries again later, or a newer try replaced
        /// this one.
        case over
    }

    /// How every try starts: connects to the helper if needed. The Tab says so when the helper
    /// stays out of reach, and stops saying it once the helper answers.
    private func awaitHelper() async -> GatewayClient.Status {
        let status = await channel.awaitConnected()
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed, !Task.isCancelled else { return nil }
            helperOutage = RemoteHelperOutage(status)
            guard helperOutage == nil, case .helperUnavailable? = trouble else { return nil }
            trouble = nil
            return snapshotLocked()
        }
        if let snapshot { onStateChange(snapshot) }
        return status
    }

    /// Under the lock, after a failed try that didn't park the Tab.
    private func noteHelperOutageLocked() {
        let shown = if case .helperUnavailable? = trouble { true } else { false }
        trouble = helperOutage.flatMap { shown || failures >= Self.helperOutageShownAfter ? .helperUnavailable($0) : nil }
    }

    /// Finds the slot's terminal: this Mac's own running one (controller
    /// unless another client, or another Tab here, holds control), else one another device made
    /// (observer). Creates nothing.
    private func resolveSlot(_ slot: ProjectSlotRequest) async -> SlotLookup {
        lock.withLock { if !Task.isCancelled { unansweredSince = clock.uptime } }
        guard case .connected = await awaitHelper() else {
            scheduleSlotRetry(networkFailure: nil)
            return .over
        }
        let myKeyHash: String
        let list: [TerminalInfo]
        do throws(GatewayCallError) {
            guard case .device(let device) = try await channel.call(.device(server.target)) else {
                stop(.unavailable(.other("The server answered a device request with something else.")))
                return .over
            }
            myKeyHash = device.keyHash
            guard case .terminals(let terminals) = try await channel.call(.terminals(server.target, labels: slot.labels)) else {
                stop(.unavailable(.other("The server answered a terminal list with something else.")))
                return .over
            }
            list = terminals
        } catch {
            guard !Task.isCancelled else { return .over }
            switch RemoteStopReason.classify(.failed(error)) {
            case .stop(let reason): stop(reason)
            case .retry, .observe, .reconnectNow: scheduleSlotRetry(networkFailure: Self.networkFailure(error))
            }
            return .over
        }
        guard !Task.isCancelled else { return .over }
        let running = list
            .filter { info in
                guard case .running = info.state else { return false }
                return slot.labels.allSatisfy { info.placementLabels[$0.key] == $0.value }
            }
            .sorted { $0.createdAt > $1.createdAt }
        let clientName = clientName
        let mine = running.first { RemoteTerminalOwnership.isOwn($0, myKeyHash: myKeyHash, myClient: clientName) }
        let outcome: (String, TerminalRole, SlotResolution)?
        var mayBeHeldHere = false
        if let mine {
            let role = RemoteAttachRole.choose(preferred: .controller, info: mine, myKeyHash: myKeyHash, myClient: clientName)
            outcome = (mine.id, role, role == .controller ? .reconnected : .observing)
            mayBeHeldHere = role == .controller
        } else if let other = running.first {
            outcome = (other.id, .observer, .observing)
        } else {
            outcome = nil
        }
        let observed = outcome != nil && mine == nil ? running.first.flatMap { ObservedSlot.of($0, myKeyHash: myKeyHash, myClient: clientName) } : nil
        let controlInfo = (mine ?? running.first).map { RemoteControlInfo.of($0, myKeyHash: myKeyHash, myClient: clientName) }
        let found = mine ?? running.first
        if let (id, role, resolution) = outcome {
            let untouched = found.map { Self.isUntouched($0, myKeyHash: myKeyHash, myClient: clientName) } ?? false
            let commit = { (heldHere: Bool, othersMade: Bool, unseen: Bool, mayBeUnrun: Bool) -> (RemoteTerminalSnapshot, Bool)? in
                self.lock.withLock { () -> (RemoteTerminalSnapshot, Bool)? in
                    guard !self.closed else { return nil }
                    self.terminalID = id
                    self.role = heldHere ? .observer : role
                    // `.created` has the slot's command typed. So only for a
                    // terminal nobody has used, and that this Tab's unanswered
                    // create must have started (the lookup before the create
                    // didn't list it, and no other Tab here can have made it),
                    // or that was made in the same folder for a Tab that
                    // closed too soon to type there. When in doubt nothing is typed.
                    let started = (self.createUnanswered || unseen) && resolution == .reconnected && !othersMade && untouched
                    self.foundUnseen = unseen
                    // Start My Own may still ask for it after another one's.
                    if mine != nil { self.lostCreate = nil }
                    self.slotResolution = heldHere ? .observing : started ? .created : resolution
                    self.isNewTerminalUncertain = self.slotResolution == .reconnected && (self.createUnanswered || mayBeUnrun)
                    self.observedSlot = observed
                    self.control = controlInfo
                    self.terminalObtainedLocked()
                    self.seedFromInfoLocked(found)
                    self.sendPendingDescriptionLocked()
                    return (self.snapshotLocked(), heldHere)
                }
            }
            // The check and the commit are one step, so of two slots resolving
            // the same terminal at once, the second sees the first's claim.
            let committed = if let controls {
                controls.decidingFound(pin: server.pin, terminalID: id, labels: slot.labels, folder: slot.workingDirectory, tabID: tabID, for: self) { heldHere, othersMade, unseen, mayBeUnrun in
                    commit(mayBeHeldHere && heldHere, othersMade, unseen, mayBeUnrun)
                }
            } else {
                commit(false, true, false, false)
            }
            guard let (snapshot, heldHere) = committed else { return .over }
            if heldHere {
                logger.notice("\(self.logLabel, privacy: .public) project slot observing (held by a Tab here)")
            } else {
                logger.notice("\(self.logLabel, privacy: .public) project slot \(snapshot.slotResolution.map { String(describing: $0) } ?? "-", privacy: .public)")
            }
            creates.leave(pin: server.pin, tabID: tabID)
            onStateChange(snapshot)
            // It shows another device's, and its own may still start.
            if mine == nil, lock.withLock({ () -> Bool in
                guard !closed, createUnanswered, !unansweredReported else { return false }
                unansweredReported = true
                return true
            }) { controls?.createStaysUnanswered(pin: server.pin) }
            return .found
        }
        // The server answered, so it is on this network.
        lock.withLock {
            afterNetworkBack = false
            if !Task.isCancelled { unansweredSince = nil }
        }
        return .none
    }

    /// Made by this app on this Mac, as far as the server says, and never
    /// controlled or typed into since. `createdAt` isn't compared with the
    /// time of a create: the server's clock may differ from this Mac's.
    private static func isUntouched(_ info: TerminalInfo, myKeyHash: String, myClient: String) -> Bool {
        guard case .device(_, let keyHash) = info.creator, keyHash == myKeyHash, info.client == myClient else { return false }
        return info.lastInputAt == nil && info.lastControlledAt == nil && info.controller == nil && info.controlledBy == nil
    }

    /// Looks for the Tab's terminal again after the backoff, or waits for
    /// the network when it is the network that failed. Does nothing for a
    /// try that a newer one replaced.
    private func scheduleSlotRetry(networkFailure: GatewayCallError?) {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed, !Task.isCancelled else { return nil }
            creating = false
            endCreateWaitLocked()
            failures += 1
            if parksLocked(networkFailure: networkFailure) { return snapshotLocked() }
            noteHelperOutageLocked()
            let delay = Self.backoff[min(failures, Self.backoff.count) - 1]
            connection = .reconnecting(attempt: failures)
            retryTask?.cancel()
            let clock = clock
            retryTask = Task { [weak self] in
                await clock.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                guard await obtainTerminal() else { return }
                await connect(role: lock.withLock { self.role })
            }
            return snapshotLocked()
        }
        guard let snapshot else { return }
        guard case .unreachable = snapshot.connection else {
            logger.notice("\(self.logLabel, privacy: .public) no terminal yet; looking again")
            onStateChange(snapshot)
            return
        }
        logger.notice("\(self.logLabel, privacy: .public) unreachable; \(Self.waitsFor, privacy: .public)")
        onStateChange(snapshot)
        controls?.tabWaitsForServer(pin: server.pin)
    }

    /// `tools/remote-loop-scenarios.zsh` waits for these words.
    private static let waitsFor = "waiting for a network change or the server"

    /// What the terminal list says a restored Tab should do.
    enum ProbeOutcome: Sendable, Equatable {
        case attach(TerminalRole)
        /// Attach as controller with `ifUncontrolled`, so the server refuses
        /// (4002) if another client took control since the list.
        case attachIfUncontrolled
        /// Another Tab here holds or is taking control: attach as observer,
        /// and save as observer, so the next launch has one controller.
        case observeHeldHere
        /// A restored agent terminal: attach as observer, and save as
        /// observer, so quitting or closing hands it back to the agent.
        case observeAgent
        case gone
        case exited(Int32)
        case stop(RemoteStopReason)
        case retry
    }

    /// The Tab is done with its terminal, and doesn't go back to it by itself.
    private static func isOver(_ connection: RemoteConnectionState) -> Bool {
        switch connection {
        case .stopped(.gone), .stopped(.createFailed), .stopped(.notOwn), .stopped(.released), .stopped(.displaced), .ended: true
        case .connecting, .live, .reconnecting, .unreachable, .stopped: false
        }
    }

    /// The layout snapshot's record of this Tab, or nil when there is
    /// nothing to come back to: no terminal id yet, or the Tab is done with
    /// its terminal and was on screen since. One that nobody has seen keeps
    /// its record, so the next launch can say what happened. The role is the
    /// current one, so a Tab demoted while open is saved as an observer,
    /// except when only restore demoted it. One that was released or replaced
    /// is saved as an observer too: only the user takes control again.
    var persistedRecord: (terminalID: String, role: TerminalRole, agreed: Bool, agreedToControl: Bool)? {
        lock.withLock {
            guard let terminalID else { return nil }
            guard !overWasShown else { return nil }
            let savedRole: TerminalRole = switch connection {
            case .stopped(.released), .stopped(.displaced): .observer
            // Else the next launch would ask for control that this Tab never had.
            case _ where isRunMember && !hadControlLocked: keepsRestoredControlLocked ? .controller : .observer
            default: keepsSavedController ? .controller : role
            }
            return (terminalID, savedRole, isAgreedLocked, isAgreedLocked && isAgreedToControl)
        }
    }

    /// The terminal's modes for the layout snapshot.
    var persistedModes: SavedTerminalModes? {
        lock.withLock {
            if listening == .on, let modes = listener.modes { return modes.savedModes }
            return savedModes ?? tracker?.savedModes
        }
    }

    /// For the layout snapshot: every alert up to here was reported.
    var persistedAlertPosition: UInt64? {
        lock.withLock { listener.alertsReportedTo }
    }

    /// The layout is saved for the last time: the next launch needs only the
    /// output after this.
    func noteAlertsHeard() {
        lock.withLock { listener.noteAllHeard() }
    }

    /// Asks the server for the terminal's state and who controls it, so an
    /// attach never takes control from another client: `wanted` controller
    /// becomes observer while someone else holds control. A server that
    /// won't list terminals (403) gets an observer attach. Control held by
    /// this app's own stream, or by a stream without a name that has this Mac's
    /// key, counts as free unless another Tab here holds it. A controller attach
    /// uses `ifUncontrolled` when the server offers it. An agreed Tab that wasn't live yet has nothing to come back
    /// to, so without `ifUncontrolled` it only observes, and so it does at its
    /// first attach when another program with this Mac's key has control. For a Tab
    /// of a running Project `RunMemberControl` decides, and without
    /// `ifUncontrolled` it only observes.
    private func probeRole(wanted: TerminalRole, restoring: Bool) async -> ProbeOutcome {
        let label = restoring ? "restore probe" : "reconnect probe"
        let framesBefore = lock.withLock { () -> Int in
            probeNetworkFailure = nil
            return controlFrames
        }
        guard case .connected(let ack) = await awaitHelper() else { return .retry }
        let ackKeyHash: String? = if case .ready(let key) = ack.key { key.pin } else { nil }
        let (known, agreed, firstAttach, neverOpened) = lock.withLock { (terminalID, isAgreedLocked, !wasLive, generation == 0) }
        guard let terminalID = known else { return .gone }
        let toControl = isAgreedToControl
        var device: DeviceInfo?
        if isRunMember || joinedRun != nil {
            // At each attach: the server's user can change what this Mac may do.
            switch await answerForRun(to: .device) {
            case .success(.device(let info)): device = info
            case .success: return .stop(.unavailable(.other("The server answered a device request with something else.")))
            case .failure(let error): return probeFailed(error)
            }
        }
        let reply: GatewayReply
        do throws(GatewayCallError) {
            reply = try await answerForRun(to: .terminals).get()
        } catch {
            if case .belfry(.http(403, _)) = error {
                logger.notice("\(self.logLabel, privacy: .public) \(label, privacy: .public): listing not permitted; attaching as observer")
                return .attach(.observer)
            }
            return probeFailed(error)
        }
        let myKeyHash = device?.keyHash ?? ackKeyHash
        guard case .terminals(let list) = reply else {
            return .stop(.unavailable(.other("The server answered a terminal list with something else.")))
        }
        guard let info = list.first(where: { $0.id == terminalID }) else {
            logger.notice("\(self.logLabel, privacy: .public) \(label, privacy: .public): state=gone")
            return .gone
        }
        // Ownership is judged only with a ready key; without one the
        // server's control rule is the only guard, as before.
        let own = RemoteTerminalOwnership.isOwn(info, myKeyHash: myKeyHash, myClient: clientName)
        if restoring, myKeyHash != nil, !own, !agreed {
            // Before the state check, so a saved controller never forgets
            // another app's ended terminal.
            logger.notice("\(self.logLabel, privacy: .public) restore probe: not own")
            return .stop(.notOwn(RemoteSlotOrigin.of(info.creator)))
        }
        let control = RemoteAttachRole.control(of: info, myKeyHash: myKeyHash, myClient: clientName)
        let runMember = device.map { device in
            let (hadControl, mayRemain) = lock.withLock { (hadControlLocked, ownStreamMayRemainLocked) }
            return RunMemberControl.of(info, device: device, myClient: clientName, hadControl: hadControl, ownStreamMayRemain: mayRemain)
        }
        let controlInfo = RemoteControlInfo.of(info, myKeyHash: myKeyHash, myClient: clientName, agreed: agreed, toControl: toControl, runMember: runMember)
        let mayControl = myKeyHash == nil || RemoteTerminalOwnership.mayControl(info, myKeyHash: myKeyHash, myClient: clientName, agreed: agreed)
        // An agreement only to watch leaves such a terminal to its creator.
        let mayAskForControl = mayControl && !(agreed && !toControl && controlInfo.creatorOnlyByOther)
        // Take Control, not Start My Own, where the user allowed it.
        let observed = mayControl ? nil : ObservedSlot.of(info, myKeyHash: myKeyHash, myClient: clientName)
        lock.withLock {
            takeControlInfoLocked(controlInfo, askedAt: framesBefore)
            lastOutputAt = info.lastOutputAt
            startedLately = abs(clock.now.timeIntervalSince(info.createdAt)) < Self.recentStart
            // No stream is open yet and a new attach gets no metadata
            // replay, so the list's folder and description are the newest there are.
            seedFromInfoLocked(info)
        }
        switch info.state {
        case .exited(let code):
            logger.notice("\(self.logLabel, privacy: .public) \(label, privacy: .public): controller=\(String(describing: control), privacy: .public) state=exited")
            return .exited(code)
        case .unknown(let name):
            logger.notice("\(self.logLabel, privacy: .public) \(label, privacy: .public): state=\(name, privacy: .public) (unknown), not attaching")
            return .stop(.unavailable(.other(String(localized: "The terminal is in a state this version of Batty doesn't know (\(name)), so it can't be shown here."))))
        case .running:
            if let runMember {
                logger.notice("\(self.logLabel, privacy: .public) run probe: controller=\(String(describing: control), privacy: .public) \(String(describing: runMember), privacy: .public)")
                // A program made it to use itself: quitting handed it back.
                if info.parent != nil || controlInfo.agent != nil { lock.withLock { keepsRestoredControl = false } }
                return await runMemberRole(runMember, wanted: wanted, control: control, terminalID: terminalID)
            }
            if restoring, controlInfo.agent != nil {
                logger.notice("\(self.logLabel, privacy: .public) restore probe: agent terminal, observing")
                lock.withLock { observedSlot = observed }
                return .observeAgent
            }
            guard mayAskForControl, RemoteAttachRole.choose(preferred: wanted, info: info, myKeyHash: myKeyHash, myClient: clientName) == .controller else {
                logger.notice("\(self.logLabel, privacy: .public) \(label, privacy: .public): controller=\(String(describing: control), privacy: .public) own=\(own, privacy: .public) agreed=\(agreed, privacy: .public) state=running")
                lock.withLock { observedSlot = observed }
                return .attach(.observer)
            }
            if controls?.deciding(pin: server.pin, terminalID: terminalID, for: self, { $0 }) == true {
                logger.notice("\(self.logLabel, privacy: .public) \(label, privacy: .public): controller=\(String(describing: control), privacy: .public) heldHere=yes")
                return .observeHeldHere
            }
            if agreed, !restoring, neverOpened, control == .mine {
                // Not a stream of this Tab, so another program with this
                // Mac's key, such as `belfry`. The server counts it as free.
                logger.notice("\(self.logLabel, privacy: .public) \(label, privacy: .public): controlled by another program of this Mac")
                return .attach(.observer)
            }
            let offered = await offersIfUncontrolled()
            logger.notice("\(self.logLabel, privacy: .public) \(label, privacy: .public): controller=\(String(describing: control), privacy: .public) state=running ifUncontrolled=\(offered ? "offered" : "absent", privacy: .public)")
            if offered { return .attachIfUncontrolled }
            return .attach(agreed && firstAttach ? .observer : .controller)
        }
    }

    /// What a call that failed during a probe means for the Tab.
    private func probeFailed(_ error: GatewayCallError) -> ProbeOutcome {
        // Away again, so its time to notice an old stream starts anew.
        lock.withLock { ownKeySeenAt = nil }
        switch RemoteStopReason.classify(.failed(error)) {
        case .stop(let reason): return .stop(reason)
        case .retry, .observe, .reconnectNow:
            lock.withLock { probeNetworkFailure = Self.networkFailure(error) }
            return .retry
        }
    }

    private func runMemberRole(_ rule: RunMemberControl, wanted: TerminalRole, control: RemoteAttachRole.Control, terminalID: String) async -> ProbeOutcome {
        guard wanted == .controller else { return .attach(.observer) }
        if control == .mine, rule == .watch(mayTake: true), lock.withLock({ waitsForOldStreamLocked() }) {
            logger.notice("\(self.logLabel, privacy: .public) run probe: the old stream may still count; asking again")
            return .retry
        }
        guard rule == .control else {
            lock.withLock {
                switch control {
                case .free, .own: break
                case .mine:
                    if case .none = ownControl { watchesOwnKeySince = RemoteSentCreate.Moment(clock) } else { losesRestoredControlLocked() }
                case .held, .otherProgram: losesRestoredControlLocked()
                }
            }
            return .attach(.observer)
        }
        if controls?.deciding(pin: server.pin, terminalID: terminalID, for: self, { $0 }) == true {
            lock.withLock { keepsRestoredControl = false }
            return .observeHeldHere
        }
        switch await answerForRun(to: .info) {
        case .success(.info(let info)) where info.offers(ServerCapability.streamIfUncontrolled): return .attachIfUncontrolled
        case .success: return .attach(.observer)
        case .failure(let error): return probeFailed(error)
        }
    }

    /// Under the lock: this Tab has control, or had it when its connection
    /// dropped. An attach that the server never confirmed doesn't count.
    private var hadControlLocked: Bool {
        switch ownControl {
        case .none: false
        case .held: true
        case .opening(_, let had), .dropped(_, let had): had
        }
    }

    /// Under the lock: the Tab is still saved as the controller that it was
    /// when Batty quit. Control by this Mac's key can be the lost stream of
    /// that time, but not for longer than the server counts one. Only the time
    /// that this Mac was awake counts: asleep it hears nothing of the server.
    private var keepsRestoredControlLocked: Bool {
        keepsRestoredControl && (asksAgainWhenShown || waitsThroughSilence || watchesOwnKeySince.map { (clock.uptime - $0.uptime) / .seconds(1) <= Self.lostStreamLimit } ?? true)
    }

    /// Under the lock: somebody else has control. A Tab that nobody has looked
    /// at asks again when it is shown.
    private func losesRestoredControlLocked() {
        if listening == .none { keepsRestoredControl = false }
    }

    /// Under the lock: the server may still count this Tab's last stream as
    /// controller, since it was sent or dropped only a moment ago.
    private var ownStreamMayRemainLocked: Bool {
        switch ownControl {
        case .none: false
        case .held: true
        case .opening(let moment, _), .dropped(let moment, _): isRecentLocked(moment)
        }
    }

    /// Under the lock: a stream lost at `moment` may still count on the server.
    private func isRecentLocked(_ moment: RemoteSentCreate.Moment, limit: TimeInterval = lostStreamLimit) -> Bool {
        RemoteSentCreate.Moment(clock).seconds(since: moment).map { $0 <= limit } ?? false
    }

    /// Under the lock, when this Mac's key has control long after this Tab
    /// lost its stream. A server that slept or was out of reach drops an old
    /// stream only some time after it is back; one that keeps its control for
    /// longer is another app's of this Mac.
    private func waitsForOldStreamLocked() -> Bool {
        if case .none = ownControl { return false }
        guard listening != .opening else { return false }
        guard let ownKeySeenAt else {
            self.ownKeySeenAt = RemoteSentCreate.Moment(clock)
            // The server answers, so the tries follow quickly again.
            failures = 0
            return true
        }
        return isRecentLocked(ownKeySeenAt)
    }

    /// Under the lock, as an attach is sent. Tries that the server never
    /// confirms don't make the time for the old stream longer.
    private func noteOpeningLocked(_ role: TerminalRole, connected: Bool) {
        ownKeySeenAt = nil
        guard role == .controller else {
            ownControl = .none
            return
        }
        keepsRestoredControl = keepsRestoredControlLocked
        watchesOwnKeySince = nil
        asksAgainWhenShown = false
        guard connected else { return }
        switch ownControl {
        case .none: ownControl = .opening(since: .init(clock), had: false)
        case .held: ownControl = .opening(since: .init(clock), had: true)
        case .dropped(let since, let had): ownControl = .opening(since: since, had: had)
        case .opening: break
        }
    }

    /// Under the lock: any frame but a refusal means that the server attached
    /// the stream.
    private func noteFrameLocked(_ frame: StreamFrame) {
        guard case .opening = ownControl else { return }
        switch frame {
        case .error, .refusal: break
        default:
            ownControl = .held
            keepsRestoredControl = false
        }
    }

    private func noteStreamDroppedLocked() {
        // Whose control it was stays unknown, however long the server is away.
        if keepsRestoredControlLocked { watchesOwnKeySince = nil }
        switch ownControl {
        case .held: ownControl = .dropped(since: .init(clock), had: true)
        case .opening(let since, let had): ownControl = .dropped(since: since, had: had)
        case .none, .dropped: break
        }
    }

    private func onlyWatchesLocked(_ generation: Int) -> Bool {
        isCurrentLocked(generation) && listening == .none && connection == .live(.observer) && role == .observer && !roleIsChosen
    }

    /// Somebody took control while this Tab watched: the server tells of a new
    /// controller only, so it isn't a stream lost before.
    private func controlWasTaken(generation: Int) {
        lock.withLock {
            guard isCurrentLocked(generation), isRunMember, listening == .none, role == .observer else { return }
            watchesOwnKeySince = nil
            waitsThroughSilence = false
            keepsRestoredControl = false
        }
    }

    /// Somebody has control now. If it was taken from this Tab by a stream with
    /// this app's name and key, and no Tab here has the terminal, it is one that
    /// this Tab gave up on.
    private func noteLateOwnStream(_ control: TerminalControl, generation: Int) {
        let late = lock.withLock { () -> String? in
            guard isCurrentLocked(generation) else { return nil }
            defer { wasDemoted = false }
            lostToOwnStream = false
            guard wasDemoted, let terminalID, let myKeyHash, case .device(_, myKeyHash)? = control.controlledBy,
                  control.controllerStream == ControllerStreamName.of(GatewayStreamName.of(terminalID: terminalID, client: clientName)) else { return nil }
            return terminalID
        }
        // Outside the bridge's lock: the registry locks itself, then holders.
        guard let late, controls?.deciding(pin: server.pin, terminalID: late, for: self, { $0 }) != true else { return }
        lock.withLock {
            guard isCurrentLocked(generation), role == .observer else { return }
            lostToOwnStream = true
            pendingDemotion = false
        }
        logger.notice("\(self.logLabel, privacy: .public) control went to a late stream of this app")
    }

    /// Under the lock: this Tab has control again once its late stream is gone,
    /// also in the middle of its replay.
    private func retakesFromOwnStreamLocked(_ generation: Int) -> Bool {
        isCurrentLocked(generation) && listening == .none && role == .observer && !takingControl
    }

    /// Nobody controls the terminal any more. A Tab that lost control to a late
    /// stream of its own asks once for control, and so does one of a running
    /// Project that only watches because of a stream lost just before; whatever
    /// fails, it goes on watching.
    private func controlWasFreed(generation: Int) {
        lock.withLock {
            if lostToOwnStream, retakesFromOwnStreamLocked(generation) {
                lostToOwnStream = false
                retryTask?.cancel()
                retryTask = Task { [self] in
                    let outcome = await probeRole(wanted: .controller, restoring: false)
                    guard !Task.isCancelled, case .attachIfUncontrolled = outcome,
                          lock.withLock({ retakesFromOwnStreamLocked(generation) }) else { return }
                    await attach(role: .controller, ifUncontrolled: true)
                }
                return
            }
            guard onlyWatchesLocked(generation), let since = watchesOwnKeySince else { return }
            keepsRestoredControl = keepsRestoredControlLocked
            watchesOwnKeySince = nil
            guard isRecentLocked(since) || waitsThroughSilence else { return }
            retryTask?.cancel()
            retryTask = Task { [self] in
                let outcome = await probeRole(wanted: .controller, restoring: false)
                guard !Task.isCancelled else { return }
                let snapshot = lock.withLock { onlyWatchesLocked(generation) ? snapshotLocked() : nil }
                guard let snapshot else { return }
                if case .attachIfUncontrolled = outcome {
                    await attach(role: .controller, ifUncontrolled: true)
                } else {
                    onStateChange(snapshot)
                }
            }
        }
    }

    /// Whether the server takes `ifUncontrolled`. An older server ignores it
    /// and takes control, so a failed or odd answer reads as not offered.
    private func offersIfUncontrolled() async -> Bool {
        do throws(GatewayCallError) {
            guard case .info(let info) = try await channel.call(.info(server.target)) else { return false }
            return info.offers(ServerCapability.streamIfUncontrolled)
        } catch {
            return false
        }
    }

    /// Attaches, asking the server first while the Tab is being restored and
    /// before every automatic controller reconnect, so a reconnect never
    /// takes control from a client that took it meanwhile. A Project slot
    /// that found this Mac's own terminal attaches with `ifUncontrolled` the
    /// first time, when the server offers it. A Tab the user allowed for
    /// another program's terminal asks before its first attach too, and so
    /// does one that waited for its server. A Tab of a running Project asks
    /// every time, in either role, and a restored one that had control asks for
    /// it until somebody else is known to have it. Take Control and Observe
    /// Only never come through here.
    private func connect(role: TerminalRole) async {
        guard !Task.isCancelled else { return }
        let role = lock.withLock { listening == .none && keepsRestoredControlLocked ? .controller : role }
        let (isRestoring, firstSlotAttach, probesFirst) = lock.withLock { (restoring, (slotResolution == .reconnected || createUnanswered || foundUnseen) && !hasAttached, wasLive || isAgreedLocked || asksWhoControls) }
        guard isRestoring || isRunMember || (role == .controller && probesFirst) else {
            if role == .controller, firstSlotAttach, await offersIfUncontrolled() {
                guard !Task.isCancelled else { return }
                await attach(role: .controller, ifUncontrolled: true)
            } else {
                await attach(role: role)
            }
            return
        }
        let outcome = await probeRole(wanted: role, restoring: isRestoring)
        guard !Task.isCancelled else { return }
        switch outcome {
        case .attach(.controller) where lock.withLock({ listening != .none }):
            // Between the list and the attach another Mac could lose control
            // to a Tab that nobody looks at.
            lock.withLock { keepsSavedController = true }
            await attach(role: .observer)
        case .attach(let decided):
            if role == .controller, decided == .observer {
                // Only a restore keeps the saved role: on a reconnect someone
                // really took control while this Mac was away, and an agreed
                // Tab's first attach never had it.
                lock.withLock { if isRestoring, !wasLive { keepsSavedController = true } }
                if !isRestoring { logger.notice("\(self.logLabel, privacy: .public) reconnect probe: demoted to observer") }
            }
            await attach(role: decided)
        case .attachIfUncontrolled:
            await attach(role: .controller, ifUncontrolled: true)
        case .observeHeldHere:
            await attach(role: .observer)
        case .observeAgent:
            lock.withLock { keepsSavedController = false }
            await attach(role: .observer)
        case .gone:
            stop(.gone)
        case .exited(let code):
            await hearEndedOutput()
            guard !Task.isCancelled else { return }
            // One that ended before this Tab controlled it isn't this Tab's to forget.
            endedWhileAway(exitCode: code, savedRole: lock.withLock { mayForgetLocked } ? role : .observer)
        case .stop(let reason):
            stop(reason)
        case .retry:
            scheduleRetry(networkFailure: lock.withLock { probeNetworkFailure })
        }
    }

    private var mayForgetLocked: Bool { !isRunMember || hadControlLocked }

    /// The terminal ended while Batty was closed, or while the Tab was
    /// disconnected. The Tab stays on the ended sentence, and what it missed
    /// is read from the server. `generation` is the stream whose failure told
    /// of the end; nil when the list did.
    private func endedWhileAway(exitCode: Int32, savedRole: TerminalRole, generation: Int? = nil) {
        if listenFailed(.over, isOver: true, generation: generation) { return }
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard isCurrentLocked(generation) else { return nil }
            retryTask?.cancel()
            declinePendingLinkLocked()
            endProgramRequestsLocked()
            streamHandle?.close()
            streamHandle = nil
            replayDone = false
            dropHeldLocked()
            restoring = false
            if listening == .on {
                // Its last output is drawn now, so a first showing has nothing to ask.
                adoptListenedModesLocked()
                listening = .none
                begun = true
            }
            if takingControl {
                takingControl = false
                role = .observer
            }
            connection = .ended(exitCode: exitCode)
            endedSavedRole = savedRole
            // Replaces the task that found the end, which does nothing more.
            startReadingEndedOutputLocked(savedRole: savedRole)
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) ended while away code=\(exitCode, privacy: .public)")
        onStateChange(snapshot)
    }

    /// Of a Tab that nobody has looked at, whose terminal ended while Batty was
    /// closed: finds what rang before the end. Nothing is drawn; the first
    /// showing reads the output again for that.
    private func hearEndedOutput() async {
        guard let (id, reportedTo) = lock.withLock({ () -> (String, UInt64)? in
            guard listening == .opening, let terminalID, let position = listener.alertsReportedTo else { return nil }
            return (terminalID, position)
        }) else { return }
        guard case .success(.terminalStatuses(let answers)) = await answer(to: .terminalStatuses(server.target, ids: [id])),
              let end = answers.first(where: { $0.id == id })?.record?.outputOffset, end > reportedTo,
              !Task.isCancelled, case .output(let output, let end?) = await readEndedOutput() else { return }
        let count = UInt64(output.bytes.count)
        lock.withLock {
            guard !closed, !Task.isCancelled, listening == .opening, end >= count else { return }
            listener.startStream()
            listener.startReplay(at: ReplayPosition(start: end - count, end: end, truncated: false, droppedBytes: 0))
            listener.replay(output.bytes)
            _ = listener.endReplay()
        }
    }

    private func startReadingEndedOutputLocked(savedRole: TerminalRole) {
        readsEndedOutput = true
        readsEndedOutputAgain = false
        endedOutputWasRefused = false
        let generation = generation
        retryTask = Task { [self] in
            await loadEndedOutput(savedRole: savedRole, generation: generation)
            lock.withLock { endAnsweredTryLocked() }
        }
    }

    /// The network or the helper came back: reads an output that couldn't be
    /// loaded again, once per event. An event during a read counts once that
    /// read has failed.
    private func readEndedOutputAgain() {
        let starts = lock.withLock { () -> Bool in
            guard awaitsEndedOutputLocked(generation), let savedRole = endedSavedRole else { return false }
            if readsEndedOutput {
                readsEndedOutputAgain = true
                return false
            }
            guard endedOutput == .unavailable else { return false }
            startReadingEndedOutputLocked(savedRole: savedRole)
            return true
        }
        guard starts else { return }
        logger.notice("\(self.logLabel, privacy: .public) reading the ended output again")
    }

    private enum EndedRead {
        /// `end` is the output offset just past the last byte; nil when the
        /// server doesn't say.
        case output(GatewayRawOutput, end: UInt64?)
        /// The output came, but not where it ends; asking again may tell.
        case outputWithoutEnd(GatewayRawOutput)
        case failed
        case refused(RemoteEndedOutput)
    }

    /// Belfry refuses to attach to an ended terminal, but still reads out the
    /// end of its output until it is forgotten or evicted.
    private func loadEndedOutput(savedRole: TerminalRole, generation: Int) async {
        var tries = Self.endedOutputRetries[...]
        while true {
            let read = await readEndedOutput()
            guard !Task.isCancelled else { return }
            switch read {
            case .output(let output, let end):
                drawEndedOutput(output, end: end, savedRole: savedRole, generation: generation)
                return
            case .outputWithoutEnd(let output) where tries.isEmpty:
                drawEndedOutput(output, end: nil, savedRole: savedRole, generation: generation)
                return
            case .refused(let reason):
                lock.withLock { endedOutputWasRefused = true }
                reportEndedOutput(reason, generation: generation)
                return
            case .outputWithoutEnd, .failed:
                break
            }
            guard let wait = tries.popFirst() else {
                reportEndedOutput(.unavailable, generation: generation)
                return
            }
            await clock.sleep(for: wait)
            guard !Task.isCancelled else { return }
        }
    }

    private func readEndedOutput() async -> EndedRead {
        guard case .connected(let ack) = await channel.awaitConnected() else { return .failed }
        guard ack.readsRawOutput, let id = lock.withLock({ terminalID }) else { return .refused(.unavailable) }
        async let statusReply = answer(to: .terminalStatuses(server.target, ids: [id]))
        async let outputReply = answer(to: .rawOutput(server.target, id: id, bytes: TerminalOutputRequest.maxBytes))
        let (status, output) = await (statusReply, outputReply)
        switch output {
        case .failure(let error):
            return switch RemoteStopReason.classify(.failed(error)) {
            case .stop(.gone): .refused(.gone)
            case .stop: .refused(.unavailable)
            case .retry, .observe, .reconnectNow: .failed
            }
        case .success(.rawOutput(let raw)):
            switch status {
            case .success(.terminalStatuses(let answers)):
                let answer = answers.first { $0.id == id }
                if let last = answer?.record?.lastOutputAt ?? answer?.record?.endedAt { lock.withLock { lastOutputAt = last } }
                // A record written before the end has an older offset.
                return .output(raw, end: answer?.state == .exited ? answer?.record?.outputOffset : nil)
            case .success:
                return .output(raw, end: nil)
            case .failure(let error):
                if case .stop = RemoteStopReason.classify(.failed(error)) { return .output(raw, end: nil) }
                return .outputWithoutEnd(raw)
            }
        case .success:
            return .refused(.unavailable)
        }
    }

    private func answer(to call: GatewayCall) async -> Result<GatewayReply, GatewayCallError> {
        do throws(GatewayCallError) {
            return .success(try await channel.call(call))
        } catch {
            return .failure(error)
        }
    }

    /// `answer`, shared with the other Tabs of running Projects that ask this
    /// server now.
    private func answerForRun(to question: RemoteAnswerShare.Question) async -> Result<GatewayReply, GatewayCallError> {
        guard isRunMember, let controls else { return await answer(to: question.call(to: server.target)) }
        return await controls.answers.answer(to: question, on: server.target, through: channel)
    }

    /// Under the lock: the Tab still shows the end of the terminal whose
    /// output was asked for at `generation`.
    private func awaitsEndedOutputLocked(_ generation: Int) -> Bool {
        guard isCurrentLocked(generation), !forgotten, case .ended = connection else { return false }
        return true
    }

    private func reportEndedOutput(_ outcome: RemoteEndedOutput, generation: Int) {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard awaitsEndedOutputLocked(generation) else { return nil }
            endedOutput = outcome
            readsEndedOutput = false
            missedAlertsWaitLocked()
            if outcome == .unavailable, readsEndedOutputAgain, let endedSavedRole {
                startReadingEndedOutputLocked(savedRole: endedSavedRole)
            }
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) ended output: \(String(describing: outcome), privacy: .public)")
        onStateChange(snapshot)
    }

    /// Joins an ended terminal's output to the screen as a reconnect's reply
    /// is, except that a reply which can't be placed goes below the old screen
    /// instead of replacing it: nothing more will come from the server.
    private func drawEndedOutput(_ output: GatewayRawOutput, end: UInt64?, savedRole: TerminalRole, generation: Int) {
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        let drawn = lock.withLock { () -> (Reply, ReplayJoin, RemoteEndedOutput, any RemoteSurfaceSink)? in
            guard awaitsEndedOutputLocked(generation), let sink else { return nil }
            let count = UInt64(output.bytes.count)
            let position = end.flatMap { end in
                end >= count ? ReplayPosition(start: end - count, end: end, truncated: false, droppedBytes: 0) : nil
            }
            // A cut screen can't be joined, and a new surface has none.
            let keepsScreen = hasDrawn && !needsCleanReplay
            let since = keepsScreen ? outputOffset : nil
            var join = Self.join(since: since, sentSavedOffset: since != nil, position: position, received: output.bytes.count)
            if join == .rebuild, keepsScreen { join = .gap }
            let missed = if let seen = outputOffset, let start = position?.start { start > seen } else { hasDrawn && output.truncated }
            var reply = replyLocked(output.bytes, join: join, position: position, since: since, sentSavedOffset: since != nil)
            if join == .gap, output.bytes.isEmpty { reply.data = Data() }
            listener.startStream()
            if let position { listener.startReplay(at: position) }
            listener.replay(output.bytes)
            hearDrawnLocked(listener.endReplay(), ringsOnSurface: reply.unseenFrom != nil)
            tellMissedAlertsLocked()
            hasAttached = true
            hasDrawn = true
            if join == .rebuild {
                liveBytesUnattached = 0
                needsCleanReplay = false
            }
            outputOffset = position?.end
            tracker = reply.modes
            savedModes = nil
            return (reply, join, missed ? .partial : .complete, sink)
        }
        guard let (reply, join, outcome, sink) = drawn else { return }
        if join == .rebuild { sink.discardPendingOutput() }
        deliverReplay(reply.data, unseenFrom: reply.unseenFrom, to: sink)
        logger.notice("\(self.logLabel, privacy: .public) ended output drawn (\(String(describing: join), privacy: .public))")
        lock.withLock {
            guard awaitsEndedOutputLocked(generation) else { return }
            exitedAsController = savedRole == .controller
        }
        reportEndedOutput(outcome, generation: generation)
    }

    private func attach(role: TerminalRole, ifUncontrolled: Bool = false) async {
        let status = await awaitHelper()
        let connected = if case .connected = status { true } else { false }
        if case .connected(let ack) = status {
            lock.withLock {
                if case .ready(let key) = ack.key { myKeyHash = key.pin }
                helperPassesModes = ack.takesRunCalls
                helperConfirmsSends = ack.confirmsSends
            }
        }
        open(role: role, ifUncontrolled: ifUncontrolled, connected: connected)
    }

    /// Starts an attach at once, as if the helper were connected, so a test
    /// can open the next stream inside an event's generation window.
    func attachNowForTesting(role: TerminalRole) {
        open(role: role, ifUncontrolled: false, connected: true)
    }

    private func open(role: TerminalRole, ifUncontrolled: Bool, connected: Bool) {
        let opened = lock.withLock { () -> (Int, String, UInt64?)? in
            // A cancelled attach was replaced while it waited for the helper.
            guard !closed, !Task.isCancelled, let terminalID else { return nil }
            abandonShowingLocked()
            drawnAhead = 0
            declinePendingLinkLocked()
            endProgramRequestsLocked()
            generation += 1
            isSilent = false
            unansweredSince = clock.uptime
            if isRunMember, listening != .none, !wasLive, self.role == .controller, role == .observer { asksAgainWhenShown = true }
            self.role = role
            wasDemoted = false
            lostToOwnStream = false
            noteOpeningLocked(role, connected: connected)
            lastIfUncontrolled = ifUncontrolled
            dropInputWaitLocked()
            streamRefusedInput = false
            settleTypedInputLocked()
            if needsCleanReplay { outputOffset = nil }
            // A first attach asks from 0, so the next one has an offset to give.
            streamSince = sinceDisabled ? nil : (outputOffset ?? 0)
            streamSentSavedOffset = !sinceDisabled && outputOffset != nil
            if listening != .none {
                streamSince = sinceDisabled ? nil : listener.since
                streamSentSavedOffset = false
            }
            listener.startStream()
            streamPosition = nil
            streamDroppedBytes = nil
            streamOffset = nil
            streamRefusal = nil
            heardFolder = false
            heardDescription = false
            if role == .controller {
                // Controlling the terminal: nothing is observed any more.
                observedSlot = nil
                startOwnError = nil
            }
            replayDone = false
            pendingReplay = Data()
            dropHeldLocked()
            bytesSinceWait = 0
            streamHandle?.close()
            streamHandle = nil
            return (generation, terminalID, streamSince)
        }
        guard let (current, terminalID, since) = opened else { return }
        guard connected else {
            handle(.ended(.failed(.gatewayUnavailable(reason: "The Remote Terminals helper isn't connected.")), terminal: nil), generation: current)
            return
        }
        logger.notice("\(self.logLabel, privacy: .public) opening as \(role.rawValue, privacy: .public)\(ifUncontrolled ? " (ifUncontrolled)" : "", privacy: .public)")
        let early = EarlyStreamEvents { [weak self] event in
            self?.handle(event, generation: current)
        }
        let newHandle = channel.openRemoteStream(target: server.target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, advertisement: role == .controller ? Self.advertisement(acceptsProgramRequests: acceptsProgramRequests) : nil) { event in
            early.receive(event)
        }
        let stale = lock.withLock { () -> Bool in
            guard !closed, generation == current else { return true }
            streamHandle = newHandle
            return false
        }
        if stale { newHandle.close() }
        early.release()
        newHandle.bridgeHasIt()
    }

    /// Sends at once and never again: when a stream drops, an unanswered part
    /// may still have arrived. Batty only says so (`lostInput`), unless the
    /// server tells that all of it did, and keeps the next Return back when a
    /// line may have lost its beginning.
    func handleWrite(_ data: Data) {
        let typed = RemoteInputKind.isTyped(data)
        // Keeps another thread's write out of a split one.
        writeLock.lock()
        defer { writeLock.unlock() }
        var rest = data[...]
        var stream: Int?
        var warning: RemoteTerminalSnapshot?
        repeat {
            let chunk = Data(rest.prefix(Self.inputChunk))
            let sending = lock.withLock { () -> ((any RemoteStreamHandle), StreamFrame)? in
                guard !closed, replayDone, role == .controller, case .live = connection, let handle = streamHandle,
                      stream == nil || stream == generation else {
                    if typed, expectsControlLocked() {
                        inputLoss = .certain
                        typedLines.dropped(Data(rest))
                    }
                    return nil
                }
                if stream == nil, holdsBackLocked(data) {
                    lostInput = RemoteLostInput(sequence: (lostInput?.sequence ?? 0) + 1)
                    lostInput?.keptReturn = true
                    warning = snapshotLocked()
                    return nil
                }
                stream = generation
                guard typed else { return (handle, .input(chunk)) }
                let seq = max(nextInputSeq, UInt64(max(0, clock.now.timeIntervalSince1970 * 1_000_000)))
                nextInputSeq = seq + 1
                lastTypedSeq = seq
                typedLines.sent(chunk, seq: seq)
                return (handle, .sequencedInput(seq: seq, chunk))
            }
            guard let (handle, frame) = sending else {
                if let warning {
                    logger.notice("\(self.logLabel, privacy: .public) Return kept back")
                    onStateChange(warning)
                }
                return
            }
            handle.send(frame)
            rest = rest.dropFirst(Self.inputChunk)
        } while !rest.isEmpty
    }

    /// Under the lock: this Tab is, or is about to be, the controller of a
    /// terminal it isn't stopped on, so typing was meant to arrive.
    private func expectsControlLocked() -> Bool {
        guard !closed, role == .controller else { return false }
        switch connection {
        case .connecting, .live, .reconnecting, .unreachable: return true
        case .stopped, .ended: return false
        }
    }

    /// Under the lock: nothing typed so far is waited for any more, except
    /// what the next stream may still say about it.
    private func settleTypedInputLocked() {
        highestAck = max(highestAck, lastTypedSeq)
        if case .unanswered = inputLoss { return }
        typedLines.settle()
    }

    /// While a live Tab waits to hear how far typing got before its stream dropped.
    private struct InputWait {
        /// The last number sent on that stream.
        var last: UInt64
        /// `lineGuard` as it is if something was lost.
        var lineGuard: LostLineGuard
        var timer: Task<Void, Never>
    }

    /// Under the lock, once live: says that typing may be missing, now or once
    /// the server has had the chance to tell that all of it arrived.
    private func concludeLostInputLocked(generation: Int) {
        guard inputLoss != .none else { return }
        if role == .controller, case .unanswered(let last) = inputLoss, helperPassesModes, channel.offers(ServerCapability.streamInputProgress, pin: server.pin) {
            var ifLost = lineGuard
            if typedLines.mayBeMidLine { ifLost.arm(at: clock.uptime) }
            typedLines.pasteWasClosed()
            let clock = clock
            inputWait = InputWait(last: last, lineGuard: ifLost, timer: Task { [weak self] in
                await clock.sleep(for: Self.inputProgressLimit)
                guard !Task.isCancelled else { return }
                self?.endInputWait(generation: generation)
            })
            return
        }
        inputLoss = .none
        lostInput = RemoteLostInput(sequence: (lostInput?.sequence ?? 0) + 1)
        if typedLines.mayBeMidLine { lineGuard.arm(at: clock.uptime) }
        typedLines.reported()
    }

    private func endInputWait(_ progress: InputProgress? = nil, generation: Int) {
        let ended = lock.withLock { () -> (Bool, RemoteTerminalSnapshot?)? in
            guard isCurrentLocked(generation), inputWait != nil else { return nil }
            let isMissing = endInputWaitLocked(progress)
            return (isMissing, isMissing ? snapshotLocked() : nil)
        }
        guard let (isMissing, snapshot) = ended else { return }
        logger.notice("\(self.logLabel, privacy: .public) typing before the drop: \(isMissing ? "may be missing" : "all arrived", privacy: .public)")
        if let snapshot { onStateChange(snapshot) }
    }

    /// Under the lock: true when something may be missing. Only the very number
    /// that this Tab sent last proves that all of it arrived: a higher one is
    /// another stream's, and says nothing about these.
    private func endInputWaitLocked(_ progress: InputProgress? = nil) -> Bool {
        guard let wait = inputWait else { return false }
        let hasArrived = inputLoss == .unanswered(last: wait.last) && progress?.accepted == wait.last
        dropInputWaitLocked()
        inputLoss = .none
        if hasArrived {
            typedLines.answered(wait.last)
            return false
        }
        lineGuard = wait.lineGuard
        typedLines.settle(upTo: wait.last)
        lostInput = RemoteLostInput(sequence: (lostInput?.sequence ?? 0) + 1)
        return true
    }

    /// Under the lock, for a new stream or none: `inputLoss` stays.
    private func dropInputWaitLocked() {
        inputWait?.timer.cancel()
        inputWait = nil
    }

    /// Under the lock. A Return typed before the server has told how far typing
    /// got doesn't wait for it: the line may have lost its beginning.
    private func holdsBackLocked(_ data: Data) -> Bool {
        let holds = lineGuard.holdsBack(data, at: clock.uptime)
        guard inputWait?.lineGuard.holdsBack(data, at: clock.uptime) == true else { return holds }
        return endInputWaitLocked()
    }

    func handleResize(_ viewport: InMemoryTerminalViewport) {
        handleResize(TerminalGrid(columns: viewport.columns, rows: viewport.rows, pixelWidth: UInt16(clamping: viewport.widthPixels), pixelHeight: UInt16(clamping: viewport.heightPixels)))
    }

    func handleResize(_ grid: TerminalGrid) {
        let (handle, needsBegin, release) = lock.withLock { () -> ((any RemoteStreamHandle)?, Bool, Bool) in
            guard !closed else { return (nil, false, false) }
            viewport = grid
            // A Tab that listens gets its size once it is drawn.
            let live = listening == .none && replayDone && role == .controller && { if case .live = connection { true } else { false } }()
            return (live ? streamHandle : nil, requested && !begun, heldReplay != nil && Self.sameCells(grid, self.grid))
        }
        handle?.send(.resize(grid))
        if needsBegin { begin() }
        if release { releaseHeldReplay() }
    }

    /// The observer's surface won't come closer to the grid than it is (a
    /// fit that can't match exactly): draws a held replay anyway.
    func observerLayoutSettled() {
        releaseHeldReplay()
    }

    /// The size that the Tab's surface last had; nil when it was never shown.
    var lastViewport: TerminalGrid? { lock.withLock { viewport } }

    /// Whether `viewport` has `grid`'s columns and rows.
    static func sameCells(_ viewport: TerminalGrid?, _ grid: TerminalGrid?) -> Bool {
        guard let viewport, let grid else { return false }
        return viewport.columns == grid.columns && viewport.rows == grid.rows
    }

    private func deliverReplay(_ replay: Data, unseenFrom: Int?, to sink: any RemoteSurfaceSink) {
        guard !replay.isEmpty else { return }
        if let unseenFrom {
            logger.notice("\(self.logLabel, privacy: .public) replay has \(replay.count - unseenFrom, privacy: .public) unseen bytes")
            sink.receiveReplay(replay, unseenFrom: unseenFrom)
        } else {
            sink.receiveReplay(replay)
        }
    }

    /// How a stream's replay goes onto what the surface shows.
    enum ReplayJoin: Equatable {
        /// The reply holds everything after what was drawn: drops its first
        /// `skip` bytes, drawn already, and appends the rest.
        case append(skip: Int)
        /// Output after what was drawn is gone from the server.
        case gap
        /// Where the reply fits isn't known: a reset, then all of it.
        case rebuild
    }

    /// Only a `since` taken from this Tab's own offset, on a stream that
    /// reports its position, can be joined. `received` is how many bytes
    /// came: an end before `since` means a different count.
    static func join(since: UInt64?, sentSavedOffset: Bool, position: ReplayPosition?, received: Int) -> ReplayJoin {
        guard sentSavedOffset, let since, let position else { return .rebuild }
        let (end, overflow) = position.start.addingReportingOverflow(UInt64(received))
        guard !overflow, end >= since else { return .rebuild }
        if position.start > since { return .gap }
        guard !position.truncated else { return .rebuild }
        return .append(skip: Int(since - position.start))
    }

    /// Ends whatever sequence and drawing state the lost output cut off, and
    /// moves the visible lines into the scrollback. Changes no mode that
    /// affects input: CAN, end synchronized output, full-screen origin,
    /// margins on all four sides, plain text, ASCII charset, then ED 22,
    /// which scrolls all lines away and clears the screen. It needs no row
    /// count, and none would be right: libghostty tells a new grid up to
    /// 25 ms before its terminal has it.
    ///
    /// `CSI 1 s` sets the left margin to the first column and the right one
    /// to the last while left and right margins (`?69`) are on, and leaves
    /// them on for the program. While they are off it does nothing; `CSI s`
    /// would replace the program's saved cursor then.
    static let gapPrefix = Data("\u{18}\u{1B}[?2026l\u{1B}[?6l\u{1B}[r\u{1B}[1s\u{1B}[0m\u{1B}(B\u{0F}\u{1B}[22J\u{1B}[H".utf8)

    /// Under the lock: what the server says about the modes at `position`.
    private func serverModesLocked(_ position: ReplayPosition?) -> RemoteServerModes? {
        guard let position, position.truncated else { return nil }
        // Belfry names the program only of a terminal that it started itself,
        // and has done so for a shorter time (0222) than it follows modes (0192).
        let fromStart = terminalID.map { channel.namesProgram(terminalID: $0, pin: server.pin) } ?? false
        return RemoteServerModes(position, fromStart: fromStart, tellsSilence: helperPassesModes && channel.offers(ServerCapability.streamModes, pin: server.pin))
    }

    /// Follows a replay's `body`, which starts at `start`, and returns what
    /// to draw, for a server that says nothing about modes. A gap keeps the
    /// modes the surface has. A new or reset surface gets the ones known from
    /// before, unless the body ends before they were read; else it starts with
    /// none.
    private static func trackReplay(_ tracker: inout OutputModeTracker?, saved: SavedTerminalModes?, body: Data, start: UInt64, gap: Bool) -> Data {
        if gap {
            tracker?.skip(to: start)
            tracker?.feed(body)
            return body
        }
        if var known = saved.map({ OutputModeTracker($0) }) ?? tracker, known.position <= start + UInt64(body.count) {
            let restored = known.restore(over: body, from: start)
            tracker = known
            return restored
        }
        var fresh = OutputModeTracker()
        fresh.skip(to: start)
        fresh.feed(body)
        tracker = fresh
        return body
    }

    /// Where, in a replay of `prefix` reset bytes followed by `received`
    /// stream bytes less the `skipped` ones at their front, the output this
    /// Tab never drew begins; nil when all of it was drawn or which part was
    /// can't be told. Only a `since` taken from this Tab's own offset, on a
    /// stream that reports its position, separates the two: a buffer that
    /// wrapped past it (`since <= start`) is all unseen.
    static func unseenStart(since: UInt64?, sentSavedOffset: Bool, positionKnown: Bool, start: UInt64?, received: Int, skipped: Int, prefix: Int) -> Int? {
        guard sentSavedOffset, positionKnown, let since, let start else { return nil }
        let relative = since > start ? Int(clamping: since - start) : 0
        let index = prefix + max(0, relative - skipped)
        return index < prefix + received - skipped ? index : nil
    }

    /// A stream's reply as it goes to the surface.
    private struct Reply {
        var data: Data
        /// Where in `data` the output this Tab never drew begins.
        var unseenFrom: Int?
        /// The modes once `data` is drawn.
        var modes: OutputModeTracker?
        /// Bytes left out at the front, the rest of a string's payload.
        var skipped: Int
        /// `data` begins with the modes that the server named.
        var usesServerModes = false
    }

    /// A replay without its finished clipboard sequences, and `unseenFrom`
    /// moved with the bytes behind them; nil when nothing unseen is left.
    static func withoutClipboard(_ replay: Data, unseenFrom: Int?) -> (data: Data, unseenFrom: Int?) {
        guard let unseenFrom else { return (ReplayBoundary.withoutClipboard(replay), nil) }
        let (data, offset) = ReplayBoundary.withoutClipboard(replay, marking: unseenFrom)
        return (data, offset < data.count ? offset : nil)
    }

    /// Under the lock: turns the server's `received` bytes into what the
    /// surface gets for `join`. Where that may have been drawn before, its
    /// clipboard sequences are left out. That comes last: offsets and modes
    /// count the server's bytes.
    private func replyLocked(_ received: Data, join: ReplayJoin, position: ReplayPosition?, since: UInt64?, sentSavedOffset: Bool) -> Reply {
        var modes = tracker
        switch join {
        case .append(let skip):
            // Not trimmed at a string's end: the surface's parser is
            // still inside whatever sequence the drop cut.
            let replay = Data(received.dropFirst(skip))
            modes?.feed(replay)
            return Reply(data: replay, unseenFrom: 0, modes: modes, skipped: 0)
        case .gap, .rebuild:
            var usesServerModes = false
            var replay = if join == .gap { Self.gapPrefix } else { hasAttached ? Self.reset : Data() }
            var prefix = replay.count
            // A server that cut its buffer at any byte (Belfry before
            // 642e03a) can start inside a string payload, which would
            // print as text. Only the string rule: a server that already
            // starts at a line or sequence loses nothing to it.
            // `streamOffset` counted every byte sent, so it stays exact.
            let skipped = (position?.start ?? 0) > 0 ? ReplayBoundary.dropCount(received, newlineFallback: false) : 0
            let body = Data(received.dropFirst(skipped))
            let known = savedModes.map { OutputModeTracker($0) } ?? tracker
            if let position, var told = serverModesLocked(position)?.tracker(at: position.start, end: position.end, known: known) {
                if join == .gap { replay = told.opening(after: known, clearing: Self.gapPrefix) } else { replay.append(told.opening) }
                prefix = replay.count
                told.skip(to: position.start + UInt64(skipped))
                told.feed(body)
                modes = told
                usesServerModes = true
                replay.append(body)
            } else if let start = position?.start {
                replay.append(Self.trackReplay(&modes, saved: savedModes, body: body, start: start + UInt64(skipped), gap: join == .gap))
            } else {
                modes = nil
                replay.append(body)
            }
            let unseenFrom = Self.unseenStart(
                since: since, sentSavedOffset: sentSavedOffset, positionKnown: position != nil, start: position?.start,
                received: received.count, skipped: skipped, prefix: prefix)
            // All of it is new: a copy in it runs, as its bells ring.
            if join == .gap, unseenFrom != nil {
                return Reply(data: replay, unseenFrom: unseenFrom, modes: modes, skipped: skipped, usesServerModes: usesServerModes)
            }
            let quiet = Self.withoutClipboard(replay, unseenFrom: unseenFrom)
            return Reply(data: quiet.data, unseenFrom: quiet.unseenFrom, modes: modes, skipped: skipped, usesServerModes: usesServerModes)
        }
    }

    /// Under the lock: forgets a held replay, for a new stream, a stop or a close.
    private func dropHeldLocked() {
        abandonShowingLocked()
        heldReplay = nil
        heldUnseenFrom = nil
        heldJoin = .rebuild
        heldTracker = nil
        heldOutput = []
        heldBytes = 0
        heldOffset = nil
        releasingHeld = false
        heldFallback?.cancel()
        heldFallback = nil
    }

    /// Feeds a held replay, then the output held behind it in order, then
    /// whatever arrived while it was feeding. Output that arrives meanwhile
    /// queues, so nothing overtakes the replay.
    private func releaseHeldReplay() {
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        let taken = lock.withLock { () -> (Data, Int?, ReplayJoin, [Data], Int, any RemoteSurfaceSink)? in
            guard !closed, let replay = heldReplay, !releasingHeld, heldGeneration == generation, let sink else { return nil }
            heldReplay = nil
            let unseenFrom = heldUnseenFrom
            heldUnseenFrom = nil
            let join = heldJoin
            heldJoin = .rebuild
            releasingHeld = true
            hasDrawn = true
            let output = heldOutput
            heldOutput = []
            heldBytes = 0
            outputOffset = heldOffset
            tracker = heldTracker
            heldTracker = nil
            savedModes = nil
            for chunk in output { tracker?.feed(chunk) }
            heldOffset = nil
            heldFallback?.cancel()
            heldFallback = nil
            return (replay, unseenFrom, join, output, generation, sink)
        }
        guard let (replay, unseenFrom, join, output, releasing, sink) = taken else { return }
        logger.notice("\(self.logLabel, privacy: .public) observer replay released")
        if join == .rebuild { sink.discardPendingOutput() }
        deliverReplay(replay, unseenFrom: unseenFrom, to: sink)
        var batch = output
        while true {
            for chunk in batch { sink.receive(chunk) }
            let more = lock.withLock { () -> [Data]? in
                guard releasingHeld, generation == releasing, !heldOutput.isEmpty else {
                    if generation == releasing { releasingHeld = false }
                    return nil
                }
                let next = heldOutput
                if streamPosition != nil { outputOffset? += UInt64(heldBytes) }
                for chunk in next { tracker?.feed(chunk) }
                heldOutput = []
                heldBytes = 0
                return next
            }
            guard let more else { return }
            batch = more
        }
    }

    private enum HeldOutput { case deliver, queued, releaseAndWait }

    /// Under the lock: releases the replay held at `generation`'s
    /// `replayEnd` after `heldReplayFallback`, whatever the surface's grid.
    private func scheduleHeldFallbackLocked(generation: Int) {
        heldFallback?.cancel()
        let clock = clock
        heldFallback = Task { [weak self] in
            await clock.sleep(for: Self.heldReplayFallback)
            guard !Task.isCancelled, let self else { return }
            guard lock.withLock({ heldGeneration == generation && heldReplay != nil }) else { return }
            logger.notice("\(self.logLabel, privacy: .public) observer replay released by the fallback")
            releaseHeldReplay()
        }
    }

    /// Under the lock: output that must wait behind a held replay.
    private func holdsOutputLocked() -> Bool {
        heldReplay != nil || releasingHeld
    }

    private func handle(_ event: GatewayStreamEvent, generation eventGeneration: Int) {
        let gated = lock.withLock { () -> ((any RemoteSurfaceSink), (@Sendable () -> Void)?)? in
            guard isCurrentLocked(eventGeneration), let sink else { return nil }
            if case .frame(let frame) = event {
                unansweredSince = nil
                noteFrameLocked(frame)
            }
            return (sink, afterEventGate)
        }
        guard let (sink, afterGate) = gated else { return }
        afterGate?()
        switch event {
        case .frame(let frame):
            handle(frame, sink: sink, generation: eventGeneration)
        case .silence(let silent):
            silenceChanged(silent, generation: eventGeneration)
        case .ended(let reason, let terminal):
            ended(reason, terminal: terminal, generation: eventGeneration)
        }
    }

    /// Only what the Tab says changes: the stream stays, and typing goes on into it. When the
    /// server goes on, all of it arrives.
    private func silenceChanged(_ silent: Bool, generation: Int) {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard isCurrentLocked(generation), case .live = connection, isSilent != silent else { return nil }
            isSilent = silent
            if silent {
                waitsThroughSilence = watchesOwnKeySince.map { isRecentLocked($0, limit: Self.lostStreamLimit + Self.silenceNoticeLimit) } ?? false
            } else if waitsThroughSilence {
                waitsThroughSilence = false
                if watchesOwnKeySince != nil { watchesOwnKeySince = RemoteSentCreate.Moment(clock) }
            }
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) \(silent ? "server silent" : "server answers again", privacy: .public)")
        onStateChange(snapshot)
    }

    /// The server tells how far typing got before any of these, or not at all.
    private static func isPastInputProgress(_ frame: StreamFrame) -> Bool {
        switch frame {
        case .replayPosition, .replay, .replayEnd, .geometry, .status, .metadata, .inputProgress: false
        default: true
        }
    }

    /// Every lock block rechecks the generation: an attach can start between
    /// the gate in `handle(_:generation:)` and here, and a stale frame must
    /// not touch the new stream's state.
    private func handle(_ frame: StreamFrame, sink: any RemoteSurfaceSink, generation: Int) {
        if Self.isPastInputProgress(frame) { endInputWait(generation: generation) }
        switch frame {
        case .replayPosition(let position):
            // Counting on from such an offset would overflow.
            guard position.start <= position.end, position.end <= UInt64(Int64.max) else {
                logger.error("\(self.logLabel, privacy: .public) a replay position that can't be; ignored")
                return
            }
            lock.withLock {
                guard isCurrentLocked(generation) else { return }
                streamPosition = position
                streamOffset = position.start
                listener.startReplay(at: position, serverModes: serverModesLocked(position))
                guard listening == .none else { return }
                // Only an offset this Tab saw can be missed; a first attach's 0 can't.
                if streamSentSavedOffset, let since = streamSince {
                    streamDroppedBytes = position.truncated ? position.droppedBytes : (position.start > since ? position.start - since : nil)
                }
            }
        case .replay(let data):
            lock.withLock {
                guard isCurrentLocked(generation) else { return }
                listener.replay(data)
                guard listening == .none else { return }
                pendingReplay.append(data)
                if streamPosition != nil { streamOffset? += UInt64(data.count) }
            }
        case .replayEnd:
            if listenReplayEnded(generation: generation) { return }
            deliveryLock.lock()
            defer { deliveryLock.unlock() }
            let ready = lock.withLock { () -> (Data?, Int?, ReplayJoin, (TerminalGrid, any RemoteStreamHandle)?, RemoteTerminalSnapshot, Int, Bool)? in
                guard isCurrentLocked(generation) else { return nil }
                let join = Self.join(since: streamSince, sentSavedOffset: streamSentSavedOffset, position: streamPosition, received: pendingReplay.count)
                let reply = replyLocked(pendingReplay, join: join, position: streamPosition, since: streamSince, sentSavedOffset: streamSentSavedOffset)
                let (replay, unseenFrom, modes, skipped) = (reply.data, reply.unseenFrom, reply.modes, reply.skipped)
                hearDrawnLocked(listener.endReplay(), ringsOnSurface: unseenFrom != nil)
                tellMissedAlertsLocked()
                pendingReplay = Data()
                // The surface must have the controller's grid first; a
                // controller's own grid is the surface's.
                let holds = role == .observer && !Self.sameCells(viewport, grid)
                if holds {
                    heldReplay = replay
                    heldUnseenFrom = unseenFrom
                    heldJoin = join
                    heldTracker = modes
                    heldOutput = []
                    heldGeneration = generation
                }
                hasAttached = true
                wasLive = true
                foundOver = false
                replayDone = true
                if join == .rebuild {
                    liveBytesUnattached = 0
                    needsCleanReplay = false
                }
                restoring = false
                failures = 0
                attachRefusal = nil
                afterNetworkBack = false
                reconnectedNowSinceLive = false
                sinceRefusals = 0
                // A server that sent no position: the offset can't be followed.
                let replayOffset = streamPosition != nil ? streamOffset : nil
                if holds {
                    // The replay isn't drawn yet: the surface still shows
                    // what this Tab saw before the stream opened.
                    heldOffset = replayOffset
                    scheduleHeldFallbackLocked(generation: generation)
                } else {
                    outputOffset = replayOffset
                    hasDrawn = true
                    tracker = modes
                    savedModes = nil
                }
                if let dropped = streamDroppedBytes {
                    missedOutput = RemoteMissedOutput(sequence: (missedOutput?.sequence ?? 0) + 1, droppedBytes: dropped)
                    streamDroppedBytes = nil
                }
                concludeLostInputLocked(generation: generation)
                connection = .live(role)
                if takingControl, role == .controller { takeControlError = nil }
                takingControl = false
                if role == .observer { lookUpControlLocked(generation: generation) } else { lookUpInputNotTypedLocked(generation: generation) }
                let resize = role == .controller ? viewport.flatMap { grid in streamHandle.map { (grid, $0) } } : nil
                return (holds ? nil : replay, unseenFrom, join, resize, snapshotLocked(), skipped, reply.usesServerModes)
            }
            guard let (replay, unseenFrom, join, resize, snapshot, skipped, usesServerModes) = ready else { return }
            if usesServerModes { logger.notice("\(self.logLabel, privacy: .public) modes from the server before the replay") }
            if skipped > 0 {
                logger.notice("\(self.logLabel, privacy: .public) replay started inside a string payload; skipped \(skipped, privacy: .public) bytes")
            }
            if let replay {
                // Output still queued counts as drawn, so only a rebuild may drop it.
                if join == .rebuild { sink.discardPendingOutput() }
                deliverReplay(replay, unseenFrom: unseenFrom, to: sink)
            } else {
                logger.notice("\(self.logLabel, privacy: .public) observer replay held for the grid")
            }
            if let (grid, handle) = resize { handle.send(.resize(grid)) }
            logger.notice("\(self.logLabel, privacy: .public) live as \(self.lock.withLock { self.role }.rawValue, privacy: .public) (\(String(describing: join), privacy: .public))")
            onStateChange(snapshot)
        case .output(var data):
            enum Listened { case heard, waits, tooMuch(showing: Int) }
            let listened = lock.withLock { () -> Listened? in
                guard isCurrentLocked(generation), listening != .none else { return nil }
                if let id = showing?.id { return showing?.wait(data) == true ? .waits : .tooMuch(showing: id) }
                alerts.add(listener.output(data))
                return .heard
            }
            switch listened {
            case .heard, .waits:
                return
            case .tooMuch(let id):
                drawOnNewStream(showing: id, "too much output meanwhile")
                return
            case nil:
                break
            }
            var shouldWait = false
            let held = lock.withLock { () -> HeldOutput? in
                guard isCurrentLocked(generation) else { return nil }
                if drawnAhead > 0 {
                    let drawn = min(drawnAhead, UInt64(data.count))
                    drawnAhead -= drawn
                    data = Data(data.dropFirst(Int(drawn)))
                    if data.isEmpty { return nil }
                }
                hearDrawnLocked(listener.output(data))
                guard holdsOutputLocked() else {
                    // Counted before it is handed over: an attach that starts
                    // in between must not ask for these bytes again. The next
                    // stream's events come after this one, so they stay in order.
                    if streamPosition != nil { outputOffset? += UInt64(data.count) }
                    tracker?.feed(data)
                    if !surfaceHasAttached {
                        liveBytesUnattached += data.count
                        if liveBytesUnattached > Self.detachedOutputCap { needsCleanReplay = true }
                    }
                    bytesSinceWait += data.count
                    if bytesSinceWait >= Self.backpressureChunk {
                        bytesSinceWait = 0
                        shouldWait = true
                    }
                    return .deliver
                }
                heldOutput.append(data)
                heldBytes += data.count
                // Behind a release, the loop counts it once taken: a new
                // stream can still drop it first.
                if streamPosition != nil, heldReplay != nil { heldOffset? += UInt64(data.count) }
                return heldReplay != nil && heldBytes >= Self.heldOutputLimit ? .releaseAndWait : .queued
            }
            switch held {
            case .deliver: break
            case .releaseAndWait:
                logger.notice("\(self.logLabel, privacy: .public) held output reached its limit")
                releaseHeldReplay()
                lock.withLock { bytesSinceWait = 0 }
                sink.waitForPendingOutput()
                return
            case .queued, nil: return
            }
            sink.receive(data)
            if shouldWait { sink.waitForPendingOutput() }
        case .geometry(let grid):
            update(generation: generation) { $0.grid = grid }
            if lock.withLock({ heldReplay != nil && Self.sameCells(viewport, grid) }) { releaseHeldReplay() }
        case .metadata(let change):
            update(generation: generation) { bridge in
                var merged = bridge.metadata ?? TerminalMetadata()
                if let title = change.title { merged.title = title }
                if let directory = change.workingDirectory {
                    merged.workingDirectory = directory
                    bridge.heardFolder = !directory.isEmpty
                }
                if let labels = change.labels { merged.labels = labels }
                bridge.metadata = merged
                _ = bridge.noteInputNotTypedLocked(change.inputNotTyped)
                if let descriptionChange = change.descriptionChange {
                    bridge.heardDescription = true
                    switch descriptionChange {
                    case .set(let text): bridge.serverDescription = .some(text)
                    case .cleared: bridge.serverDescription = .some(nil)
                    }
                    _ = bridge.mergeDescriptionLocked(descriptionChange)
                }
            }
        case .status(let report):
            update(generation: generation) { $0.status = report }
        case .role(let newRole):
            logger.notice("\(self.logLabel, privacy: .public) role is now \(newRole.rawValue, privacy: .public)")
            update(generation: generation) { bridge in
                // A Tab that yielded to another Tab here is already an observer.
                if bridge.role == .controller, newRole == .observer {
                    bridge.pendingDemotion = true
                    bridge.wasDemoted = true
                }
                if newRole == .observer {
                    bridge.settleTypedInputLocked()
                    bridge.ownControl = .none
                }
                if newRole != .controller { bridge.loseProgramRequestsLocked() }
                bridge.role = newRole
                if bridge.replayDone { bridge.connection = .live(newRole) }
                if newRole == .observer { bridge.lookUpControlLocked(generation: generation) }
            }
            if newRole == .controller { releaseHeldReplay() }
        case .exited(let code, let runtimeMilliseconds):
            logger.notice("\(self.logLabel, privacy: .public) exited code=\(code, privacy: .public)")
            if let listenedAs = lock.withLock({ isCurrentLocked(generation) && listening != .none ? role : nil }) {
                endedWhileAway(exitCode: code, savedRole: listenedAs, generation: generation)
                return
            }
            let exited = lock.withLock { () -> (Bool, RemoteTerminalSnapshot)? in
                guard isCurrentLocked(generation) else { return nil }
                exitedAsController = role == .controller
                settleTypedInputLocked()
                endProgramRequestsLocked()
                connection = .ended(exitCode: code)
                if exitedAsController {
                    overWasShown = true
                    ownExitWasSeen = onScreen || endAsked
                }
                return (exitedAsController, snapshotLocked())
            }
            guard let (asController, snapshot) = exited else { return }
            onStateChange(snapshot)
            // An observer keeps its Tab on the final screen; the controller's closes.
            if asController {
                sink.finish(exitCode: UInt32(bitPattern: code), runtimeMilliseconds: runtimeMilliseconds)
            }
        case .error(let text):
            logger.notice("\(self.logLabel, privacy: .public) server error: \(text, privacy: .private)")
            // How Belfry names a numbered frame that it refused.
            if text.hasSuffix(")"), text.contains("(seq ") {
                lock.withLock { if isCurrentLocked(generation) { streamRefusedInput = true } }
            }
        case .inputAck(let seq):
            lock.withLock {
                guard isCurrentLocked(generation) else { return }
                highestAck = max(highestAck, seq)
                typedLines.answered(seq)
            }
        case .input, .resize, .sequencedInput, .closeInput, .clientReply:
            break
        case .control(let control):
            // Belfry 0194. An older server sends none; an observer then knows
            // only what it looked up when it connected.
            if control.isControlled {
                noteLateOwnStream(control, generation: generation)
                holderChanged(control, generation: generation)
                controlWasTaken(generation: generation)
            } else {
                holderChanged(control, generation: generation)
                controlWasFreed(generation: generation)
            }
        case .inputProgress(let progress):
            // Belfry 0192. Nothing is ever sent again for it (`handleWrite`).
            endInputWait(progress, generation: generation)
        case .clientRequest(let request):
            receive(request, generation: generation)
        case .refusal(let refusal):
            // Changes nothing on its own; the `ended` that follows reads its reason.
            lock.withLock {
                guard isCurrentLocked(generation) else { return }
                streamRefusal = refusal
            }
        }
    }

    /// A client request (Belfry 0168): answered here when it can't be
    /// handled, else handed to `onLinkRequest`, which answers through
    /// `answerLinkRequest`. One request waits at a time.
    private func receive(_ request: ClientRequest, generation: Int) {
        if acceptsProgramRequests, request.token == ChannelLimits.token {
            receiveProgramRequest(request, generation: generation)
            return
        }
        enum Decision { case ignore, reply(any RemoteStreamHandle, ClientRequestAnswer), handle(RemoteLinkRequest) }
        let decision = lock.withLock { () -> Decision in
            guard isCurrentLocked(generation), let handle = streamHandle else { return .ignore }
            guard request.token == RemoteLinkRequest.token else { return .reply(handle, .unsupported) }
            guard role == .controller, pendingLinkRequest == nil,
                  let url = request.url, OpenLink.isAllowed(url),
                  let link = RemoteLinkRequest(id: request.id, urlString: url)
            else { return .reply(handle, .declined) }
            pendingLinkRequest = (request.id, generation)
            return .handle(link)
        }
        switch decision {
        case .ignore:
            break
        case .reply(let handle, let answer):
            logger.notice("\(self.logLabel, privacy: .public) client request \(request.token, privacy: .public) answered \(answer.rawValue, privacy: .public)")
            handle.send(.clientReply(ClientRequestReply(id: request.id, answer: answer)))
        case .handle(let link):
            logger.notice("\(self.logLabel, privacy: .public) link request for \(OpenLink.logSummary(link.url.absoluteString), privacy: .public)")
            onLinkRequest(link)
        }
    }

    /// Answers the waiting link request `id` once; a stale id, or one from
    /// an earlier stream, sends nothing.
    func answerLinkRequest(_ id: String, _ answer: RemoteLinkAnswer) {
        let handle = lock.withLock { () -> (any RemoteStreamHandle)? in
            guard !closed, let pending = pendingLinkRequest, pending.id == id, pending.generation == generation else { return nil }
            pendingLinkRequest = nil
            return streamHandle
        }
        handle?.send(.clientReply(ClientRequestReply(id: id, answer: Self.belfryAnswer(answer))))
    }

    private static func belfryAnswer(_ answer: RemoteLinkAnswer) -> ClientRequestAnswer {
        switch answer {
        case .opened: .opened
        case .declined: .declined
        case .unsupported: .unsupported
        }
    }

    /// Under the lock, before the stream handle goes: declines a waiting
    /// link request on the stream it came on.
    private func declinePendingLinkLocked() {
        guard let pending = pendingLinkRequest else { return }
        pendingLinkRequest = nil
        guard pending.generation == generation else { return }
        streamHandle?.send(.clientReply(ClientRequestReply(id: pending.id, answer: .declined)))
    }

    /// One frame of a `batty/1` request (Belfry 0187): the request itself, Belfry's word to go on,
    /// or its withdrawal, which wins. A request that isn't taken is met with silence: Belfry then
    /// tells the program that nobody answered, which is true.
    private func receiveProgramRequest(_ request: ClientRequest, generation: Int) {
        if request.cancelled == true {
            lock.withLock {
                guard isCurrentLocked(generation), let key = programRequests.cancel(id: request.id) else { return }
                onProgramRequest(.cancelled(key: key))
            }
        } else if request.proceed == true {
            let ready = lock.withLock { controlsLiveStreamLocked(generation) ? programRequests.proceed(id: request.id) : nil }
            guard let ready else { return }
            let message = Result { () throws(ChannelRefusal) in try ChannelRequest.validate(Data(ready.body.utf8)) }
            if let limit = ready.answerBy { startProgramRequestTimer(ready.key, message, answerBy: limit) }
            onProgramRequest(.ready(RemoteProgramRequest(key: ready.key, message: message, isBrief: ready.answerBy == nil)))
        } else if let body = request.body {
            let handle = lock.withLock { () -> (any RemoteStreamHandle)? in
                guard controlsLiveStreamLocked(generation),
                      programRequests.add(id: request.id, body: body, wait: request.wait, uptime: clock.uptime)
                else { return nil }
                return streamHandle
            }
            guard let handle else {
                logger.debug("\(self.logLabel, privacy: .public) program request not taken")
                return
            }
            handle.send(.clientReply(ClientRequestReply(id: request.id, answer: .received)))
        }
    }

    /// Answers the request at `answerBy` if nothing else has. Runs off the main actor, which may be
    /// late with everything: the server gives up at its own time and tells the program that it may
    /// have been done.
    private func startProgramRequestTimer(_ key: UUID, _ message: Result<ValidatedChannelRequest, ChannelRefusal>, answerBy: Duration) {
        let (id, ignored): (UUID?, [String]) = switch message {
        case .success(let request): (request.id, request.ignored)
        case .failure(let refusal): (refusal.id, [])
        }
        let mac = Self.shownMacName()
        let clock = clock
        let timer = Task(priority: .userInitiated) { [weak self] in
            let left = answerBy - clock.uptime
            if left > .zero { await clock.sleepStrictly(for: left) }
            guard !Task.isCancelled else { return }
            self?.expireProgramRequest(key, id: id, ignored: ignored, mac: mac)
        }
        lock.withLock { programRequests.setTimer(timer, for: key) }
    }

    private func expireProgramRequest(_ key: UUID, id: UUID?, ignored: [String], mac: String?) {
        let taken = lock.withLock { () -> (any RemoteStreamHandle, RemoteProgramRequestInbox.Expired, Duration?)? in
            guard controlsLiveStreamLocked(nil), let handle = streamHandle else { return nil }
            let age = programRequests.age(of: key, uptime: clock.uptime)
            return programRequests.expire(key).map { (handle, $0, age) }
        }
        guard let (handle, expired, age) = taken else { return }
        let requestID: String
        var answer: ChannelAnswer
        switch expired {
        case .waiting(let id): requestID = id
            answer = ChannelAnswer(id: nil, status: .waiting, mac: mac)
        case .unclaimed(let id): requestID = id
            // Not even the setting was looked at, and a server set to Never isn't told this Mac's name.
            answer = ChannelAnswer(id: nil, status: .failed, message: "Batty was too busy to ask, so nothing was done; try again")
        }
        answer.id = id
        answer.ignored = ignored.isEmpty ? nil : ignored
        answer.app = Self.appName
        var body = try? answer.encoded()
        if body == nil {
            answer.ignored = nil
            body = try? answer.encoded()
        }
        logger.notice("\(self.logLabel, privacy: .public) program request answered \(answer.status.rawValue, privacy: .public) by the timer, \(Self.seconds(age), privacy: .public) s after received")
        handle.send(.clientReply(ClientRequestReply(id: requestID, answer: .done, body: body.map { String(decoding: $0, as: UTF8.self) })))
    }

    private static func seconds(_ duration: Duration?) -> String {
        duration.map { String(format: "%.1f", $0 / .seconds(1)) } ?? "?"
    }

    /// Under the lock: this Tab controls its terminal on stream `generation`, and the replay is done.
    private func controlsLiveStreamLocked(_ generation: Int?) -> Bool {
        isCurrentLocked(generation) && role == .controller && replayDone && connection == .live(.controller) && streamHandle != nil
    }

    /// True once, for a request that is ready and still on the current stream. Nothing may be
    /// done, looked up or shown for a request before this says yes.
    func claimProgramRequest(_ key: UUID) -> Bool {
        let (isClaimed, age) = lock.withLock {
            (controlsLiveStreamLocked(nil) && programRequests.claim(key), programRequests.age(of: key, uptime: clock.uptime))
        }
        if isClaimed {
            logger.notice("\(self.logLabel, privacy: .public) program request claimed \(Self.seconds(age), privacy: .public) s after received")
        }
        return isClaimed
    }

    /// Sends the one answer to a claimed request; nothing once its stream is gone, Belfry withdrew
    /// it or its time was up.
    func answerProgramRequest(_ key: UUID, _ body: Data) { sendProgramAnswer(key, body) }

    /// Whether the helper can say that an answer went out. An older one can't, and there a close
    /// right after an answer could drop it.
    var confirmsProgramAnswers: Bool { lock.withLock { helperConfirmsSends } }

    /// As `answerProgramRequest`, then says on the main actor whether the answer has gone to the server.
    /// Never true when nothing was sent.
    func answerProgramRequest(_ key: UUID, _ body: Data, sent: @escaping @MainActor (Bool) -> Void) {
        guard let handle = sendProgramAnswer(key, body) else {
            Task { @MainActor in sent(false) }
            return
        }
        Task { @MainActor in sent(await handle.flushed()) }
    }

    /// The stream it was sent on; nil when nothing was sent.
    @discardableResult
    private func sendProgramAnswer(_ key: UUID, _ body: Data) -> (any RemoteStreamHandle)? {
        let taken = lock.withLock { () -> (any RemoteStreamHandle, String, Duration?)? in
            let age = programRequests.age(of: key, uptime: clock.uptime)
            guard controlsLiveStreamLocked(nil), let handle = streamHandle, let id = programRequests.answer(key) else { return nil }
            return (handle, id, age)
        }
        guard let (handle, id, age) = taken else {
            logger.notice("\(self.logLabel, privacy: .public) program request had its answer already or was withdrawn; nothing sent")
            return nil
        }
        logger.notice("\(self.logLabel, privacy: .public) program request answered \(Self.seconds(age), privacy: .public) s after received")
        handle.send(.clientReply(ClientRequestReply(id: id, answer: .done, body: String(decoding: body, as: UTF8.self))))
        return handle
    }

    /// Under the lock, when the stream goes. Belfry answers the programs itself, so nothing is sent.
    private func endProgramRequestsLocked() {
        if programRequests.endStream() { onProgramRequest(.withdrawn) }
    }

    /// Under the lock, when control goes and the stream stays.
    private func loseProgramRequestsLocked() {
        if programRequests.loseControl() { onProgramRequest(.withdrawn) }
    }

    private func update(generation: Int, _ change: (RemoteTerminalBridge) -> Void) {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard isCurrentLocked(generation) else { return nil }
            change(self)
            // Told with the first `replayEnd`, or never.
            return listening == .opening ? nil : snapshotLocked()
        }
        if let snapshot { onStateChange(snapshot) }
    }

    private func ended(_ reason: GatewayStreamEnded.Reason, terminal: TerminalInfo?, generation: Int) {
        if case .ended = lock.withLock({ connection }) { return }
        lock.withLock {
            guard isCurrentLocked(generation) else { return }
            dropInputWaitLocked()
            if lastTypedSeq > highestAck { inputLoss.add(last: lastTypedSeq, isProvable: !streamRefusedInput) }
            settleTypedInputLocked()
            endProgramRequestsLocked()
            noteStreamDroppedLocked()
        }
        if isRunMember, reason != .controlled, reason != .gone { controls?.answers.connectionLost(pin: server.pin) }
        if case .refused(let text) = reason, retriedWithoutSince(text, generation: generation) { return }
        // The helper asks the server about a terminal it couldn't attach to.
        // One that ended is refused in every role, so nothing is tried again.
        if case .exited(let code)? = terminal?.state {
            // Take Control never got it: it isn't this Tab's to forget.
            let savedRole = lock.withLock { takingControl || !mayForgetLocked ? .observer : role }
            endedWhileAway(exitCode: code, savedRole: savedRole, generation: generation)
            return
        }
        let decision = RemoteStopReason.classify(reason)
        if lock.withLock({ isCurrentLocked(generation) && takingControl }), decision != .stop(.gone) {
            let error: RemoteStopReason? = switch (decision, reason) {
            case (.stop(let stopReason), _): stopReason
            case (.retry, .failed(let failure)), (.reconnectNow, .failed(let failure)): .unavailable(failure)
            default: nil
            }
            returnFromTakeControl(error: error, generation: generation)
            return
        }
        switch decision {
        case .stop(let stopReason):
            stop(stopReason, generation: generation)
        case .retry:
            if terminal != nil, listenFailed(.later, generation: generation) { return }
            // `terminal` is an answer from the server, so it can be reached.
            let networkFailure: GatewayCallError? = if terminal == nil, case .failed(let error) = reason { Self.networkFailure(error) } else { nil }
            let refusal: String? = if terminal != nil, case .failed(.transport(GatewayCallError.belfryStreamDomain, _, let text)) = reason, !text.isEmpty { text } else { nil }
            scheduleRetry(networkFailure: networkFailure, refusal: refusal, generation: generation)
        case .reconnectNow:
            if listenFailed(.unreachable, generation: generation) { return }
            if !reconnectNow(generation: generation) {
                scheduleRetry(networkFailure: nil, generation: generation)
            }
        case .observe:
            fallBackToObserver(generation: generation)
        }
    }

    /// A transport failure that a changed network can explain. A close code
    /// of Belfry's came from the server, so it was reached, and a helper that
    /// isn't connected is this Mac's own: neither is.
    static func isNetworkFailure(_ error: GatewayCallError) -> Bool {
        guard case .transport(let domain, _, _) = error else { return false }
        return domain != GatewayCallError.belfryStreamDomain
    }

    private static func networkFailure(_ error: GatewayCallError) -> GatewayCallError? {
        isNetworkFailure(error) ? error : nil
    }

    /// How to attach again after the server refused a stream's `since`.
    enum SinceRetry: Equatable {
        case fromZero, withoutSince
    }

    /// Belfry's `refusal` frame decides, when the server sent one: only an
    /// offset past the output or a server that can't count retries, and any
    /// other reason stops. A server older than Belfry 0087 sends no frame,
    /// so its `error` text decides.
    static func sinceRetry(refusal: StreamRefusal?, text: String) -> SinceRetry? {
        if let refusal {
            switch refusal.reason {
            case StreamRefusalReason.sincePastEnd: return .fromZero
            case StreamRefusalReason.offsetsUnsupported: return .withoutSince
            default: return nil
            }
        }
        guard refusesSince(text) else { return nil }
        return text.contains("past the terminal's output") ? .fromZero : .withoutSince
    }

    /// The server refused the stream's `since` (an offset past its output,
    /// say after a restart that lost the count, or a server that can't
    /// count): attaches again at once, from 0 the first time, then without
    /// `since`. The attach is the same one, so it is not probed again.
    private func retriedWithoutSince(_ text: String, generation: Int) -> Bool {
        let decided = lock.withLock { () -> (SinceRetry?, StreamRefusal?)? in
            guard isCurrentLocked(generation) else { return nil }
            return (Self.sinceRetry(refusal: streamRefusal, text: text), streamRefusal)
        }
        guard let (decision, refusal) = decided else { return false }
        guard let decision else {
            if let refusal {
                logger.notice("\(self.logLabel, privacy: .public) the server refused the attach (\(refusal.reason, privacy: .public)): \(refusal.message, privacy: .private)")
            }
            return false
        }
        let retry = lock.withLock { () -> (TerminalRole, Bool)? in
            guard isCurrentLocked(generation), streamSince != nil, sinceRefusals < 2 else { return nil }
            sinceRefusals += 1
            // The server counts from somewhere else.
            tracker = nil
            savedModes = nil
            listener.forgetPlace()
            if sinceRefusals == 1, decision == .fromZero {
                outputOffset = nil
            } else {
                sinceDisabled = true
            }
            streamHandle = nil
            replayDone = false
            dropHeldLocked()
            let (role, ifUncontrolled) = (role, lastIfUncontrolled)
            retryTask?.cancel()
            retryTask = Task { [self] in await attach(role: role, ifUncontrolled: ifUncontrolled) }
            return (role, ifUncontrolled)
        }
        guard retry != nil else { return false }
        logger.notice("\(self.logLabel, privacy: .public) the server refused the output offset; attaching again \(self.lock.withLock { self.sinceDisabled } ? "without it" : "from 0", privacy: .public)")
        return true
    }

    /// Belfry's refusals of a `since` (issue 0086), as its `error` frame says,
    /// for servers older than Belfry 0087, which send no `refusal` frame.
    static func refusesSince(_ text: String) -> Bool {
        text.contains("past the terminal's output") || text.contains("can't report output offsets") || text.hasPrefix("since must be")
    }

    /// A server restarting in place (1013): reconnects at once, once per
    /// live period, without counting a failure. False when one was already
    /// spent, so the caller backs off instead.
    private func reconnectNow(generation: Int) -> Bool {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard isCurrentLocked(generation), !reconnectedNowSinceLive else { return nil }
            reconnectedNowSinceLive = true
            attachRefusal = nil
            streamHandle = nil
            replayDone = false
            dropHeldLocked()
            connection = .reconnecting(attempt: failures + 1)
            retryTask?.cancel()
            retryTask = Task { [weak self] in
                guard let self else { return }
                await connect(role: lock.withLock { self.role })
            }
            return snapshotLocked()
        }
        guard let snapshot else { return false }
        logger.notice("\(self.logLabel, privacy: .public) reconnecting now (server restarting)")
        onStateChange(snapshot)
        return true
    }

    /// A conditional controller attach was refused (4002): another client
    /// controls the terminal. Not an error and not retried as controller;
    /// the Tab attaches as observer at once. Before the Tab was first live
    /// it stays saved as controller; after, someone really took control. An
    /// agreed Tab, or one of a running Project, that never had control is
    /// saved as the observer it is.
    private func fallBackToObserver(generation: Int?) {
        let fellBack = lock.withLock { () -> Bool in
            guard isCurrentLocked(generation) else { return false }
            if !wasLive, restoring || !(isAgreedLocked || isRunMember) { keepsSavedController = true }
            losesRestoredControlLocked()
            streamHandle = nil
            replayDone = false
            dropHeldLocked()
            retryTask?.cancel()
            retryTask = Task { [self] in await attach(role: .observer) }
            return true
        }
        guard fellBack else { return }
        logger.notice("\(self.logLabel, privacy: .public) controlled by another client; attaching as observer")
    }

    /// `generation` is the stream that ended; nil when no stream caused it.
    private func stop(_ reason: RemoteStopReason, generation: Int? = nil) {
        if listenFailed(Self.listenOutcome(reason), isOver: reason == .gone, generation: generation) { return }
        let stopped = lock.withLock { () -> (RemoteTerminalSnapshot, Bool)? in
            guard isCurrentLocked(generation) else { return nil }
            creating = false
            waitsOutRestart = false
            endCreateWaitLocked()
            retryTask?.cancel()
            retryTask = nil
            declinePendingLinkLocked()
            endProgramRequestsLocked()
            streamHandle?.close()
            streamHandle = nil
            replayDone = false
            dropHeldLocked()
            connection = .stopped(reason)
            switch reason {
            case .released, .displaced:
                ownControl = .none
                keepsRestoredControl = false
            default: break
            }
            return (snapshotLocked(), takeUnansweredReportLocked())
        }
        guard let (snapshot, unanswered) = stopped else { return }
        creates.leave(pin: server.pin, tabID: tabID)
        if unanswered { controls?.createStaysUnanswered(pin: server.pin) }
        logger.notice("\(self.logLabel, privacy: .public) stopped: \(String(describing: reason), privacy: .public)")
        onStateChange(snapshot)
    }

    /// Under the lock: parks the Tab as `.unreachable`, with no retry, when
    /// the Mac is offline, or the network just came back and this server
    /// still can't be reached on it, or network failures reached the
    /// backoff's cap. If that failure was the server's identity, the Tab says
    /// so, but only at the cap, and quietly goes on trying: a sign-in page on
    /// a new network fails the same way, and passing it changes no network.
    private func parksLocked(networkFailure: GatewayCallError?) -> Bool {
        let untrusted = networkOnline ? networkFailure.flatMap { $0.isIdentityFailure ? $0 : nil } : nil
        let parks = !networkOnline || (networkFailure != nil && ((afterNetworkBack && untrusted == nil) || failures >= Self.backoff.count))
        afterNetworkBack = false
        guard parks else { return false }
        endCreateWaitLocked()
        retryTask?.cancel()
        retryTask = nil
        connection = .unreachable
        trouble = untrusted.map { .untrusted($0) }
        if untrusted != nil {
            let clock = clock
            let delay = Self.backoff[Self.backoff.count - 1]
            retryTask = Task { [weak self] in
                await clock.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                guard await obtainTerminal() else { return }
                await connect(role: lock.withLock { self.role })
            }
        }
        return true
    }

    /// Reconnects after the backoff. The role is read when it fires; an
    /// automatic controller reconnect probes first (`connect(role:)`), so it
    /// never takes control back by itself from another client.
    private func scheduleRetry(networkFailure: GatewayCallError?, refusal: String? = nil, generation: Int? = nil) {
        if listenFailed(.unreachable, generation: generation) { return }
        let scheduled = lock.withLock { () -> (Duration, Int, TerminalRole, RemoteTerminalSnapshot)? in
            guard isCurrentLocked(generation) else { return nil }
            streamHandle = nil
            replayDone = false
            dropHeldLocked()
            failures += 1
            attachRefusal = nil
            if parksLocked(networkFailure: networkFailure) { return (.zero, failures, role, snapshotLocked()) }
            noteHelperOutageLocked()
            let delay = Self.backoff[min(failures, Self.backoff.count) - 1]
            let nextRole = role
            attachRefusal = refusal
            connection = .reconnecting(attempt: failures)
            retryTask?.cancel()
            let clock = clock
            retryTask = Task { [weak self] in
                await clock.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                // Read when it fires: Take Control in another Tab here may
                // have made this one an observer meanwhile.
                await connect(role: lock.withLock { self.role })
            }
            return (delay, failures, nextRole, snapshotLocked())
        }
        guard let (delay, attempt, nextRole, snapshot) = scheduled else { return }
        if case .unreachable = snapshot.connection {
            logger.notice("\(self.logLabel, privacy: .public) unreachable; \(Self.waitsFor, privacy: .public)")
            onStateChange(snapshot)
            controls?.tabWaitsForServer(pin: server.pin)
            return
        }
        logger.notice("\(self.logLabel, privacy: .public) dropped; reconnect \(attempt, privacy: .public) in \(delay.components.seconds, privacy: .public) s as \(nextRole.rawValue, privacy: .public)")
        onStateChange(snapshot)
    }

    /// Try Again: skips the wait, or restarts after a stop that a retry can
    /// fix. Does nothing while a create waits for its answer or its turn.
    func retryNow() {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            // A Tab stopped before it had its terminal looks or asks again.
            guard !closed, !creating, terminalID != nil || makesTerminal,
                  RemoteTabControl.canRetry(connection, createWait: createWait) else { return nil }
            askSerial += 1
            asksWhoControls = false
            retryTask?.cancel()
            switch connection {
            case .stopped, .unreachable: connection = .reconnecting(attempt: failures)
            default: break
            }
            retryTask = Task { [self] in
                guard await obtainTerminal() else { return }
                await connect(role: lock.withLock { self.role })
            }
            return snapshotLocked()
        }
        if let snapshot { onStateChange(snapshot) }
    }

    /// Start My Own: leaves the observed Project slot terminal running and
    /// creates this Mac's own in its place, with the slot's labels, attached
    /// as controller. `onCreated` gets the new terminal's id, or nil when
    /// nothing was started, or it isn't sure that nobody has used it. A failed
    /// create goes back to observing the other terminal and reports the error
    /// in the snapshot; the Tab never stops for it. The observed terminal is
    /// never ended or forgotten.
    func startOwn(_ slot: ProjectSlotRequest, onCreated: @escaping @Sendable (String?) -> Void) {
        let started = lock.withLock { () -> (snapshot: RemoteTerminalSnapshot, handle: (any RemoteStreamHandle)?, observedID: String, observed: ObservedSlot, generation: Int)? in
            guard !closed, let observed = observedSlot, let observedID = terminalID else { return nil }
            abandonShowingLocked()
            retryTask?.cancel()
            retryTask = nil
            declinePendingLinkLocked()
            endProgramRequestsLocked()
            let handle = streamHandle
            streamHandle = nil
            generation += 1
            terminalID = nil
            agreedTerminalID = nil
            grid = nil
            metadata = nil
            heardFolder = false
            heardDescription = false
            status = nil
            observedSlot = nil
            startOwnError = nil
            restoring = false
            keepsSavedController = false
            roleIsChosen = true
            // The new terminal counts its output from 0.
            listener = RemoteOutputListener()
            exitedAsController = false
            foundOver = false
            endedOutput = nil
            endedSavedRole = nil
            readsEndedOutput = false
            failures = 0
            outputOffset = nil
            tracker = nil
            savedModes = nil
            dropInputWaitLocked()
            inputLoss = .none
            typedLines = RemoteTypedLines()
            lineGuard = LostLineGuard()
            sinceRefusals = 0
            sinceDisabled = false
            wasLive = false
            replayDone = false
            dropHeldLocked()
            pendingReplay = Data()
            bytesSinceWait = 0
            role = .controller
            slotResolution = .created
            isNewTerminalUncertain = false
            createUnanswered = false
            foundUnseen = false
            asksWhoControls = false
            unansweredSince = nil
            connection = .connecting
            return (snapshotLocked(), handle, observedID, observed, generation)
        }
        guard let started else {
            onCreated(nil)
            return
        }
        started.handle?.close()
        logger.notice("\(self.logLabel, privacy: .public) start my own (was observing \(started.observedID, privacy: .public))")
        onStateChange(started.snapshot)
        let scheduled = lock.withLock { () -> Bool in
            guard !closed, generation == started.generation else { return false }
            retryTask = Task { [self] in
                // Only after one without an answer, which may have worked.
                switch await lostOwnTerminal(for: slot) {
                case .success(nil): break
                case .success(let lost?):
                    if await takeLostOwn(lost, slot: slot, generation: started.generation, onCreated: onCreated) { return }
                case .failure(let error):
                    onCreated(nil)
                    await returnToObserving(started.observedID, observed: started.observed, error: error, generation: started.generation)
                    return
                }
                let repeats = lock.withLock {
                    lostCreate.map { $0.isRemembered(at: .init(clock)) && $0.asksFor(workingDirectory: slot.workingDirectory, labels: slot.labels) } ?? false
                }
                switch await requestCreate(generation: started.generation, workingDirectory: slot.workingDirectory, command: nil, labels: slot.labels, tags: slot.tags, terminalDescription: slot.terminalDescription) {
                case .success((let terminal, _)):
                    // The answer may be the first one's, out of date by now.
                    if repeats, case .success(let lost?) = await lostOwnTerminal(for: slot),
                       await takeLostOwn(lost, slot: slot, generation: started.generation, onCreated: onCreated) { return }
                    let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
                        guard !closed, generation == started.generation else { return nil }
                        createSent = false
                        lostCreate = nil
                        asksWhoControls = repeats
                        if repeats {
                            slotResolution = .reconnected
                            isNewTerminalUncertain = true
                        }
                        terminalID = terminal.id
                        seedFromInfoLocked(terminal)
                        sendPendingDescriptionLocked()
                        home = RemoteHome.derive(requested: slot.workingDirectory, resolved: terminal.workingDirectory) ?? home
                        return snapshotLocked()
                    }
                    guard let snapshot else {
                        createAnsweredTooLate(terminal.id)
                        onCreated(nil)
                        return
                    }
                    controls?.createEnded(tabID: tabID, pin: server.pin, terminalID: terminal.id)
                    logger.notice("\(self.logLabel, privacy: .public) created")
                    onStateChange(snapshot)
                    onCreated(repeats ? nil : terminal.id)
                    guard !Task.isCancelled else { return }
                    await connect(role: .controller)
                case .failure(let error):
                    onCreated(nil)
                    await returnToObserving(started.observedID, observed: started.observed, error: error, generation: started.generation)
                }
            }
            return true
        }
        if !scheduled { onCreated(nil) }
    }

    private struct LostOwn {
        var info: TerminalInfo
        var untouched: Bool
    }

    /// The running terminal of an earlier Start My Own for the same slot that
    /// got no answer. Nil when there was none, or the server doesn't list one.
    private func lostOwnTerminal(for slot: ProjectSlotRequest) async -> Result<LostOwn?, GatewayCallError> {
        guard let lost = lock.withLock({ lostCreate }), lost.asksFor(workingDirectory: slot.workingDirectory, labels: slot.labels) else { return .success(nil) }
        guard case .connected(let ack) = await channel.awaitConnected(), case .ready(let key) = ack.key else {
            return .failure(.gatewayUnavailable(reason: "The Remote Terminals helper isn't connected."))
        }
        do throws(GatewayCallError) {
            guard case .terminals(let list) = try await channel.call(.terminals(server.target, labels: [RemoteSentCreate.label: lost.id])) else {
                return .failure(.other("The server answered a terminal list with something else."))
            }
            guard let info = lostTerminal(lost, in: list, ack) else { return .success(nil) }
            guard case .running = info.state else {
                // A repeat would only get this one again.
                lock.withLock { if lostCreate?.id == lost.id { lostCreate = nil } }
                return .success(nil)
            }
            return .success(LostOwn(info: info, untouched: Self.isUntouched(info, myKeyHash: key.pin, myClient: clientName)))
        } catch {
            return .failure(error)
        }
    }

    /// Start My Own gets the terminal that an earlier one started. Its command
    /// is typed there only if nobody can have used it. False when the Tab
    /// closed or shows something else.
    private func takeLostOwn(_ lost: LostOwn, slot: ProjectSlotRequest, generation expected: Int, onCreated: @escaping @Sendable (String?) -> Void) async -> Bool {
        let id = lost.info.id
        let commit = { (isNew: Bool) -> RemoteTerminalSnapshot? in
            self.lock.withLock { () -> RemoteTerminalSnapshot? in
                guard !self.closed, self.generation == expected else { return nil }
                self.createSent = false
                self.lostCreate = nil
                self.asksWhoControls = true
                self.terminalID = id
                self.slotResolution = isNew ? .created : .reconnected
                self.isNewTerminalUncertain = !isNew
                self.seedFromInfoLocked(lost.info)
                self.sendPendingDescriptionLocked()
                return self.snapshotLocked()
            }
        }
        var isNew = false
        let snapshot = if let controls {
            controls.decidingFound(pin: server.pin, terminalID: id, labels: slot.labels, folder: slot.workingDirectory, tabID: tabID, for: self) { heldHere, othersMade, _, _ in
                isNew = lost.untouched && !heldHere && !othersMade
                return commit(isNew)
            }
        } else {
            commit(false)
        }
        guard let snapshot else { return false }
        logger.notice("\(self.logLabel, privacy: .public) found the terminal of its unanswered create")
        onStateChange(snapshot)
        onCreated(isNew ? id : nil)
        guard !Task.isCancelled else { return true }
        await connect(role: .controller)
        return true
    }

    /// A failed Start My Own: observes the other terminal again, the error
    /// showing in the status line.
    private func returnToObserving(_ observedID: String, observed: ObservedSlot, error: GatewayCallError, generation expected: Int) async {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed, generation == expected else { return nil }
            terminalID = observedID
            role = .observer
            slotResolution = .observing
            observedSlot = observed
            startOwnError = error
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) start my own failed: \(String(describing: error), privacy: .public); observing again")
        onStateChange(snapshot)
        await attach(role: .observer)
    }

    /// Take Control: another Tab here holding control yields it at once,
    /// then the Tab reopens as controller, which makes Belfry demote any
    /// other controller. Never conditional: it is the user's explicit take.
    func takeControl() {
        let target = lock.withLock { () -> String? in
            guard !closed, case .live(.observer) = connection else { return nil }
            return terminalID
        }
        guard let target else { return }
        // Outside the bridge's lock: the registry locks itself, then holders.
        controls?.yield(pin: server.pin, terminalID: target, to: self)
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed, case .live(.observer) = connection, terminalID == target else { return nil }
            takingControl = true
            pendingDemotion = false
            takeControlError = nil
            keepsSavedController = false
            roleIsChosen = true
            retryTask?.cancel()
            retryTask = Task { [self] in await attach(role: .controller) }
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) take control")
        onStateChange(snapshot)
    }

    /// Observe Only: closing the controller stream gives control up; nobody
    /// is demoted, and the Tab keeps watching.
    func observeOnly() {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed, case .live(.controller) = connection, terminalID != nil else { return nil }
            takingControl = false
            pendingDemotion = false
            takeControlError = nil
            keepsSavedController = false
            roleIsChosen = true
            retryTask?.cancel()
            retryTask = Task { [self] in await attach(role: .observer) }
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) observe only")
        onStateChange(snapshot)
    }

    /// A Take Control whose stream ended before its replay: observes again
    /// at once with the reason, and is never retried as controller.
    private func returnFromTakeControl(error: RemoteStopReason?, generation: Int) {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard isCurrentLocked(generation), takingControl else { return nil }
            takingControl = false
            takeControlError = error
            role = .observer
            keepsSavedController = false
            streamHandle = nil
            replayDone = false
            dropHeldLocked()
            retryTask?.cancel()
            retryTask = Task { [self] in await attach(role: .observer) }
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) take control failed: \(String(describing: error), privacy: .public); observing again")
        onStateChange(snapshot)
    }

    /// The server says who controls the terminal now, or that nobody does. The
    /// client that takes control isn't told, so only an observer needs this.
    private func holderChanged(_ frame: TerminalControl, generation: Int) {
        let changed = lock.withLock { () -> (RemoteAttachRole.Control, RemoteTerminalSnapshot?)? in
            guard isCurrentLocked(generation), role == .observer, let terminalID else { return nil }
            controlFrames += 1
            var info = control ?? RemoteControlInfo(controllerName: nil, heldByThisMac: false, creatorIsMine: nil, creatorOnlyByOther: false)
            let holder = info.setHolder(frame, terminalID: terminalID, myKeyHash: myKeyHash, myClient: clientName)
            let reports = pendingDemotion && holder != .free
            if reports { reportDemotionLocked(info) }
            guard control != info || reports else { return (holder, nil) }
            control = info
            return (holder, snapshotLocked())
        }
        guard let (holder, snapshot) = changed else { return }
        logger.notice("\(self.logLabel, privacy: .public) the server says who has control: \(String(describing: holder), privacy: .public)")
        if let snapshot { onStateChange(snapshot) }
    }

    /// Under the lock: once for each demotion.
    private func reportDemotionLocked(_ holder: RemoteControlInfo?) {
        pendingDemotion = false
        demotion = RemoteDemotion(sequence: (demotion?.sequence ?? 0) + 1, controllerName: holder?.heldByOtherProgram == true ? String(localized: "Another program on this Mac") : holder?.controllerName)
    }

    /// Under the lock: an answer from the server. `askedAt` is `controlFrames`
    /// when it was asked; a frame since then knows better who has control.
    private func takeControlInfoLocked(_ found: RemoteControlInfo, askedAt frames: Int) {
        control = if frames != controlFrames, let control { found.withHolder(of: control) } else { found }
    }

    /// Under the lock: asks the server who controls the terminal, for the
    /// status line, and who made it, for the Take Control rule. A failure keeps
    /// the last known value.
    /// A pending demotion is reported once it answers, named or not.
    private func lookUpControlLocked(generation expected: Int) {
        controlLookup?.cancel()
        let framesBefore = controlFrames
        let channel = channel
        let target = server.target
        let wanted = terminalID
        let (agreed, toControl, isRunMember) = (isAgreedLocked, isAgreedToControl, isRunMember)
        let clientName = clientName
        let answers = isRunMember ? controls?.answers : nil
        @Sendable func ask(_ question: RemoteAnswerShare.Question) async -> GatewayReply? {
            if let answers { return try? await answers.answer(to: question, on: target, through: channel).get() }
            return try? await channel.call(question.call(to: target))
        }
        controlLookup = Task { [weak self] in
            var found: RemoteControlInfo?
            var foundInfo: TerminalInfo?
            if case .connected(let ack) = await channel.awaitConnected() {
                let myKeyHash: String? = if case .ready(let key) = ack.key { key.pin } else { nil }
                if case .terminals(let list)? = await ask(.terminals), let info = list.first(where: { $0.id == wanted }) {
                    foundInfo = info
                    if !isRunMember {
                        found = RemoteControlInfo.of(info, myKeyHash: myKeyHash, myClient: clientName, agreed: agreed, toControl: toControl)
                    } else if case .device(let device)? = await ask(.device) {
                        let rule = RunMemberControl.of(info, device: device, myClient: clientName, hadControl: false, ownStreamMayRemain: false)
                        found = RemoteControlInfo.of(info, myKeyHash: device.keyHash, myClient: clientName, runMember: rule)
                    }
                }
            }
            guard !Task.isCancelled, let self else { return }
            let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
                guard isCurrentLocked(expected), role == .observer else { return nil }
                var changed = false
                if let found {
                    let before = control
                    takeControlInfoLocked(found, askedAt: framesBefore)
                    changed = control != before
                }
                // What came on this stream may be newer than the list.
                if seedFromInfoLocked(foundInfo, folder: !heardFolder, description: !heardDescription) { changed = true }
                if pendingDemotion {
                    reportDemotionLocked(found)
                    changed = true
                }
                return changed ? snapshotLocked() : nil
            }
            if let snapshot { onStateChange(snapshot) }
        }
    }

    /// Under the lock, once live as controller: a server that gave up on the startup command between
    /// the list and the attach told nobody. Only for a terminal that started lately.
    private func lookUpInputNotTypedLocked(generation expected: Int) {
        guard isRunMember, startedLately, metadata?.inputNotTyped == nil else { return }
        controlLookup?.cancel()
        controlLookup = Task { [weak self] in
            guard case .success(.terminals(let list))? = await self?.answerForRun(to: .terminals), !Task.isCancelled, let self else { return }
            let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
                guard isCurrentLocked(expected), let info = list.first(where: { $0.id == terminalID }), !Self.wasTypedIn(info),
                      noteInputNotTypedLocked(info.inputNotTyped) else { return nil }
                return snapshotLocked()
            }
            if let snapshot { onStateChange(snapshot) }
        }
    }

    /// The surface attached. A Tab never shown while more live output than
    /// the detached cap arrived reattaches for a full replay, so it shows a
    /// clean screen rather than one missing the dropped bytes.
    func surfaceAttached() {
        let role = lock.withLock { () -> TerminalRole? in
            guard !surfaceHasAttached else {
                // An empty surface in place of the one that drew the screen.
                needsCleanReplay = true
                return nil
            }
            surfaceHasAttached = true
            liveBytesUnattached = 0
            guard needsCleanReplay else { return nil }
            // Not live: the next stream or an ended terminal's output finds it set.
            guard !closed, terminalID != nil, case .live = connection else { return nil }
            needsCleanReplay = false
            // From the start of what the server keeps, as a first attach
            // asks: a cut screen can't be joined.
            outputOffset = nil
            return role
        }
        guard let role else { return }
        logger.notice("\(self.logLabel, privacy: .public) output passed the detached cap before the surface attached; reattaching for a clean replay")
        reattach(role: role)
    }

    /// Reopens the stream in `role`.
    func reattach(role: TerminalRole) {
        lock.withLock {
            guard !closed, terminalID != nil else { return }
            keepsSavedController = false
            roleIsChosen = true
            retryTask?.cancel()
            retryTask = Task { [self] in await attach(role: role) }
        }
    }

    /// How many other clients are attached to the terminal, from one listing
    /// made now. Nil when the listing fails or doesn't name the terminal.
    func attachedClients() async -> Int? {
        let (wanted, role) = lock.withLock { (terminalID, role) }
        guard let wanted else { return nil }
        guard case .terminals(let list)? = try? await channel.call(.terminals(server.target, labels: [:])),
              let info = list.first(where: { $0.id == wanted }) else { return nil }
        return RemoteAttachedClients.others(observerCount: info.observerCount, controller: info.controller, thisTabRole: role)
    }

    /// Ends the terminal on the server; its `exited` then closes the Tab.
    /// `serverEnd` is set before this returns, so without one nothing was or
    /// will be sent. With `only`, nothing is sent when the Tab has another
    /// terminal by now.
    @discardableResult
    func endOnServer(only expected: String? = nil) -> Task<Result<Void, GatewayCallError>, Never> {
        // Its exit can arrive before the answer.
        let known = lock.withLock { () -> String? in
            guard let terminalID, expected == nil || terminalID == expected else { return nil }
            endAsked = true
            return terminalID
        }
        guard let terminalID = known else { return Task { .failure(.other("The terminal isn't known yet.")) } }
        logger.notice("\(self.logLabel, privacy: .public) terminate")
        let task = Task { () -> Result<Void, GatewayCallError> in
            do throws(GatewayCallError) {
                _ = try await channel.call(.terminate(server.target, id: terminalID))
                return .success(())
            } catch {
                if case .belfry(.http(404, _)) = error {} else { lock.withLock { endAsked = false } }
                return .failure(error)
            }
        }
        lock.withLock { serverEndTask = task }
        return task
    }

    /// Its terminal was ended here, but not in this Tab: in the Remote
    /// Terminals list or by `batty remote terminate`. `false` when that failed.
    func noteEndAsked(_ asked: Bool) { lock.withLock { endAsked = asked } }

    /// The server listed the terminal as ended when this Tab was made for it.
    func noteFoundOver() {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !foundOver, !closed else { return nil }
            foundOver = true
            return snapshotLocked()
        }
        if let snapshot { onStateChange(snapshot) }
    }

    /// Whether the user ended the terminal, which can take a moment to exit.
    var isEndAsked: Bool { lock.withLock { endAsked } }

    /// Whether closing this Tab also gives up its place in a running Project:
    /// its terminal is over, and the user closes the Tab, ended the terminal or
    /// saw it end. A Tab that closes by itself behind another one keeps the
    /// place, so the next Open says how it ended.
    var givesUpPlace: Bool {
        lock.withLock {
            switch connection {
            case .ended: ownExitWasSeen ?? true
            case .stopped(.gone): true
            default: endAsked || foundOver
            }
        }
    }

    /// Closing the Tab leaves an ended terminal's record on the server, since
    /// its place in a running Project stays.
    func keepRecordWhenClosed() { lock.withLock { keepsRecord = true } }

    /// The caller forgets the terminal in place of `close()`, which comes next, if this says that it
    /// would have.
    func handOverForget() -> Bool {
        lock.withLock {
            defer { keepsRecord = true }
            return forgetsWhenClosedLocked
        }
    }

    private var forgetsWhenClosedLocked: Bool {
        let isOthers = (isAgreedLocked || isRunMember) && control?.creatorIsMine != true
        return exitedAsController && !forgotten && !isOthers && !keepsRecord
    }

    /// Forget: removes an ended terminal's record from the server. A record
    /// already gone counts as forgotten. A refusal stays in the snapshot for
    /// the status line until the next Forget.
    func forgetOnServer() async -> Result<Void, GatewayCallError> {
        let started = lock.withLock { () -> (id: String, snapshot: RemoteTerminalSnapshot?)? in
            guard !closed, case .ended = connection, let terminalID else { return nil }
            guard forgetError != nil else { return (terminalID, nil) }
            forgetError = nil
            return (terminalID, snapshotLocked())
        }
        guard let started else { return .failure(.other("The terminal hasn't ended.")) }
        if let snapshot = started.snapshot { onStateChange(snapshot) }
        logger.notice("\(self.logLabel, privacy: .public) forget")
        let failure: GatewayCallError
        do throws(GatewayCallError) {
            _ = try await channel.call(.forget(server.target, id: started.id))
            lock.withLock { forgotten = true }
            return .success(())
        } catch {
            failure = error
        }
        if RemoteTerminalError(failure, operation: .forget, serverName: server.name).meansSuccess {
            lock.withLock { forgotten = true }
            return .success(())
        }
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed else { return nil }
            forgetError = failure
            return snapshotLocked()
        }
        logger.notice("\(self.logLabel, privacy: .public) forget failed: \(String(describing: failure), privacy: .public)")
        if let snapshot { onStateChange(snapshot) }
        return .failure(failure)
    }

    /// A rename of the Tab was committed: names the terminal on the server
    /// (nil clears it), when the server offers `terminals.description` and
    /// this Mac made the terminal. Before the terminal has an id the value
    /// waits for the create or the slot lookup. A failed update changes
    /// nothing, so the next commit tries again. Any thread.
    func commitDescription(_ title: String?) {
        let value = RemoteTerminalDescription.normalized(title)
        let skipped = lock.withLock { () -> String? in
            guard !closed else { return "closed" }
            guard terminalID != nil else {
                pendingDescription = .some(value)
                return nil
            }
            return scheduleDescriptionLocked(value)
        }
        if let skipped, skipped != "closed" {
            logger.info("\(self.logLabel, privacy: .public) description not sent: \(skipped, privacy: .public)")
        }
    }

    /// Under the lock, once the terminal has an id: sends a rename that
    /// waited for it.
    private func sendPendingDescriptionLocked() {
        guard let pending = pendingDescription else { return }
        pendingDescription = nil
        _ = scheduleDescriptionLocked(pending)
    }

    /// Under the lock: starts the update, chained after the one before so
    /// the server ends with the last commit. Returns why nothing was sent.
    private func scheduleDescriptionLocked(_ value: String?) -> String? {
        guard let id = terminalID else { return "no terminal" }
        // While updates are queued, the server ends with the last one queued,
        // not the last reply.
        if let known = queuedDescription ?? serverDescription, known == value { return "unchanged" }
        // The server refuses (409) a terminal another device made.
        if control?.creatorIsMine == false { return "not own" }
        let previous = descriptionTask
        descriptionSerial += 1
        let serial = descriptionSerial
        queuedDescription = .some(value)
        descriptionTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if !Task.isCancelled { _ = await sendDescription(value, id: id) }
            lock.withLock {
                if descriptionSerial == serial { queuedDescription = nil }
            }
        }
        return nil
    }

    /// Returns whether the server took the update.
    private func sendDescription(_ value: String?, id: String) async -> Bool {
        guard case .connected = await channel.awaitConnected(), !Task.isCancelled else { return false }
        let offered: Bool
        do throws(GatewayCallError) {
            if case .info(let info) = try await channel.call(.info(server.target)) {
                offered = info.offers(ServerCapability.terminalDescription)
            } else {
                offered = false
            }
        } catch {
            offered = false
        }
        guard offered else {
            logger.info("\(self.logLabel, privacy: .public) description not sent: server lacks terminals.description")
            return false
        }
        guard !Task.isCancelled else { return false }
        let reply: GatewayReply
        do throws(GatewayCallError) {
            reply = try await channel.call(.updateDescription(server.target, id: id, description: value))
        } catch {
            logger.notice("\(self.logLabel, privacy: .public) description update failed: \(Self.logSummary(error), privacy: .public)")
            return false
        }
        guard case .terminalDescription(let result) = reply else {
            logger.notice("\(self.logLabel, privacy: .public) description update: unexpected reply")
            return false
        }
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed, terminalID == id else { return nil }
            serverDescription = .some(result)
            heardDescription = true
            return mergeDescriptionLocked(result.map { .set($0) } ?? .cleared) ? snapshotLocked() : nil
        }
        logger.info("\(self.logLabel, privacy: .public) description \(result == nil ? "cleared" : "set", privacy: .public)")
        if let snapshot { onStateChange(snapshot) }
        return true
    }

    /// A call error for logs: its kind and status, never a server message.
    private static func logSummary(_ error: GatewayCallError) -> String {
        switch error {
        case .belfry(.http(let status, _)): "http \(status)"
        case .transport(let domain, let code, _): "transport \(domain) \(code)"
        default: String(String(describing: error).prefix { $0 != "(" })
        }
    }

    /// Detaches when the Tab closes. Forgets the record only when this Tab
    /// controlled the terminal, and saw it end or drew what it printed until
    /// then, unless Forget already did. The record of another program's
    /// terminal stays for that program to read, though this Tab controlled it.
    /// Idempotent. A create that was sent is still waited for, so its terminal
    /// isn't lost; nothing attaches to it.
    func close() {
        let channel = channel
        let target = server.target
        let taken = lock.withLock { () -> (handle: (any RemoteStreamHandle)?, forgets: Bool, unanswered: Bool)? in
            guard !closed else { return nil }
            closed = true
            alerts.close()
            endAnsweredTryLocked()
            if !createSent {
                retryTask?.cancel()
                retryTask = nil
            }
            controlLookup?.cancel()
            dropInputWaitLocked()
            descriptionTask?.cancel()
            dropHeldLocked()
            declinePendingLinkLocked()
            endProgramRequestsLocked()
            defer { streamHandle = nil }
            // Started under the lock, so `closeForget` is set before `close()` returns.
            if forgetsWhenClosedLocked, let id = terminalID {
                closeForgetTask = Task { _ = try? await channel.call(.forget(target, id: id)) }
            }
            return (streamHandle, closeForgetTask != nil, takeUnansweredReportLocked())
        }
        guard let taken else { return }
        creates.forget(pin: server.pin, tabID: tabID)
        // No other Tab looks for this one's terminal, so none has to wait for
        // the answer, which can take a minute.
        if projectSlot == nil { creates.endTurn(pin: server.pin, tabID: tabID) }
        if listensUnshown { controls?.listens.leave(pin: server.pin, tabID: tabID) }
        network?.unregister(self)
        if taken.unanswered { controls?.createStaysUnanswered(pin: server.pin) }
        taken.handle?.close()
        logger.notice("\(self.logLabel, privacy: .public) detached")
        if taken.forgets {
            logger.notice("\(self.logLabel, privacy: .public) forget")
        }
    }

    /// Quitting: the stream closes and nothing else is sent.
    func detach() {
        let handle = lock.withLock { () -> (any RemoteStreamHandle)? in
            closed = true
            alerts.close()
            quitting = true
            endAnsweredTryLocked()
            endProgramRequestsLocked()
            retryTask?.cancel()
            retryTask = nil
            dropInputWaitLocked()
            descriptionTask?.cancel()
            dropHeldLocked()
            defer { streamHandle = nil }
            return streamHandle
        }
        creates.forget(pin: server.pin, tabID: tabID)
        if listensUnshown { controls?.listens.leave(pin: server.pin, tabID: tabID) }
        network?.unregister(self)
        handle?.close()
    }

    var keepsRunningAfterQuit: Bool { true }

    // MARK: - Listening before the first showing

    /// Attaches as a restore does, without a size.
    func listen(_ done: @escaping @Sendable (RemoteListenOutcome) -> Void) {
        let starts = lock.withLock { () -> Bool in
            guard !closed, requested, !begun, listensUnshown, viewport == nil, listening == .none else { return false }
            listening = .opening
            listener = RemoteOutputListener(savedModes: savedModes, alertsReportedTo: listener.alertsReportedTo)
            listenDone = done
            startTryLocked()
            return true
        }
        if !starts { done(.over) }
    }

    /// True when the first attach was for listening. Then the Tab is as it was
    /// before, nothing is drawn, and the queue decides about another try.
    /// `isOver`: the terminal ended or is gone, which the Tab's icon says; `.over` is also said of one that runs and isn't this Mac's.
    private func listenFailed(_ outcome: RemoteListenOutcome, isOver: Bool = false, generation: Int?) -> Bool {
        let failed = lock.withLock { () -> ((@Sendable (RemoteListenOutcome) -> Void)?, RemoteTerminalSnapshot?)? in
            guard isCurrentLocked(generation), listening == .opening else { return nil }
            let done = listenDone
            listening = .none
            dropListeningStreamLocked()
            restoreSavedRoleLocked()
            if isOver { foundOver = true }
            if outcome == .over { tellMissedAlertsLocked() } else { missedAlertsWaitLocked() }
            return (done, isOver ? snapshotLocked() : nil)
        }
        guard let (done, snapshot) = failed else { return false }
        logger.notice("\(self.logLabel, privacy: .public) isn't listening: \(String(describing: outcome), privacy: .public)")
        if let snapshot { onStateChange(snapshot) }
        done?(outcome)
        return true
    }

    /// A listening stream's `replayEnd`. False when the Tab doesn't listen.
    private func listenReplayEnded(generation: Int) -> Bool {
        let live = lock.withLock { () -> (RemoteTerminalSnapshot, TerminalRole, (@Sendable (RemoteListenOutcome) -> Void)?)? in
            guard isCurrentLocked(generation), listening != .none else { return nil }
            alerts.add(listener.endReplay())
            tellMissedAlertsLocked()
            listening = .on
            wasLive = true
            foundOver = false
            replayDone = true
            restoring = false
            failures = 0
            attachRefusal = nil
            afterNetworkBack = false
            reconnectedNowSinceLive = false
            sinceRefusals = 0
            connection = .live(role)
            if takingControl, role == .controller { takeControlError = nil }
            takingControl = false
            if role == .observer { lookUpControlLocked(generation: generation) } else { lookUpInputNotTypedLocked(generation: generation) }
            defer { listenDone = nil }
            return (snapshotLocked(), role, listenDone)
        }
        guard let (snapshot, role, done) = live else { return false }
        logger.notice("\(self.logLabel, privacy: .public) live as \(role.rawValue, privacy: .public) (listening)")
        onStateChange(snapshot)
        done?(.live(role))
        return true
    }

    /// Under the lock, at the first showing: the Tab goes back to a restored one
    /// that hasn't connected, in the role it is saved with. False when there is
    /// nothing to connect.
    private func endListeningLocked() -> Bool {
        let was = listening
        if was == .on { adoptListenedModesLocked() }
        listening = .none
        let asksAgain = asksAgainWhenShown
        asksAgainWhenShown = false
        // What the listening found is asked anew.
        if asksAgain { watchesOwnKeySince = nil }
        switch was {
        case .none:
            return true
        case .opening:
            dropListeningStreamLocked()
            restoreSavedRoleLocked()
            return true
        case .on:
            // Start My Own is creating its terminal, and goes on by itself.
            guard terminalID != nil else { return false }
            // The user detached it, or another program took its place.
            switch connection {
            case .stopped(.released), .stopped(.displaced): return false
            default: break
            }
            dropListeningStreamLocked()
            if isRunMember {
                if asksAgain, !roleIsChosen { role = .controller }
                wasLive = false
            } else if !roleIsChosen {
                if keepsSavedController { role = .controller }
                keepsSavedController = false
                wasLive = false
                restoring = true
            }
            failures = 0
            connection = .connecting
            return true
        }
    }

    private func dropListeningStreamLocked() {
        listenDone = nil
        retryTask?.cancel()
        retryTask = nil
        controlLookup?.cancel()
        declinePendingLinkLocked()
        endProgramRequestsLocked()
        streamHandle?.close()
        streamHandle = nil
        noteStreamDroppedLocked()
        replayDone = false
        generation += 1
    }

    // MARK: - The first showing

    /// Under the lock: a Tab in control keeps its stream while it is shown. Nil
    /// when it has to draw everything on a new one: it only observes, isn't
    /// live, or its server doesn't say where the output is.
    private func startShowingLocked() -> Int? {
        guard listening == .on, connection == .live(.controller), role == .controller, streamHandle != nil, let next = listener.next, next == listener.offset
        else { return nil }
        showings += 1
        showing = RemoteShowing(id: showings, start: next)
        return showings
    }

    /// The second stream. As an observer it has no size and no requests, and
    /// changes nothing about who has control.
    private func openHistory(showing id: Int) {
        guard let terminalID = lock.withLock({ showing?.id == id ? terminalID : nil }) else { return }
        logger.notice("\(self.logLabel, privacy: .public) is shown; fetching its history")
        let history = channel.openRemoteStream(target: server.target, terminalID: terminalID, role: .observer, ifUncontrolled: false, since: 0, advertisement: nil) { [weak self] event in
            self?.handleHistory(event, showing: id)
        }
        let isOver = lock.withLock { () -> Bool in
            guard showing?.id == id else { return true }
            showing?.history = history
            return false
        }
        if isOver { history.close() }
        history.bridgeHasIt()
    }

    private func handleHistory(_ event: GatewayStreamEvent, showing id: Int) {
        switch event {
        case .frame(.replayPosition(let position)):
            lock.withLock { if showing?.id == id { showing?.startReplay(at: position) } }
        case .frame(.replay(let data)):
            lock.withLock { if showing?.id == id { showing?.addReplay(data) } }
        case .frame(.replayEnd):
            historyEnded(showing: id)
        case .frame(.exited), .ended:
            drawOnNewStream(showing: id, "no history")
        case .frame, .silence:
            // The Tab's own stream tells the rest.
            break
        }
    }

    /// The history is there: draws it, then what came after it, and the Tab is
    /// an ordinary live one on the stream it listened on.
    private func historyEnded(showing id: Int) {
        if drawHistory(showing: id) { lock.withLock { sink }?.waitForPendingOutput() }
    }

    /// True when it handed over so much that the parser has to be waited for,
    /// with no lock held.
    private func drawHistory(showing id: Int) -> Bool {
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        enum Step { case newStream, draw(generation: Int, waits: Bool), hold }
        let step = lock.withLock { () -> Step? in
            guard !closed, let showing, showing.id == id, sink != nil else { return nil }
            guard let join = showing.join() else { return .newStream }
            self.showing = nil
            showing.history?.close()
            // The modes as they were when the first byte began to wait.
            adoptListenedModesLocked()
            listening = .none
            let reply = replyLocked(join.replay, join: .rebuild, position: join.position, since: nil, sentSavedOffset: false)
            alerts.add(listener.output(join.unheard))
            hearDrawnLocked(listener.output(join.after))
            drawnAhead = join.overlap
            // Taken as a held replay is, so output that comes while it is drawn queues behind it.
            heldReplay = reply.data
            heldUnseenFrom = nil
            heldJoin = .rebuild
            heldTracker = reply.modes
            heldOutput = join.after.isEmpty ? [] : [join.after]
            heldBytes = join.after.count
            heldOffset = join.position.end + UInt64(join.after.count)
            heldGeneration = generation
            hasAttached = true
            liveBytesUnattached = surfaceHasAttached ? 0 : join.after.count
            needsCleanReplay = false
            // Control may have gone meanwhile. Then the surface needs the grid first.
            if role == .observer, !Self.sameCells(viewport, grid) {
                scheduleHeldFallbackLocked(generation: generation)
                return .hold
            }
            return .draw(generation: generation, waits: join.after.count >= Self.backpressureChunk)
        }
        switch step {
        case nil, .hold:
            break
        case .newStream:
            drawOnNewStream(showing: id, "the streams don't meet")
        case .draw(let generation, let waits):
            releaseHeldReplay()
            let resize = lock.withLock { () -> (TerminalGrid, any RemoteStreamHandle)? in
                guard isCurrentLocked(generation), replayDone, role == .controller, let viewport, let streamHandle else { return nil }
                return (viewport, streamHandle)
            }
            if let (grid, handle) = resize { handle.send(.resize(grid)) }
            logger.notice("\(self.logLabel, privacy: .public) shown on the stream it listened on")
            return waits
        }
        return false
    }

    /// The history can't be joined to the Tab's stream with certainty, so a new
    /// stream draws everything. A program's open request is withdrawn by that.
    private func drawOnNewStream(showing id: Int, _ why: String) {
        let changed = lock.withLock { () -> RemoteTerminalSnapshot?? in
            guard !closed, showing?.id == id else { return nil }
            hearWaitingLocked()
            return .some(connectToDrawLocked())
        }
        guard let changed else { return }
        logger.notice("\(self.logLabel, privacy: .public) is drawn on a new stream: \(why, privacy: .public)")
        if let snapshot = changed { onStateChange(snapshot) }
    }

    /// Under the lock: the showing is over, and what waited is drawn some other
    /// way, as old output. So its alerts are found here.
    private func hearWaitingLocked() {
        guard let over = showing else { return }
        showing = nil
        over.history?.close()
        alerts.add(listener.output(over.waiting))
    }

    /// Under the lock, when the Tab's own stream goes: the next one draws
    /// everything, or the end of its terminal does.
    private func abandonShowingLocked() {
        guard showing != nil else { return }
        hearWaitingLocked()
        adoptListenedModesLocked()
        listening = .none
    }

    private func restoreSavedRoleLocked() {
        switch request {
        case .restore(_, let savedRole): role = savedRole
        case .runMember: role = watchesRunMember ? .observer : .controller
        case .create, .attach, .projectSlot, .runSlot: break
        }
        keepsSavedController = false
    }

    private func adoptListenedModesLocked() {
        guard let modes = listener.modes else { return }
        tracker = modes
        savedModes = nil
    }

    /// Whether the server's other Tabs would get the same answer.
    private static func listenOutcome(_ reason: RemoteStopReason) -> RemoteListenOutcome {
        switch reason {
        case .gone, .notOwn, .createFailed, .notStarted: .over
        case .notPaired: .serverRefused
        case .unavailable(.other): .later
        case .unavailable: .serverRefused
        case .refused, .released, .displaced: .later
        }
    }

    /// Under the lock: alerts in output that is drawn. The surface rings the
    /// bells itself, but not in a replay that it takes for old.
    private func hearDrawnLocked(_ found: [TerminalAlert], ringsOnSurface: Bool = true) {
        alerts.add(ringsOnSurface ? found.filter { $0 != .bell } : found)
    }

    /// Under the lock, once the first replay has been read, or when there is none.
    private func tellMissedAlertsLocked() {
        let now = clock.now
        let missed = listener.takeMissed(at: min(lastOutputAt ?? now, now))
        guard owesMissedAlerts || missed != nil else { return }
        owesMissedAlerts = false
        onMissedAlerts(.answered(missed))
    }

    /// Under the lock: the server can't be asked now, so others needn't wait.
    private func missedAlertsWaitLocked() {
        if owesMissedAlerts { onMissedAlerts(.waits) }
    }

    /// The alerts found since the last call.
    func takeAlerts() -> [TerminalAlert] {
        alerts.take()
    }
}

nonisolated extension RemoteTerminalBridge: RemoteListener {}

nonisolated extension RemoteTerminalBridge: RemoteControlHolder {
    /// Another Tab here took control: input stops now, before Belfry's
    /// `role(.observer)` arrives, and the Tab saves as an observer. Never
    /// opens or closes a stream; a reconnect comes back as observer.
    func yieldControl() {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed, role == .controller else { return nil }
            role = .observer
            ownControl = .none
            keepsRestoredControl = false
            _ = endInputWaitLocked()
            settleTypedInputLocked()
            loseProgramRequestsLocked()
            keepsSavedController = false
            takingControl = false
            if replayDone { connection = .live(.observer) }
            var held = control ?? RemoteControlInfo(controllerName: nil, heldByThisMac: true, creatorIsMine: nil, creatorOnlyByOther: false)
            held.heldByThisMac = true
            control = held
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) yielded control to another Tab here")
        onStateChange(snapshot)
    }

    var controlClaim: RemoteControlClaim? {
        lock.withLock {
            guard !closed, begun || listening != .none, role == .controller, let terminalID else { return nil }
            switch connection {
            case .stopped, .ended: return nil
            case .connecting, .live, .reconnecting, .unreachable: return RemoteControlClaim(pin: server.pin, terminalID: terminalID, restoring: restoring || ((isAgreedLocked || isRunMember) && !wasLive))
            }
        }
    }
}

nonisolated extension RemoteTerminalBridge: RemoteNetworkFollower {
    /// Stops a reconnect in progress and waits for the network. A live Tab is
    /// left alone; if its stream drops while offline it parks then. So does
    /// one whose create waits for its answer.
    func networkUnavailable() {
        if listensUnshown { controls?.listens.networkUnavailable() }
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            networkOnline = false
            if !closed, !creating, retryTask != nil || trouble != nil, case .unreachable = connection {
                // The try of a Tab with a trust problem, or a server's answer.
                retryTask?.cancel()
                retryTask = nil
                afterNetworkBack = false
                endCreateWaitLocked()
                endAnsweredTryLocked()
                guard trouble != nil else { return nil }
                trouble = nil
                return snapshotLocked()
            }
            guard !closed, !creating, case .reconnecting = connection else { return nil }
            retryTask?.cancel()
            retryTask = nil
            afterNetworkBack = false
            endCreateWaitLocked()
            connection = .unreachable
            trouble = nil
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) unreachable; \(Self.waitsFor, privacy: .public)")
        onStateChange(snapshot)
    }

    /// Reconnects now a Tab waiting on the backoff or parked as unreachable,
    /// in its current role; one without a terminal goes on to get it. One that connects or listens for the first
    /// time starts over if its server hasn't answered yet (`startOverLocked`). Live, stopped and ended Tabs are
    /// left alone, and so is one whose create waits for its answer.
    func networkAvailable(trigger: RemoteNetworkTrigger) {
        readEndedOutputAgain()
        if listensUnshown { controls?.listens.networkAvailable() }
        // Before the Tabs ask again, so that they don't wait for an old request.
        if isRunMember { controls?.answers.networkAvailable() }
        let (snapshot, startedOver) = lock.withLock { () -> (RemoteTerminalSnapshot?, Bool) in
            networkOnline = true
            guard !closed, !creating else { return (nil, false) }
            switch connection {
            case .reconnecting, .unreachable: break
            case .connecting: return (nil, startOverLocked())
            default: return (nil, false)
            }
            guard terminalID != nil || makesTerminal else { return (nil, false) }
            // `createWait` stays: the Tab goes back to its place in the line.
            askSerial += 1
            retryTask?.cancel()
            failures = 0
            attachRefusal = nil
            afterNetworkBack = true
            connection = .reconnecting(attempt: 0)
            retryTask = Task { [weak self] in
                guard let self else { return }
                guard await obtainTerminal() else { return }
                await connect(role: lock.withLock { self.role })
            }
            return (snapshotLocked(), false)
        }
        if startedOver { logger.notice("\(self.logLabel, privacy: .public) connecting anew (\(trigger.rawValue, privacy: .public))") }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) reconnecting now (\(trigger.rawValue, privacy: .public))")
        onStateChange(snapshot)
    }

    /// A Tab that reconnects finds the helper by itself.
    func gatewayConnected() {
        readEndedOutputAgain()
    }
}

nonisolated extension RemoteTerminalBridge: RemoteReturner {
    /// Parked with no try under way, or without the last output of a terminal
    /// that ended. A Tab with a trust problem has its own tries.
    var waitsForServer: Bool {
        lock.withLock { waitsToConnectLocked || waitsForEndedOutputLocked }
    }

    var isOnScreen: Bool { lock.withLock { onScreen } }

    private var waitsToConnectLocked: Bool {
        guard !closed, !creating, networkOnline, retryTask == nil, case .unreachable = connection else { return false }
        return terminalID != nil || makesTerminal
    }

    private var waitsForEndedOutputLocked: Bool {
        networkOnline && awaitsEndedOutputLocked(generation) && endedSavedRole != nil
            && !readsEndedOutput && !endedOutputWasRefused && endedOutput == .unavailable
    }

    /// One quiet try: the Tab stays `.unreachable`, so its strip doesn't
    /// change, until it is live or something else is true. It never takes
    /// control from another client, and one more network failure parks it
    /// again at once.
    func serverAnswered(_ done: @escaping @Sendable () -> Void) -> Bool {
        let starts = lock.withLock { () -> String? in
            if waitsForEndedOutputLocked, let savedRole = endedSavedRole {
                startReadingEndedOutputLocked(savedRole: savedRole)
                answeredTryDone = done
                return "reading the ended output again"
            }
            guard waitsToConnectLocked else { return nil }
            afterNetworkBack = true
            asksWhoControls = terminalID != nil
            answeredTryDone = done
            retryTask = Task { [weak self] in
                guard let self else { return }
                guard await obtainTerminal() else {
                    lock.withLock { self.endAnsweredTryLocked() }
                    return
                }
                await connect(role: lock.withLock { self.role })
            }
            return "trying once"
        }
        guard let starts else { return false }
        logger.notice("\(self.logLabel, privacy: .public) the server answered; \(starts, privacy: .public)")
        return true
    }

    private func endAnsweredTryLocked() {
        answeredTryDone?()
        answeredTryDone = nil
    }
}
