// RemoteTerminalLookup.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

/// Asks a server now about one of its terminals and what this Mac may do there. Calls `finish`
/// once, on the main actor, within `limit`; never after `cancel`.
@MainActor
final class RemoteTerminalLookup {
    static let limit: Duration = .seconds(8)

    struct Found: Equatable {
        var terminal: TerminalInfo
        var access: RemoteServerAccess
        /// The server gives control only while nobody has it, when asked to (`ifUncontrolled`).
        var keepsControlOfOthers: Bool
    }

    enum Answer: Equatable {
        case found(Found)
        /// The server's list for this Mac doesn't have it.
        case notListed
        /// No answer in time, or a refusal.
        case noAnswer
    }

    private var finish: (@MainActor (Answer) -> Void)?
    /// Both have done all they do once they end; tests await them.
    private(set) var work: Task<Void, Never>?
    private(set) var timer: Task<Void, Never>?

    init(terminalID: String, server: RemoteServerRef, calls: any GatewayCalling, clientName: String, clock: any SchedulingClock,
         finish: @escaping @MainActor (Answer) -> Void) {
        self.finish = finish
        let target = server.target
        work = Task {
            async let listing = RemoteTerminalQuery.terminals(calls, target)
            async let device = RemoteTerminalQuery.device(calls, target)
            async let info = try? calls.call(.info(target))
            guard case .success(let list) = await listing, case .success(let device) = await device else { return end(.noAnswer) }
            guard let terminal = list.first(where: { $0.id == terminalID }) else { return end(.notListed) }
            let server: ServerInfo? = if case .info(let info)? = await info { info } else { nil }
            end(.found(Found(terminal: terminal, access: RemoteServerAccess(server: server, device: device, clientName: clientName),
                             keepsControlOfOthers: server?.offers(ServerCapability.streamIfUncontrolled) == true)))
        }
        timer = Task {
            await clock.sleep(for: Self.limit)
            guard !Task.isCancelled else { return }
            end(.noAnswer)
        }
    }

    func cancel() {
        finish = nil
        work?.cancel()
        timer?.cancel()
    }

    private func end(_ answer: Answer) {
        guard let finish else { return }
        cancel()
        finish(answer)
    }
}
