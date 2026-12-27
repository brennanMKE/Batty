// RemoteControlRegistry.swift

import Foundation

/// A remote Tab that holds, or is taking, control of a terminal.
nonisolated struct RemoteControlClaim: Sendable, Equatable {
    var pin: String
    var terminalID: String
    /// Still probing, before its first replay: a restore, or the first attach
    /// of a Tab the user allowed for another program's terminal or of one on
    /// a running Project's terminal. Not once control moved here from another
    /// Tab, which the user agreed to.
    var restoring: Bool
}

nonisolated protocol RemoteControlHolder: AnyObject, Sendable {
    /// Nil unless the holder is begun, a controller, has a terminal id, and
    /// is neither stopped nor ended. Read under the holder's own lock.
    var controlClaim: RemoteControlClaim? { get }
    /// Another holder here took control of the same terminal: become an
    /// observer now. Takes only the holder's own lock.
    func yieldControl()
}

/// The app's live remote Tabs, so a Tab doesn't take this Mac's own control
/// from another Tab here, and the terminals its Tabs, open or closed, have
/// had, so a Tab doesn't take another one's terminal for its own new one.
///
/// Lock order is registry, then holder: `deciding` reads each holder's claim,
/// and `yield` calls `yieldControl`, while holding the registry's lock. A
/// holder must never call into the registry while holding its own lock.
nonisolated final class RemoteControlRegistry: @unchecked Sendable {
    private struct Entry {
        weak var holder: (any RemoteControlHolder)?
    }

    private struct TerminalKey: Hashable {
        var pin: String
        var terminalID: String
    }

    /// A create that may have started a terminal nobody here has the id of.
    private struct OpenCreate {
        var tabID: UUID
        var pin: String
        var labels: [String: String]
        /// As the Tab asked for it.
        var folder: String?
    }

    private struct UnseenTerminal {
        var folder: String?
    }

    /// The line of Tabs that need a new terminal. It has a lock of its own.
    let creates: RemoteCreateQueue
    /// The restored Tabs that listen before they are shown; also locked by itself.
    let listens: RemoteListenQueue
    /// What the Tabs of running Projects ask their servers; also locked by itself.
    let answers: RemoteAnswerShare
    private let lock = NSLock()
    /// Never emptied: a closed Tab's terminal runs on.
    private var known: Set<TerminalKey> = []
    private var openCreates: [OpenCreate] = []
    /// Made for a Tab that closed before the answer came, and shown by none
    /// since: nobody has typed there, nor will that Tab.
    private var unseen: [TerminalKey: UnseenTerminal] = [:]
    private var unseenTerminal: (@Sendable (_ pin: String, _ terminalID: String) -> Void)?
    private var unansweredCreate: (@Sendable (_ pin: String) -> Void)?
    private var waitingTab: (@Sendable (_ pin: String) -> Void)?
    private var entries: [Entry] = []
    private var afterDecide: (@Sendable () -> Void)?

    init(clock: any SchedulingClock = SystemClock()) {
        creates = RemoteCreateQueue(clock: clock)
        listens = RemoteListenQueue(clock: clock)
        answers = RemoteAnswerShare(clock: clock)
    }

    /// Who hears of a terminal that no Tab here shows, though one asked for
    /// it: `onUnseenTerminal` of one that was made after its Tab closed,
    /// `onUnansweredCreate` of a create that may have made one without saying
    /// so. Called on any thread, with no lock held.
    func reportLostCreates(onUnseenTerminal: @escaping @Sendable (_ pin: String, _ terminalID: String) -> Void, onUnansweredCreate: @escaping @Sendable (_ pin: String) -> Void) {
        lock.withLock {
            unseenTerminal = onUnseenTerminal
            unansweredCreate = onUnansweredCreate
        }
    }

    /// A Tab gave up, or closed, without knowing whether its create started a
    /// terminal.
    func createStaysUnanswered(pin: String) {
        lock.withLock { unansweredCreate }?(pin)
    }

    /// Who hears that a Tab gave up on its server and waits for it. Called on
    /// any thread, with no lock held.
    func reportWaitingTabs(_ onWaitingTab: @escaping @Sendable (_ pin: String) -> Void) {
        lock.withLock { waitingTab = onWaitingTab }
    }

    func tabWaitsForServer(pin: String) {
        lock.withLock { waitingTab }?(pin)
    }

    func register(_ holder: any RemoteControlHolder) {
        lock.withLock {
            entries.removeAll { $0.holder == nil }
            entries.append(Entry(holder: holder))
        }
    }

    /// Whether another holder here claims `terminalID` on `pin`, passed to
    /// `decide` before the lock is released, so a check and what it commits
    /// are one step. A restoring claim registered after `holder` doesn't
    /// count: of two restored Tabs, the earlier keeps control.
    func deciding<T>(pin: String, terminalID: String, for holder: any RemoteControlHolder, _ decide: (_ heldHere: Bool) -> T) -> T {
        lock.withLock {
            let decision = decide(heldHereLocked(pin: pin, terminalID: terminalID, for: holder))
            afterDecide?()
            return decision
        }
    }

    /// `deciding` for a Tab that found `terminalID` by its slot's `labels`.
    /// `othersMade` says that a Tab here made or had that terminal before, or
    /// that another Tab's create for the same labels may have started it.
    /// `unseen` says that a Tab had it made in `folder` and closed before the
    /// answer: true once, for the first Tab that finds it. The Project may
    /// name another folder for the slot by now, where its command belongs.
    /// `mayBeUnrun` says that it may have been made for another Tab that never
    /// got it, so that Tab's command wasn't typed: also true once, since a
    /// terminal a Tab here has had is an ordinary one from then on.
    func decidingFound<T>(pin: String, terminalID: String, labels: [String: String], folder: String?, tabID: UUID, for holder: any RemoteControlHolder, _ decide: (_ heldHere: Bool, _ othersMade: Bool, _ unseen: Bool, _ mayBeUnrun: Bool) -> T) -> T {
        lock.withLock {
            let key = TerminalKey(pin: pin, terminalID: terminalID)
            let mark = unseen.removeValue(forKey: key)
            let wasUnseen = mark != nil && mark?.folder == folder
            let isKnown = known.contains(key)
            let othersAsked = openCreates.contains { $0.tabID != tabID && $0.pin == pin && $0.labels == labels }
            let othersMade = !wasUnseen && (mark != nil || isKnown || othersAsked)
            // An unanswered create stays open after its Tab closed, so it says
            // nothing of a terminal that is known.
            let mayBeUnrun = mark != nil || (othersAsked && !isKnown)
            let decision = decide(heldHereLocked(pin: pin, terminalID: terminalID, for: holder), othersMade, wasUnseen, mayBeUnrun)
            known.insert(key)
            if !othersMade { openCreates.removeAll { $0.tabID == tabID } }
            afterDecide?()
            return decision
        }
    }

    private func heldHereLocked(pin: String, terminalID: String, for holder: any RemoteControlHolder) -> Bool {
        let position = entries.firstIndex { $0.holder === holder } ?? entries.count
        for (index, entry) in entries.enumerated() {
            guard let other = entry.holder, other !== holder, let claim = other.controlClaim else { continue }
            guard claim.pin == pin, claim.terminalID == terminalID else { continue }
            if claim.restoring, index > position { continue }
            return true
        }
        return false
    }

    /// A Tab here has this terminal.
    func noteTerminal(pin: String, terminalID: String) {
        let key = TerminalKey(pin: pin, terminalID: terminalID)
        lock.withLock {
            known.insert(key)
            unseen[key] = nil
        }
    }

    /// Before a Tab's create is sent.
    func createStarted(tabID: UUID, pin: String, labels: [String: String], folder: String? = nil) {
        lock.withLock {
            openCreates.removeAll { $0.tabID == tabID }
            openCreates.append(OpenCreate(tabID: tabID, pin: pin, labels: labels, folder: folder))
        }
    }

    /// The Tab's create made `terminalID`, or nothing. Not called for one
    /// that may have started a terminal without saying so: that stays open,
    /// also after the Tab closes, until the Tab finds or makes its terminal.
    /// `isUnseen`: the Tab doesn't take it, since it closed before the answer.
    func createEnded(tabID: UUID, pin: String, terminalID: String?, isUnseen: Bool = false) {
        let tell = lock.withLock { () -> (@Sendable (_ pin: String, _ terminalID: String) -> Void)? in
            let folder = openCreates.first { $0.tabID == tabID }?.folder
            openCreates.removeAll { $0.tabID == tabID }
            guard let terminalID else { return nil }
            let key = TerminalKey(pin: pin, terminalID: terminalID)
            guard isUnseen else {
                known.insert(key)
                return nil
            }
            // Another Tab may have found it before this answer.
            if !known.contains(key) { unseen[key] = UnseenTerminal(folder: folder) }
            return unseenTerminal
        }
        if let terminalID { tell?(pin, terminalID) }
    }

    /// Take Control: every other holder here claiming `terminalID` on `pin`
    /// yields, so only `taker` holds control on this Mac.
    func yield(pin: String, terminalID: String, to taker: any RemoteControlHolder) {
        lock.withLock {
            for entry in entries {
                guard let other = entry.holder, other !== taker, let claim = other.controlClaim else { continue }
                guard claim.pin == pin, claim.terminalID == terminalID else { continue }
                other.yieldControl()
            }
        }
    }

    /// Runs under the lock right after each `deciding` closure returns, so a
    /// test can see what that closure committed before any other holder can
    /// decide.
    var afterDecideForTesting: (@Sendable () -> Void)? {
        get { lock.withLock { afterDecide } }
        set { lock.withLock { afterDecide = newValue } }
    }

    /// The live holders, in registration order.
    var holdersForTesting: [ObjectIdentifier] {
        lock.withLock { entries.compactMap { $0.holder.map { ObjectIdentifier($0) } } }
    }
}
