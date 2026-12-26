// TerminalDelegateProxy.swift

import AppKit
import Foundation
import GhosttyTerminal
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "TerminalDelegateProxy")

final class TerminalDelegateProxy: NSObject,
    TerminalSurfaceTitleDelegate,
    TerminalSurfaceGridResizeDelegate,
    TerminalSurfaceFocusDelegate,
    TerminalSurfaceCloseDelegate,
    TerminalSurfaceBellDelegate,
    TerminalSurfaceDesktopNotificationDelegate,
    TerminalSurfacePwdDelegate,
    TerminalSurfaceCommandFinishedDelegate,
    TerminalSurfaceLifecycleDelegate,
    TerminalSurfaceOpenURLDelegate,
    TerminalSurfaceHoverLinkDelegate,
    TerminalSurfaceClipboardConfirmationDelegate,
    TerminalSurfaceColorChangeDelegate
{
    private let state: TerminalViewState
    private var didPushHoverCursor: Bool = false

    private(set) var hoveredURL: String?

    /// Fires on every working-directory change libghostty reports, with the
    /// newly-reported path. **Not** after that path has landed on `state`:
    /// `state.terminalDidChangeWorkingDirectory(path)` defers its write to
    /// the next main-queue turn (`publishSoon`, libghostty-spm), so at the
    /// point this closure runs, `state.workingDirectory` (and its mirrors,
    /// e.g. `TabRuntime.workingDirectory`) still hold the *previous* path.
    /// Consumers must use the `path` argument directly rather than reading
    /// `state`/`terminal.workingDirectory` back synchronously (#0436 — a
    /// prior version of this comment claimed the opposite ordering).
    /// The host wires this to drive session auto-naming directly, rather
    /// than relying on a SwiftUI `.onChange` over `state.workingDirectory` —
    /// that property is a Combine `@Published` on an `ObservableObject`,
    /// which the `@Observable` model layer does not track, so the
    /// view-driven path fired only opportunistically and left names stuck
    /// on the initial directory (#0226-adjacent; see #0227).
    var onWorkingDirectoryChange: ((String) -> Void)?

    /// Fire synchronously inside the libghostty callback with the instant
    /// captured there (and, for OSC 9/777, the title and body). `state`'s
    /// own copy is published a main-queue turn later (`publishSoon`,
    /// libghostty-spm), so consumers must use the arguments and never read
    /// `state` back (#0436). Bell intake hangs off these rather than a
    /// SwiftUI `.onChange` over `state`'s Combine values, which the
    /// `@Observable` model doesn't track and so compared only on incidental
    /// re-renders (#0561).
    var onRingBell: ((Date) -> Void)?
    var onDesktopNotification: ((_ title: String, _ body: String, _ at: Date) -> Void)?

    /// Fire synchronously inside the libghostty callback with its
    /// arguments. `state`'s copy is published a main-queue turn later
    /// (`publishSoon`), so consumers use the arguments and never read
    /// `state` back (#0436). They replace a SwiftUI `.onChange` over
    /// `state`'s Combine values, which compared only on incidental
    /// re-renders (#0561, #0563).
    var onTitleChange: ((String) -> Void)?
    /// A title that is an exit report (``CommandExitNotice``), in place of
    /// `onTitleChange` and `state`'s title: nothing may show it.
    var onExitReport: ((_ token: UUID, _ status: Int, _ at: Date) -> Void)?
    var onCommandFinished: ((_ exitCode: Int?, _ durationNanos: UInt64) -> Void)?
    /// The surface attached: the PTY and a `-c` Tab's command have spawned.
    var onSurfaceAttached: (() -> Void)?

    /// Takes every link the user activates in place of `HyperlinkOpener`,
    /// for a Tab whose paths aren't on this Mac.
    var onOpenURL: ((String, TerminalOpenURLKind) -> Void)?
    var urlOpener: any URLOpening = NSWorkspace.shared

    /// Fires when a terminal program in this tab's Session needs the user's
    /// permission for a clipboard operation (unsafe paste, or a protected
    /// OSC 52 read/write). Wired by `PaneView` (which has the owning
    /// `SessionRuntime` this proxy doesn't) to
    /// `SessionRuntime.requestClipboardReadConfirmation(kind:decide:)`.
    /// The surface and its child process start before `PaneView` wires
    /// this, so a request that arrives first is held (at most
    /// `maxHeldClipboardRequests`) and forwarded, in arrival order, when
    /// this is set to a non-nil handler. See
    /// `resolveClipboardConfirmationRoute` for how a held request is always
    /// answered.
    ///
    /// Upstream's `TerminalClipboardConfirmationRequest` carries only
    /// `contents`/`kind` — no program name and no per-request `canRemember`
    /// flag (both existed in the C struct `ghostty_clipboard_confirm_s` but
    /// upstream's own Swift wrapper does not surface them to the host
    /// delegate). So Batty forwards just `kind`, plus a plain `Bool`
    /// completion that answers `request.respond(allow:)` — "remember" is
    /// now entirely a Batty-side, always-available policy rather than
    /// something upstream opts a request into or out of.
    var onClipboardReadConfirmationRequest: (
        (TerminalClipboardRequestKind, @escaping (Bool) -> Void) -> Void
    )? {
        didSet {
            guard let onClipboardReadConfirmationRequest, !heldClipboardRequests.isEmpty else { return }
            // Swapped out first so a handler that re-enters the proxy never
            // sees a half-drained hold.
            let held = heldClipboardRequests
            heldClipboardRequests = []
            for request in held {
                onClipboardReadConfirmationRequest(request.kind, request.respond)
            }
        }
    }

    static let maxHeldClipboardRequests = 4
    private var heldClipboardRequests: [(kind: TerminalClipboardRequestKind, respond: (Bool) -> Void)] = []
    private var clipboardRoutingClosed = false
    var heldClipboardRequestCount: Int { heldClipboardRequests.count }

    /// Denies every held clipboard request and closes the hold, so a request
    /// that arrives afterwards (during teardown) is denied at once. Called
    /// by `TerminalHostStore.releaseTerminalView(forTabID:)` before the
    /// surface is freed. Idempotent.
    func denyHeldClipboardRequests() {
        clipboardRoutingClosed = true
        let held = heldClipboardRequests
        heldClipboardRequests = []
        for request in held {
            request.respond(false)
        }
    }

    /// True once libghostty has reported any working directory. The first
    /// report (OSC 7 from the bundled shell integration's prompt hook) is
    /// the signal that the shell is up and drawing a prompt.
    var hasReportedWorkingDirectory: Bool { firstReportedWorkingDirectory != nil }
    private var firstReportedWorkingDirectory: String?
    private var lastReportedWorkingDirectory: String?

    private var pendingStartupCommand: StartupCommandDelivery?
    private var startupRequirement: StartupFolderRequirement?
    /// Set while the disk is asked whether the shell is in its folder;
    /// exposed so a test can await it.
    private(set) var startupFolderCheck: Task<Void, Never>?
    /// Fires when a shell isn't known to be in the folder its startup command
    /// needs; the command was given up.
    var onStartupFolderRefused: ((_ command: String, ProjectStartFolder, UnopenedProjectFolder.Problem) -> Void)?
    var hasPendingStartupCommandForTesting: Bool { pendingStartupCommand != nil }
    private var readinessClock: (any SchedulingClock)?
    /// The pending deadline, exposed so a test can await it after advancing
    /// its clock instead of guessing when the Task has run.
    private(set) var readinessDeadlineTask: Task<Void, Never>?
    private(set) var hasAttachedSurface = false

    /// Set by the owning ``TabRuntime``; carried only into log lines.
    var tabID: UUID?

    /// Fires when the Tab enters (a value) or leaves (nil) the state of
    /// waiting on a startup command whose shell never reported readiness.
    /// Wired by ``TabRuntime``, which holds the observed copy of it.
    var onStartupWaitingChange: ((StartupCommandWaiting?) -> Void)?

    private(set) var startupWaiting: StartupCommandWaiting? {
        didSet { if startupWaiting != oldValue { onStartupWaitingChange?(startupWaiting) } }
    }

    /// Delivers `delivery` on the first working-directory report, or right
    /// away if one has already arrived (the pwd closure in
    /// ``onWorkingDirectoryChange`` is installed from a `.task` after mount,
    /// so a report can precede any consumer of it). Kept out of
    /// ``onWorkingDirectoryChange`` so it composes with auto-naming instead
    /// of competing for that single slot.
    ///
    /// A shell that never reports does not get the command typed blindly: it
    /// may be sitting at a password or login prompt. Once the surface has
    /// been attached for ``StartupCommandReadiness/deadline`` on `clock` with
    /// no report, the Tab enters ``startupWaiting`` and the delivery stays
    /// armed until a late report, ``runStartupCommandNow()`` or
    /// ``dismissStartupCommand()``.
    ///
    /// With a `requirement`, a first report of any other folder abandons the
    /// delivery (``onStartupFolderRefused``).
    func armStartupCommand(
        _ delivery: StartupCommandDelivery,
        clock: any SchedulingClock = SystemClock(),
        requirement: StartupFolderRequirement? = nil
    ) {
        if hasReportedWorkingDirectory {
            dismissStartupCommand()
            readinessClock = clock
            settle(delivery, requirement: requirement)
            return
        }
        if !delivery.hasCommand {
            delivery.deliverOnNextMainTurn()
            return
        }
        dismissStartupCommand()
        pendingStartupCommand = delivery
        startupRequirement = requirement
        readinessClock = clock
        if hasAttachedSurface { startReadinessDeadline() }
    }

    /// The deadline is measured from here, not from arming, so a Tab in a
    /// Session nobody has looked at yet is not penalised for never mounting.
    func surfaceDidAttach() {
        hasAttachedSurface = true
        if pendingStartupCommand != nil, readinessDeadlineTask == nil, startupWaiting == nil {
            startReadinessDeadline()
        }
        onSurfaceAttached?()
    }

    /// Types the waiting command through the same delivery, so it still
    /// happens at most once however many reports follow.
    @discardableResult
    func runStartupCommandNow() -> StartupCommandDelivery? {
        guard let delivery = takePendingStartupCommand() else { return nil }
        delivery.deliverOnNextMainTurn()
        return delivery
    }

    /// Gives `delivery` up, also in the turn between its shell's report and
    /// the typing. False once it was typed.
    func cancelStartupCommand(_ delivery: StartupCommandDelivery) -> Bool {
        if pendingStartupCommand === delivery { _ = takePendingStartupCommand() }
        guard !delivery.isDelivered else { return false }
        delivery.abandon()
        return true
    }

    func dismissStartupCommand() {
        takePendingStartupCommand()?.abandon()
    }

    /// Types the command if it needs no folder, or if the shell's first report
    /// is that folder. While the disk is asked whether two spellings are one
    /// folder, the delivery stays pending, so everything that ends a pending
    /// one still does.
    private func settle(_ delivery: StartupCommandDelivery, requirement: StartupFolderRequirement?) {
        guard let requirement, let first = firstReportedWorkingDirectory, let last = lastReportedWorkingDirectory else {
            delivery.deliverOnNextMainTurn()
            return
        }
        guard Self.isSamePath(first, last) else {
            refuse(delivery, requirement, .shellElsewhere(last))
            return
        }
        guard !Self.isSamePath(first, requirement.folder.path) else {
            delivery.deliverOnNextMainTurn()
            return
        }
        pendingStartupCommand = delivery
        startupRequirement = requirement
        startupFolderCheck = Task { [weak self] in
            let isSame = await requirement.folders.isSameFolder(first, requirement.folder.path)
            guard !Task.isCancelled, let self, pendingStartupCommand === delivery else { return }
            _ = takePendingStartupCommand()
            switch isSame {
            case true?: delivery.deliverOnNextMainTurn()
            case false?: refuse(delivery, requirement, .shellElsewhere(first))
            case nil: refuse(delivery, requirement, .unconfirmed(first))
            }
        }
    }

    private static func isSamePath(_ one: String, _ other: String) -> Bool {
        Project.standardizedRoot(one) == Project.standardizedRoot(other)
    }

    private func refuse(_ delivery: StartupCommandDelivery, _ requirement: StartupFolderRequirement, _ problem: UnopenedProjectFolder.Problem) {
        delivery.abandon()
        onStartupFolderRefused?(delivery.commandText, requirement.folder, problem)
    }

    private func takePendingStartupCommand() -> StartupCommandDelivery? {
        readinessDeadlineTask?.cancel()
        readinessDeadlineTask = nil
        startupWaiting = nil
        let delivery = pendingStartupCommand
        pendingStartupCommand = nil
        startupRequirement = nil
        startupFolderCheck?.cancel()
        startupFolderCheck = nil
        return delivery
    }

    private func startReadinessDeadline() {
        guard let clock = readinessClock else { return }
        readinessDeadlineTask = Task { @MainActor [weak self] in
            await clock.sleep(for: StartupCommandReadiness.deadline)
            guard !Task.isCancelled else { return }
            self?.readinessDeadlineDidPass()
        }
    }

    private func readinessDeadlineDidPass() {
        readinessDeadlineTask = nil
        guard let delivery = pendingStartupCommand else { return }
        logger.notice("startup command waiting: tab=\(self.tabID?.uuidString ?? "unknown", privacy: .public) reason=deadline")
        startupWaiting = StartupCommandWaiting(command: delivery.commandText)
    }

    init(state: TerminalViewState) {
        self.state = state
    }

    deinit {
        readinessDeadlineTask?.cancel()
        startupFolderCheck?.cancel()
    }

    func terminalDidChangeTitle(_ title: String) {
        if let report = CommandExitNotice.parseReport(title) {
            onExitReport?(report.token, report.status, Date())
            return
        }
        state.terminalDidChangeTitle(title)
        onTitleChange?(title)
    }

    func terminalDidResize(_ size: TerminalGridMetrics) {
        state.terminalDidResize(size)
    }

    func terminalDidChangeFocus(_ focused: Bool) {
        state.terminalDidChangeFocus(focused)
    }

    /// True once libghostty reported that this terminal's shell exited.
    private(set) var shellExited = false

    func terminalDidClose(processAlive: Bool) {
        shellExited = true
        if let abandoned = takePendingStartupCommand() {
            abandoned.abandon()
            logger.notice("startup command disarmed: tab=\(self.tabID?.uuidString ?? "unknown", privacy: .public) reason=shell exited before reporting readiness")
        }
        state.terminalDidClose(processAlive: processAlive)
    }

    func terminalDidRingBell() {
        let at = Date()
        logger.info("bell: tab=\(self.tabID?.uuidString ?? "unknown", privacy: .public) kind=bel")
        state.terminalDidRingBell()
        onRingBell?(at)
    }

    func terminalDidRequestDesktopNotification(title: String, body: String) {
        let at = Date()
        logger.info("bell: tab=\(self.tabID?.uuidString ?? "unknown", privacy: .public) kind=osc")
        state.terminalDidRequestDesktopNotification(title: title, body: body)
        onDesktopNotification?(title, body, at)
    }

    func terminalDidChangeWorkingDirectory(_ path: String) {
        if firstReportedWorkingDirectory == nil { firstReportedWorkingDirectory = path }
        lastReportedWorkingDirectory = path
        state.terminalDidChangeWorkingDirectory(path)
        onWorkingDirectoryChange?(path)
        // The same prompt drawn again doesn't change the question being asked.
        if startupFolderCheck != nil, let first = firstReportedWorkingDirectory, Self.isSamePath(first, path) { return }
        let requirement = startupRequirement
        if let delivery = takePendingStartupCommand() {
            settle(delivery, requirement: requirement)
        }
    }

    func terminalDidFinishCommand(exitCode: Int?, durationNanos: UInt64) {
        state.terminalDidFinishCommand(exitCode: exitCode, durationNanos: durationNanos)
        onCommandFinished?(exitCode, durationNanos)
    }

    func terminalDidAttachSurface(_ surface: TerminalSurface) {
        state.terminalDidAttachSurface(surface)
        surfaceDidAttach()
    }

    func terminalDidChangeColor(_ change: TerminalColorChange) {
        state.terminalDidChangeColor(change)
    }

    func terminalDidDetachSurface() {
        state.terminalDidDetachSurface()
    }

    func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
        if let onOpenURL {
            onOpenURL(url, kind)
            return
        }
        HyperlinkOpener.open(url, workspace: urlOpener)
    }

    func terminalDidRequestClipboardConfirmation(
        _ request: TerminalClipboardConfirmationRequest
    ) {
        resolveClipboardConfirmationRoute(kind: request.kind) { allowed in
            request.respond(allow: allowed)
        }
    }

    /// Never allows without a route. With no route wired yet the request
    /// is held until `onClipboardReadConfirmationRequest` is set; once
    /// `maxHeldClipboardRequests` are held, or after
    /// `denyHeldClipboardRequests()`, it is denied at once. There is no
    /// time deadline: the route is wired when the Pane's view appears, and
    /// a Tab that never appears is released (which denies the hold) or
    /// deallocated (upstream's request `deinit` denies an unanswered one).
    /// Pulled out of `terminalDidRequestClipboardConfirmation` so it has
    /// direct test coverage — `TerminalClipboardConfirmationRequest`'s
    /// initializer is `internal` to `GhosttyTerminal`, so BattyKit tests
    /// cannot construct one to exercise the real delegate method directly.
    func resolveClipboardConfirmationRoute(
        kind: TerminalClipboardRequestKind,
        respond: @escaping (Bool) -> Void
    ) {
        if let onClipboardReadConfirmationRequest {
            onClipboardReadConfirmationRequest(kind, respond)
            return
        }
        if clipboardRoutingClosed {
            respond(false)
            return
        }
        guard heldClipboardRequests.count < Self.maxHeldClipboardRequests else {
            logger.warning("clipboard confirmation denied: \(Self.maxHeldClipboardRequests, privacy: .public) already held before route wired")
            respond(false)
            return
        }
        heldClipboardRequests.append((kind: kind, respond: respond))
        logger.notice("clipboard confirmation held until route wired tab=\(self.tabID?.uuidString ?? "unknown", privacy: .public)")
    }

    func terminalDidUpdateHoverLink(_ url: String?) {
        hoveredURL = url
        if url != nil {
            if !didPushHoverCursor {
                NSCursor.pointingHand.push()
                didPushHoverCursor = true
            }
        } else if didPushHoverCursor {
            NSCursor.pop()
            didPushHoverCursor = false
        }
    }
}
