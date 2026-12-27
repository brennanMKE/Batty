// main.swift

import BattyGatewayCore
import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import Darwin
import Foundation
import GatewayProtocol
import HostProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayMain")

// An app that vanishes mid-write must not kill the helper.
signal(SIGPIPE, SIG_IGN)

// Before any Belfry API: Belfry's loggers read the subsystem on each use.
BelfryLogging.configure(subsystem: Logging.subsystem)

// The running variant's Belfry client store, which `belfry` (or `belfry-beta`) uses too. Getting
// it may move the per-Mac store of Belfry 0.2.3/0.2.4 to Beta's folder, once (Belfry's own
// migration); nothing else is read or written until the first key load or store open.
let clientIdentity = GatewayClientIdentity(
    clientStore: BelfryClientStore.standard(variant: ServiceNames.current.belfryVariant),
    variant: ServiceNames.current,
    applicationSupport: GatewayPaths.standardApplicationSupport
)

let launch = GatewayLaunchArguments.parse(CommandLine.arguments)
if launch == .serve, CommandLine.arguments.count > 1 {
    logger.notice("unknown arguments; serving")
}

if launch == .selfCheck {
    // Never creates the key or imports, so a manual run can't race the agent to either.
    let (status, key) = clientIdentity.loader.load(createIfMissing: false)
    var line: [String: String] = [:]
    var passed = false
    switch status {
    case .failed(let reason):
        line["error"] = reason
    case .ready(let info):
        line["protection"] = info.protection.rawValue
        line["fallbackReason"] = info.fallbackReason ?? ""
        if let key, let identity = try? DeviceIdentity(privateKey: key.privateKey, name: "Batty") {
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var result: GatewayTLSSelfCheck.Result?
            Task.detached {
                result = await GatewayTLSSelfCheck.run(identity: identity)
                done.signal()
            }
            done.wait()
            if let result {
                line["pin"] = result.pin
                line["sign"] = result.sign ? "ok" : "failed"
                line["tlsAsClient"] = result.tlsAsClient
                line["tlsAsServer"] = result.tlsAsServer
                passed = result.passed
            }
        } else {
            line["error"] = "the key's identity couldn't be built"
        }
    }
    let pinPrefix = String((line["pin"] ?? "").prefix(8))
    logger.notice("self-check: passed=\(passed, privacy: .public) protection=\(line["protection"] ?? "-", privacy: .public) pin=\(pinPrefix, privacy: .public) error=\(line["error"] ?? "-", privacy: .public)")
    let data = (try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])) ?? Data()
    print(String(decoding: data, as: UTF8.self))
    exit(passed ? 0 : 1)
}

let executablePath = ExecutableReplacementWatcher.ownExecutablePath()
let executableMark = executablePath.flatMap(ExecutableFileMark.init(path:))

let service = GatewayService(
    loadKey: { clientIdentity.loadKey() },
    openStore: { clientIdentity.openStore() },
    onIdle: {
        // launchd starts it again on the next lookup.
        logger.notice("no clients for \(GatewayService.idleGrace.components.seconds, privacy: .public) s; exiting")
        exit(0)
    }
)

let replacementWatcher: ExecutableReplacementWatcher? = {
    guard let path = executablePath else {
        logger.error("could not resolve own executable path; not watching for replacement")
        return nil
    }
    let watcher = ExecutableReplacementWatcher(
        path: path,
        queue: DispatchQueue(label: "co.sstools.Batty.gateway.executable-watch")
    ) { event in
        logger.notice("executable replaced (\(ExecutableReplacementWatcher.describe(event), privacy: .public)); exiting so launchd starts the new gateway on demand")
        exit(0)
    }
    do {
        try watcher.start()
        return watcher
    } catch {
        logger.error("could not watch own executable \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        return nil
    }
}()

let bootstrap = GatewayBootstrap(service: service, executable: executableMark)
let delegate = GatewayListenerDelegate(bootstrap: bootstrap)
let listener = NSXPCListener(machServiceName: ServiceNames.gatewayMachService)

if let requirement = PeerCodeSigningRequirement.requirement(forTeamIdentifier: OwnCodeSigningIdentity.currentTeamIdentifier()) {
    listener.setConnectionCodeSigningRequirement(requirement)
    logger.info("peer code-signing requirement enforced")
} else {
    logger.notice("running unsigned/ad-hoc; accepting any peer (dev-only)")
}

listener.delegate = delegate
listener.resume()
service.startIdleTimer()
logger.notice("listening on \(ServiceNames.gatewayMachService, privacy: .public) pid=\(getpid(), privacy: .public) version=\(GatewayProtocolVersion.gatewayVersion, privacy: .public)")

RunLoop.main.run()
