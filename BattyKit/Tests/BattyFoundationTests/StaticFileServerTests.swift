// StaticFileServerTests.swift

@testable import BattyHostTestSupport
import CoreServices
import Foundation
import Testing
import os
@testable import BattyKit
@testable import BattyKitTestSupport
@testable import BattyServe

/// A real loopback listener per test. Every await is bounded by the hang
/// guard; each test stops its server in a `defer`, so a failed
/// `#require` never leaves a listener open, and awaits `waitUntilStopped()`
/// on the success path.
nonisolated struct StaticFileServerTests {
    private func makeServer(_ fixture: StaticServerFixture, inject: Bool = true) throws -> StaticFileServer {
        StaticFileServer(resolver: try #require(StaticFilePathResolver(root: fixture.root)), injectsReloadScript: inject)
    }

    private func started(_ server: StaticFileServer, port: UInt16? = nil) async throws -> UInt16 {
        let result = await boundedValue { () -> Result<UInt16, StaticServerError> in
            do throws(StaticServerError) { return .success(try await server.start(port: port)) } catch { return .failure(error) }
        }
        return try #require(result).get()
    }

    private func shutDown(_ server: StaticFileServer) async {
        server.stop()
        #expect(await awaitBounded { await server.waitUntilStopped() })
    }

    @Test func ephemeralPortIsLoopbackAndServesIndex() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let server = try makeServer(fixture)
        defer { server.stop() }
        let port = try await started(server)
        #expect(port != 0)
        let response = try #require(await boundedValue { await RawHTTPTestClient.send(RawHTTPTestClient.get("/", port: port), port: port) } ?? nil)
        #expect(response.status == 200)
        #expect(response.bodyText.contains("<h1>index</h1>"))
        #expect(response.headers["connection"] == "close")
        await shutDown(server)
    }

    @Test func rawDotDotRequestIs403() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let server = try makeServer(fixture)
        defer { server.stop() }
        let port = try await started(server)
        for target in ["/../outside/secret.txt", "/%2e%2e/outside/secret.txt", "/..%2foutside/secret.txt"] {
            let response = try #require(await boundedValue { await RawHTTPTestClient.send(RawHTTPTestClient.get(target, port: port), port: port) } ?? nil)
            #expect(response.status == 403)
            #expect(!response.bodyText.contains("outside secret"))
        }
        await shutDown(server)
    }

    @Test func symlinkOutsideRootIs403OverTheWire() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let server = try makeServer(fixture)
        defer { server.stop() }
        let port = try await started(server)
        let response = try #require(await boundedValue { await RawHTTPTestClient.send(RawHTTPTestClient.get("/outside-link.txt", port: port), port: port) } ?? nil)
        #expect(response.status == 403)
        #expect(!response.bodyText.contains("outside secret"))
        await shutDown(server)
    }

    @Test func dotfileIs404() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let server = try makeServer(fixture)
        defer { server.stop() }
        let port = try await started(server)
        let response = try #require(await boundedValue { await RawHTTPTestClient.send(RawHTTPTestClient.get("/.env", port: port), port: port) } ?? nil)
        #expect(response.status == 404)
        #expect(!response.bodyText.contains("SECRET"))
        await shutDown(server)
    }

    @Test func foreignHostIs403OverTheWire() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let server = try makeServer(fixture)
        defer { server.stop() }
        let port = try await started(server)
        let raw = "GET / HTTP/1.1\r\nHost: rebound.example:\(port)\r\n\r\n"
        let response = try #require(await boundedValue { await RawHTTPTestClient.send(raw, port: port) } ?? nil)
        #expect(response.status == 403)
        await shutDown(server)
    }

    @Test func busyPortFailsWithPortInUse() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let holder = try makeServer(fixture)
        defer { holder.stop() }
        let port = try await started(holder)
        let second = try makeServer(fixture)
        defer { second.stop() }
        let result = await boundedValue { () -> Result<UInt16, StaticServerError> in
            do throws(StaticServerError) { return .success(try await second.start(port: port)) } catch { return .failure(error) }
        }
        #expect(result == Result<UInt16, StaticServerError>.failure(.portInUse(Int(port))))
        await shutDown(second)
        await shutDown(holder)
    }

    /// The rebind gets one try on a port nobody else is handed: a
    /// `.portInUse` there means the stopped listener still held it.
    @Test func stopFreesThePortForANewServer() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let first = try makeServer(fixture)
        defer { first.stop() }
        let reservation = try await ReservedLoopbackPort.reserve { try await started(first, port: $0) }
        defer { reservation.release() }
        await shutDown(first)
        let second = try makeServer(fixture)
        defer { second.stop() }
        #expect(try await started(second, port: reservation.port) == reservation.port)
        await shutDown(second)
    }

    /// The kernel's port table keeps a number for a while after nobody
    /// listens on it: for a closed connection, as here, and for a virtual
    /// machine's network. Nobody holds the port, so the server gets it.
    @Test func aPortThatOnlyTheKernelStillRemembersCanBeServed() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let remembered = try RememberedLoopbackPort()
        defer { remembered.reservation.release() }
        let port = remembered.reservation.port
        let server = try makeServer(fixture)
        defer { server.stop() }
        #expect(try await started(server, port: port) == port)
        let response = try #require(await boundedValue { await RawHTTPTestClient.send(RawHTTPTestClient.get("/", port: port), port: port) } ?? nil)
        #expect(response.status == 200)
        await shutDown(server)
    }

    /// Larger than any socket buffer, so it takes many partial writes.
    @Test func aLargeFileArrivesWhole() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let body = Data((0..<12_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try body.write(to: fixture.root.appendingPathComponent("large.bin"))
        let server = try makeServer(fixture)
        defer { server.stop() }
        let port = try await started(server)
        let response = try #require(await boundedValue { await RawHTTPTestClient.send(RawHTTPTestClient.get("/large.bin", port: port), port: port) } ?? nil)
        #expect(response.status == 200)
        #expect(response.body == body)
        await shutDown(server)
    }

    /// Browsers and dev tools leave at any moment: before the request, in the
    /// middle of it, or with the answer under way.
    @Test func clientsThatLeaveAtAnyMomentDoNotDisturbTheOthers() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        try Data(count: 4_000_000).write(to: fixture.root.appendingPathComponent("large.bin"))
        let server = try makeServer(fixture)
        defer { server.stop() }
        let port = try await started(server)
        let requests = [
            "", "GET / HT", RawHTTPTestClient.get("/large.bin", port: port), RawHTTPTestClient.get(ReloadScriptInjector.endpoint, port: port),
        ]
        for request in requests {
            for resets in [true, false] {
                let client = try #require(LoopbackBind.socket(type: SOCK_STREAM))
                try #require(LoopbackBind.connect(client, port: port) == 0)
                #expect(write(client, request, request.utf8.count) == request.utf8.count)
                if resets { LoopbackBind.reset(client) } else { close(client) }
            }
        }
        let response = try #require(await boundedValue { await RawHTTPTestClient.send(RawHTTPTestClient.get("/", port: port), port: port) } ?? nil)
        #expect(response.status == 200)
        await shutDown(server)
    }

    @Test func anAnswerReachesAClientThatHasClosedItsSide() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let server = try makeServer(fixture)
        defer { server.stop() }
        let port = try await started(server)
        let received = await awaitBoundedValue { await HalfClosingClient.send(RawHTTPTestClient.get("/", port: port), port: port) }
        #expect(String(decoding: received ?? Data(), as: UTF8.self).contains("<h1>index</h1>"))
        await shutDown(server)
    }

    @Test func stopWhileStartingLeavesNoListener() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let stopper = OSAllocatedUnfairLock<StaticFileServer?>(initialState: nil)
        let resolver = try #require(StaticFilePathResolver(root: fixture.root))
        let server = StaticFileServer(resolver: resolver, injectsReloadScript: true) { _ in
            stopper.withLock { $0 }?.stop()
            return false
        }
        stopper.withLock { $0 = server }
        let remembered = try RememberedLoopbackPort()
        defer { remembered.reservation.release() }
        let port = remembered.reservation.port
        await #expect(throws: StaticServerError.bindFailed("stopped")) { try await started(server, port: port) }
        #expect(await awaitBounded { await server.waitUntilStopped() })
        #expect(!LoopbackListener.isAnswering(on: port))
        stopper.withLock { $0 = nil }
    }

    @Test func aStoppedServerCanBeStartedAgainButARunningOneCannot() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let server = try makeServer(fixture)
        defer { server.stop() }
        _ = try await started(server)
        await #expect(throws: StaticServerError.bindFailed("already started")) { try await started(server) }
        await shutDown(server)
        let port = try await started(server)
        let response = try #require(await boundedValue { await RawHTTPTestClient.send(RawHTTPTestClient.get("/", port: port), port: port) } ?? nil)
        #expect(response.status == 200)
        await shutDown(server)
    }

    @Test func requestCountCounts() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let server = try makeServer(fixture)
        defer { server.stop() }
        let port = try await started(server)
        for _ in 0..<3 {
            _ = await boundedValue { await RawHTTPTestClient.send(RawHTTPTestClient.get("/", port: port), port: port) }
        }
        #expect(server.stats.requestCount == 3)
        await shutDown(server)
    }

    @Test func sseClientReceivesReloadOnBroadcast() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let server = try makeServer(fixture)
        defer { server.stop() }
        let port = try await started(server)
        let stream = RawHTTPTestClient.stream(RawHTTPTestClient.get(ReloadScriptInjector.endpoint, port: port), port: port)
        let text = await boundedValue { () -> String in
            var received = ""
            var broadcast = false
            for await chunk in stream {
                received += String(decoding: chunk, as: UTF8.self)
                if !broadcast, received.contains(": connected") {
                    broadcast = true
                    server.broadcastReload()
                }
                if received.contains("data: reload\n\n") { break }
            }
            return received
        }
        #expect(text?.contains("text/event-stream") == true)
        #expect(text?.contains("data: reload\n\n") == true)
        #expect(server.stats.reloadClientCount == 1)
        await shutDown(server)
    }

    @Test func stopClosesSSEClients() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let server = try makeServer(fixture)
        defer { server.stop() }
        let port = try await started(server)
        let stream = RawHTTPTestClient.stream(RawHTTPTestClient.get(ReloadScriptInjector.endpoint, port: port), port: port)
        let reachedEOF = await awaitBounded {
            var stopped = false
            for await chunk in stream where !stopped && String(decoding: chunk, as: UTF8.self).contains(": connected") {
                stopped = true
                server.stop()
            }
        }
        #expect(reachedEOF)
        #expect(await awaitBounded { await server.waitUntilStopped() })
    }

    @Test(.enabled(if: NonLoopbackAddress.firstIPv4 != nil, "needs an en* IPv4 address"))
    func notReachableOnANonLoopbackAddress() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let server = try makeServer(fixture)
        defer { server.stop() }
        let port = try await started(server)
        let address = try #require(NonLoopbackAddress.firstIPv4)
        #expect(await boundedValue { await RawHTTPTestClient.canConnect(host: address, port: port) } == false)
        #expect(await boundedValue { await RawHTTPTestClient.canConnect(host: "127.0.0.1", port: port) } == true)
        await shutDown(server)
    }
}

/// Sends a request, closes its side, then reads to the end.
nonisolated enum HalfClosingClient {
    static func send(_ request: String, port: UInt16) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue(label: "HalfClosingClient").async {
                var received = Data()
                defer { continuation.resume(returning: received) }
                guard let client = LoopbackBind.socket(type: SOCK_STREAM) else { return }
                defer { close(client) }
                guard LoopbackBind.connect(client, port: port) == 0 else { return }
                _ = write(client, request, request.utf8.count)
                shutdown(client, SHUT_WR)
                var buffer = [UInt8](repeating: 0, count: 4096)
                while case let count = read(client, &buffer, buffer.count), count > 0 { received.append(contentsOf: buffer[..<count]) }
            }
        }
    }
}

nonisolated struct FSEventsDirectoryWatcherTests {
    @Test(.enabled(if: SlowTests.enabled, "slow: run with ./build.sh unit --full"))
    func reportsAFileWrittenUnderTheRoot() async throws {
        let fixture = try StaticServerFixture()
        defer { fixture.remove() }
        let root = try #require(StaticFilePathResolver.realPath(fixture.root.path))
        let watcher = FSEventsDirectoryWatcher(root: root)
        let (events, continuation) = AsyncStream<[String]>.makeStream()
        watcher.start { continuation.yield($0) }
        defer { watcher.stop() }
        try #require(watcher.isRunning, "FSEventStreamStart failed")
        let target = root + "/sub/fresh.html"
        let coversTarget: @Sendable ([String]) -> Bool = { batch in
            batch.contains { path in
                let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
                return target == trimmed || target.hasPrefix(trimmed + "/")
            }
        }
        try Data("changed".utf8).write(to: fixture.root.appendingPathComponent("sub/fresh.html"))
        let paths = await boundedValue { () -> [String] in
            for await batch in events where coversTarget(batch) {
                return batch
            }
            return []
        }
        #expect(paths.map(coversTarget) == true)
    }

    @Test func historyDoneSentinelIsIgnored() {
        let historyDone = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
        #expect(StaticChangeFilter.relevantPaths(["/r/site"], flags: [historyDone], root: "/r/site").isEmpty)
        #expect(
            StaticChangeFilter.relevantPaths(["/r/site", "/r/site/a.html"], flags: [historyDone, 0], root: "/r/site")
                == ["/r/site/a.html"])
    }
}

@MainActor
struct StaticReloadDebouncerTests {
    @Test func burstOfChangesFiresOnce() async {
        let clock = TestClock()
        let broadcaster = StaticReloadBroadcaster()
        let debouncer = StaticReloadDebouncer(clock: clock, broadcaster: broadcaster)
        debouncer.noteChange()
        debouncer.noteChange()
        debouncer.noteChange()
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .milliseconds(150))
        await debouncer.pending?.value
        #expect(broadcaster.changeCount == 1)
    }

    @Test func firesOnlyAfterTheQuietPeriod() async {
        let clock = TestClock()
        let broadcaster = StaticReloadBroadcaster()
        let debouncer = StaticReloadDebouncer(clock: clock, broadcaster: broadcaster)
        debouncer.noteChange()
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(149)) == 0)
        #expect(broadcaster.changeCount == 0)
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        await debouncer.pending?.value
        #expect(broadcaster.changeCount == 1)
        #expect(broadcaster.lastChangeAt == clock.now)
    }

    @Test func stopCancelsAPendingFire() async {
        let clock = TestClock()
        let broadcaster = StaticReloadBroadcaster()
        let debouncer = StaticReloadDebouncer(clock: clock, broadcaster: broadcaster)
        debouncer.noteChange()
        #expect(await clock.waitForSleepers(1))
        let pending = debouncer.pending
        debouncer.stop()
        await pending?.value
        #expect(broadcaster.changeCount == 0)
    }

    @Test func observersAndBroadcastBothFire() async {
        let clock = TestClock()
        let broadcaster = StaticReloadBroadcaster()
        var serverFired = 0
        var observerFired = 0
        broadcaster.onBroadcast = { serverFired += 1 }
        let id = broadcaster.addObserver { observerFired += 1 }
        let debouncer = StaticReloadDebouncer(clock: clock, broadcaster: broadcaster)
        debouncer.noteChange()
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .milliseconds(150))
        await debouncer.pending?.value
        #expect(serverFired == 1)
        #expect(observerFired == 1)
        broadcaster.removeObserver(id)
        #expect(broadcaster.observerCount == 0)
    }
}
