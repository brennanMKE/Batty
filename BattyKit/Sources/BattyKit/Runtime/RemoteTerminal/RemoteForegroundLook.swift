// RemoteForegroundLook.swift

import BelfryProtocol
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteForegroundLook")

/// One look at the program in front of a terminal on a paired server. It needs
/// no Tab. There is no time limit here: whoever looks has one, and cancels.
@MainActor
final class RemoteForegroundLook {
    private let answer = FirstAnswer<ForegroundActivity>()
    private var subscription: (any RemoteDataSubscription)?
    private var isOver = false

    init(data: any RemoteDataSubscribing, server: RemoteServerRef, terminalID: String) {
        let subscription = data.subscribe(server: server, open: Self.open(terminalID: terminalID), paused: false) { [weak self] event in
            guard let self, let activity = Self.activity(event) else { return }
            finish(activity)
        }
        guard let subscription else {
            logger.notice("no look at terminal \(terminalID, privacy: .public): remote data is off")
            finish(.unknown)
            return
        }
        // The first event can come before `subscribe` returns.
        if isOver { subscription.cancel() } else { self.subscription = subscription }
    }

    func result() async -> ForegroundActivity { await answer.get() }

    /// Without an answer so far, it can't be told what runs.
    func cancel() { finish(.unknown) }

    private func finish(_ activity: ForegroundActivity) {
        guard !isOver else { return }
        isOver = true
        subscription?.cancel()
        subscription = nil
        answer.give(activity)
    }

    /// The interval belongs to this look alone. BattyGateway shares a
    /// subscription between equal opens and gives the one who joins its last
    /// snapshot, which can be older than the user's key. Nothing waits for a
    /// second snapshot, so the interval is long.
    static func open(terminalID: String) -> DataOpen {
        DataOpen(service: "processes", version: ProcessesService.version, topic: ProcessesService.processTopic,
                 params: try? JSONValue(encoding: ProcessParams(target: .terminal(id: terminalID), interval: .random(in: 30...60))))
    }

    /// Nil while the answer is still to come.
    static func activity(_ event: RemoteDataEvent) -> ForegroundActivity? {
        switch event {
        case .opened: nil
        case .snapshot(_, let json): activity(json)
        case .events, .interrupted, .notPermitted, .needsUser, .ended: .unknown
        }
    }

    private static func activity(_ json: Data) -> ForegroundActivity {
        guard let snapshot = try? BelfryJSON.decoder().decode(BelfryProtocol.ProcessSnapshot.self, from: json) else { return .unknown }
        switch snapshot.runState {
        case .running:
            guard let process = snapshot.process else { return .unknown }
            let isWhole = process.commandLineTruncated != true
            return .of(name: process.name,
                       arguments: isWhole ? process.commandLine?.split(separator: " ").map(String.init) : nil,
                       shells: StuckMouseReportGuard.shellNames)
        case .permissionDenied: return .running(program: nil)
        default: return .unknown
        }
    }
}
