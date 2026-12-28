// RemoteSentCreate.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

/// A create that a remote Tab sent. If its answer is lost, the Tab first looks for the terminal by
/// `label`, then may send the create again with the same `requestID`: a Belfry that offers
/// `terminals.createOnce` answers that with the first one's terminal and starts nothing.
nonisolated struct RemoteSentCreate: Sendable, Equatable {
    /// Names the create in the server's list, also once the server has forgotten its `requestID`.
    static let label = "batty.create"
    /// Belfry remembers an answer for `CreateRequestID.window` after it was made, so a repeat this
    /// long after the first sending is still in time, even one that is slow to arrive.
    static let limit = CreateRequestID.window - 120
    /// How soon after the sending the server must have said which start of it answers, when none was
    /// known before. Later, that could already be the next one, which doesn't know the `requestID`.
    static let instanceLimit: TimeInterval = 5

    /// A moment on both clocks. The wall clock goes on while this Mac sleeps, as the server's time
    /// does, but it can be set back; the uptime can't.
    struct Moment: Sendable, Equatable {
        var wall: Date
        var uptime: Duration

        init(wall: Date, uptime: Duration) {
            self.wall = wall
            self.uptime = uptime
        }

        init(_ clock: any SchedulingClock) { self.init(wall: clock.now, uptime: clock.uptime) }

        /// The longer of the two; nil when the wall clock was set back past `start`.
        func seconds(since start: Moment) -> TimeInterval? {
            let byWall = wall.timeIntervalSince(start.wall)
            return byWall < 0 ? nil : max(byWall, (uptime - start.uptime) / .seconds(1))
        }
    }

    let id: String
    var body: CreateTerminalRequest
    let sentAt: Moment
    /// The helper passed the `requestID` on.
    var carriesID: Bool
    /// The start of the server that got it (`ServerInfo.instanceID`), as known before the sending or
    /// noted right after it: a server that restarted has forgotten the id.
    var instanceID: String?
    /// Why its answer is missing.
    var error: GatewayCallError?

    init(id: String = UUID().uuidString.lowercased(), body: CreateTerminalRequest, sentAt: Moment, carriesID: Bool, instanceID: String?) {
        self.id = id
        self.body = body
        self.body.requestID = id
        self.body.labels[Self.label] = id
        self.sentAt = sentAt
        self.carriesID = carriesID
        self.instanceID = instanceID
    }

    /// The server still remembers it. False once the clock was set back.
    func isRemembered(at now: Moment) -> Bool {
        now.seconds(since: sentAt).map { $0 < Self.limit } ?? false
    }

    /// Whether a create for this folder with these labels asks for the same terminal.
    func asksFor(workingDirectory: String?, labels: [String: String]) -> Bool {
        var own = body.labels
        own[Self.label] = nil
        return body.workingDirectory == workingDirectory && own == labels
    }

    /// Whether the server that said `info` answers a repeat without starting a second terminal.
    func canBeRepeated(on info: ServerInfo, at now: Moment) -> Bool {
        guard carriesID, isRemembered(at: now), let instanceID, info.instanceID == instanceID else { return false }
        return info.offers(ServerCapability.terminalsCreateOnce)
    }

    /// `info` came at `now`, asked for together with the create. A start known before the sending
    /// stays: if `info` names another one, the server restarted, and which of them got the create is
    /// in doubt.
    mutating func noteServer(_ info: ServerInfo, at now: Moment) {
        guard instanceID == nil else { return }
        guard let seconds = now.seconds(since: sentAt), seconds <= Self.instanceLimit else { return }
        instanceID = info.instanceID
    }
}
