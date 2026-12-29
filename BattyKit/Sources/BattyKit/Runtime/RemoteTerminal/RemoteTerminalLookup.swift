// RemoteTerminalLookup.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

/// Asks a server now, once, about some of its terminals and what this Mac may do there. Calls `finish`
/// once, on the main actor, within its limit; never after `cancel`.
@MainActor
final class RemoteTerminalLookup {
    static let limit: Duration = .seconds(8)

    struct Found: Equatable {
        var terminal: TerminalInfo
        var access: RemoteServerAccess
        /// The server gives control only while nobody has it, when asked to (`ifUncontrolled`).
        var keepsControlOfOthers: Bool
    }

    struct Listing: Equatable {
        /// Those of the asked ones that the server's list for this Mac has.
        var terminals: [String: TerminalInfo]
        var access: RemoteServerAccess
        var keepsControlOfOthers: Bool

        func found(_ terminalID: String) -> Found? {
            terminals[terminalID].map { Found(terminal: $0, access: access, keepsControlOfOthers: keepsControlOfOthers) }
        }
    }

    enum Answer: Equatable {
        case found(Listing)
        /// No answer in time, or no connection.
        case noAnswer
        /// The server was reached and didn't say.
        case refused
    }

    private var finish: (@MainActor (Answer) -> Void)?
    /// Both have done all they do once they end; tests await them.
    private(set) var work: Task<Void, Never>?
    private(set) var timer: Task<Void, Never>?

    init(terminalIDs: [String], server: RemoteServerRef, calls: any GatewayCalling, clientName: String, clock: any SchedulingClock,
         limit: Duration = limit, finish: @escaping @MainActor (Answer) -> Void) {
        self.finish = finish
        let target = server.target
        work = Task {
            async let listing = RemoteTerminalQuery.terminals(calls, target)
            async let device = RemoteTerminalQuery.device(calls, target)
            async let info = try? calls.call(.info(target))
            let (terminals, thisMac) = (await listing, await device)
            guard case .success(let list) = terminals, case .success(let device) = thisMac else {
                return end(RemoteTerminalQuery.isAnswer(terminals) && RemoteTerminalQuery.isAnswer(thisMac) ? .refused : .noAnswer)
            }
            let asked = list.filter { terminalIDs.contains($0.id) }
            let server: ServerInfo? = if case .info(let info)? = await info { info } else { nil }
            end(.found(Listing(terminals: Dictionary(asked.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
                             access: RemoteServerAccess(server: server, device: device, clientName: clientName),
                             keepsControlOfOthers: server?.offers(ServerCapability.streamIfUncontrolled) == true)))
        }
        timer = Task {
            await clock.sleep(for: limit)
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
