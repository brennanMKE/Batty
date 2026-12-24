// main.swift

import BattyHostCore
import BattyXPCCore
import Darwin
import Foundation
import HostProtocol
import notify
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostMain")

let launch = HostLaunchArguments.parse(CommandLine.arguments)

// A probe from the helper this one replaces (#0716): answer and leave,
// before any listener, supervisor or signal setup.
if launch == .handoffVersions {
    let reply = HostHandoffProbeReply(handoffReadable: HostHandoffVersion.readable.sorted(), handoffCurrent: HostHandoffVersion.current, protocolVersion: HostProtocolVersion.current, helperVersion: HostProtocolVersion.helperVersion)
    print(reply.encodedLine())
    exit(0)
}

let fdControl = LiveHostFDControl()

// Read before anything else opens a descriptor, so the census sees only
// what crossed exec.
var handoff: HostHandoffEnvelope.Outcome?
if case .resume(let fd) = launch {
    let data = HostHandoffFile.read(fd)
    close(fd)
    let outcome = HostHandoffEnvelope.read(data, expectedHelperPID: getpid())
    let expected: Set<Int32> = switch outcome {
    case .state(let state): Set(state.liveMasterFDs)
    case .salvage(let entries, _): Set((entries ?? []).map(\.masterFD).filter { $0 > 2 })
    }
    let leaked = HostExecPreparation.closeUnexpected(keeping: expected, fdControl: fdControl)
    if !leaked.isEmpty {
        logger.error("handoff: unexpected descriptors crossed exec and were closed: \(leaked.map(String.init).joined(separator: ","), privacy: .public)")
    } else {
        logger.info("handoff: fd census clean (\(expected.count, privacy: .public) masters)")
    }
    handoff = outcome
} else if launch != .fresh {
    logger.notice("unknown arguments; starting fresh")
}

// Recorded before anything can replace the file (see HostExecutableIdentity).
let identity = HostExecutableIdentity.current()

// Also resolved before this helper's app can go away.
let endedRecord = HostPaths.applicationSupport.map { HostEndedRecord(applicationSupport: $0, variant: ServiceNames.current) }

// A client that vanishes mid-write must not kill the helper and every shell
// it holds. The PTY shim resets this to the default in each child.
signal(SIGPIPE, SIG_IGN)

let supervisor = HostSupervisor(dependencies: .live(exitProcess: {
    logger.notice("exiting")
    exit(0)
}))

switch handoff {
case .state(let state)?:
    supervisor.sync { supervisor.resume(from: state, fdControl: fdControl) }
case .salvage(let entries, let reason)?:
    logger.error("handoff rejected (\(reason, privacy: .public)); salvaging")
    supervisor.sync {
        _ = supervisor.salvage(entries, fdControl: fdControl) { count in
            endedRecord?.append(.init(date: Date(), reason: .lostInUpdate, terminals: count))
        }
    }
case nil:
    break
}

nonisolated final class MonitorBox: @unchecked Sendable {
    var monitor: HostReplacementMonitor?
}

let monitorBox = MonitorBox()
let scheduler = DispatchHostScheduler()
let monitor = HostReplacementMonitor(
    identity: identity,
    queue: supervisor.queue,
    scheduler: scheduler,
    prober: ProcessHandoffProbe(scheduler: scheduler),
    watcher: HostVnodeWatcher(identity: identity, queue: supervisor.queue),
    readiness: { supervisor.handoffReadiness() },
    onDecision: { decision in
        switch decision {
        case .exec(let path):
            if !HostReexec.perform(path: path, supervisor: supervisor, fdControl: fdControl) {
                monitorBox.monitor?.execFailed()
            }
        case .exitNow:
            // A Terminal Session that arrived since the decision keeps this
            // helper running: decide again from what is on disk.
            if !supervisor.exitForReplacement() {
                monitorBox.monitor?.reconsider()
            }
        case .endTerminals(let reason):
            let recorded: HostEndedRecord.Entry.Reason
            switch reason {
            case .appRemoved:
                logger.error("Batty's app is gone: shutting every Terminal Session down")
                recorded = .appRemoved
            case .incompatible(let old, let new):
                logger.error("replacement can't take this host's state (writes \(old, privacy: .public), it reads \(new, privacy: .public)): shutting every Terminal Session down")
                recorded = .incompatible
            }
            endedRecord?.append(.init(date: Date(), reason: recorded, terminals: supervisor.runningCount))
            supervisor.shutdownOnQueue()
        case .keepRunning(let reason):
            logger.info("keep running: \(String(describing: reason), privacy: .public)")
        }
    }
)
monitorBox.monitor = monitor
supervisor.clientClosedHandler = { monitor.clientClosed() }

let identityLine = "pid=\(getpid()) path=\(identity.path) team=\(identity.teamIdentifier ?? "none") cdhash=\(identity.cdhash?.map { String(format: "%02x", $0) }.joined() ?? "none") version=\(HostProtocolVersion.helperVersion) monitor armed=\(identity.candidateRequirement != nil)"
let bootstrap = HostBootstrap(supervisor: supervisor, identityLine: identityLine, onChannelOpened: { monitor.trigger(.clientConnected) })
let delegate = HostListenerDelegate(bootstrap: bootstrap)
let listener = NSXPCListener(machServiceName: ServiceNames.hostMachService)

if let requirement = PeerCodeSigningRequirement.requirement(forTeamIdentifier: OwnCodeSigningIdentity.currentTeamIdentifier()) {
    listener.setConnectionCodeSigningRequirement(requirement)
    logger.info("peer code-signing requirement enforced")
} else {
    logger.notice("running unsigned/ad-hoc — accepting any peer (dev-only)")
}

listener.delegate = delegate
listener.resume()
supervisor.start()
monitor.start()

var checkToken: Int32 = 0
if identity.candidateRequirement != nil {
    // Explicitly @Sendable: a closure written at top level would otherwise
    // be main-actor isolated, and it runs on the supervisor's queue.
    let box = monitorBox
    let handler: notify_handler_t = { @Sendable _ in box.monitor?.trigger(.nudge) }
    notify_register_dispatch(ServiceNames.hostCheckNotification, &checkToken, supervisor.queue, handler)
}

logger.info("listening on \(ServiceNames.hostMachService, privacy: .public) pid=\(getpid(), privacy: .public) version=\(HostProtocolVersion.helperVersion, privacy: .public)")
notify_post(ServiceNames.hostReadyNotification)

RunLoop.main.run()
