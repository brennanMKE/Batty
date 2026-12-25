// RemoteServerHomes.swift

import BelfryProtocol
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteServerHomes")

/// The home folder of the user on each server, asked once and remembered while
/// Batty runs. Written only by drags, pastes, answers and the clock.
@MainActor
final class RemoteServerHomes {
    /// Belfry gives a request 5 seconds.
    static let limit: Duration = .seconds(10)

    private final class Request {
        var subscription: (any RemoteDataSubscription)?
        var answer: Task<Void, Never>?
        var timer: Task<Void, Never>?
    }

    private let data: any RemoteDataSubscribing
    private let clock: any SchedulingClock
    private var homes: [String: String] = [:]
    private var requests: [String: Request] = [:]

    init(data: any RemoteDataSubscribing, clock: any SchedulingClock = SystemClock()) {
        self.data = data
        self.clock = clock
    }

    func home(pin: String) -> String? { homes[pin] }

    /// Asks the server unless its home is known or being asked for. Returns at
    /// once; a failure is asked again the next time.
    func prepare(server: RemoteServerRef) {
        let pin = server.pin
        guard homes[pin] == nil, requests[pin] == nil else { return }
        let request = Request()
        requests[pin] = request
        request.subscription = data.subscribe(server: server, open: RemoteGitStatusSource.filesOpen, paused: false) { [weak self, weak request] event in
            guard let self, let request else { return }
            switch event {
            case .opened: ask(request, server: server)
            case .snapshot, .events: break
            case .interrupted(let error, _, _), .notPermitted(let error), .needsUser(let error), .ended(let error):
                logger.info("home of \(server.logLabel, privacy: .public) not asked: \(error.kind.rawValue, privacy: .public)")
                finish(request, pin: pin)
            }
        }
        guard request.subscription != nil else {
            requests[pin] = nil
            return
        }
        request.timer = Task { [weak self, weak request, clock] in
            await clock.sleep(for: Self.limit)
            guard !Task.isCancelled, let self, let request else { return }
            finish(request, pin: pin)
        }
    }

    /// Forgets every server that isn't paired any more.
    func keep(pins: Set<String>) {
        homes = homes.filter { pins.contains($0.key) }
        for (pin, request) in requests where !pins.contains(pin) { finish(request, pin: pin) }
    }

    private func ask(_ request: Request, server: RemoteServerRef) {
        guard request.answer == nil, let subscription = request.subscription else { return }
        // Only ever `~`, and never `touch`: that can raise a privacy prompt on the server.
        let params = try? JSONValue(encoding: FileStatParams(path: "~"))
        request.answer = Task { [weak self] in
            var home: String?
            do throws(RemoteTerminalError) {
                let json = try await subscription.request(DataRequest(name: FilesService.Request.stat, params: params))
                home = (try? json.decode(FileStat.self))?.home
            } catch {
                logger.info("home of \(server.logLabel, privacy: .public) failed: \(error.kind.rawValue, privacy: .public)")
            }
            self?.finish(request, pin: server.pin, home: home)
        }
    }

    private func finish(_ request: Request, pin: String, home: String? = nil) {
        guard requests[pin] === request else { return }
        requests[pin] = nil
        request.timer?.cancel()
        request.subscription?.cancel()
        if let home, home.hasPrefix("/") { homes[pin] = home }
    }

    // MARK: Test support

    func answerForTesting(pin: String) -> Task<Void, Never>? { requests[pin]?.answer }
    func timerForTesting(pin: String) -> Task<Void, Never>? { requests[pin]?.timer }
}
