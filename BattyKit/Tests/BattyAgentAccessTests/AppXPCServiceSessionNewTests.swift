// AppXPCServiceSessionNewTests.swift

@testable import BattyHostTestSupport
import AppKit
import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// `batty new` (#1140).
@MainActor
struct AppXPCServiceSessionNewTests {
    let testDefaults = TestDefaults()

    /// A store as after a launch that restored one Session at `path`.
    private func restoredStore(path: String, sessionID: UUID) -> AppStateStore {
        let paneID = UUID(), tabID = UUID()
        return AppStateStore(preferences: testDefaults.defaults, layoutSnapshot: HostLayoutSnapshot(windows: [
            HostLayoutSnapshot.Window(id: UUID(), frame: nil, sessions: [
                HostLayoutSnapshot.Session(
                    id: sessionID, title: "Old", titleOverride: true, colorIndex: 0, colorOverride: false, notificationsMuted: false,
                    isPaneListExpanded: false, focusedPaneID: paneID,
                    layout: .pane(HostLayoutSnapshot.Pane(id: paneID, isHidden: false, activeTabID: tabID, tabs: [HostLayoutSnapshot.Tab(id: tabID, workingDirectory: path)]))),
            ], selectedSessionID: nil),
        ]))
    }

    private func service(_ store: AppStateStore, clock: TestClock = TestClock(), uptime: @escaping @Sendable () -> UInt64 = { 0 }, windowReady: @escaping @MainActor @Sendable (AppStateStore) async -> Void = { _ in }) -> AppXPCService {
        AppXPCService(store: { store }, clock: clock, uptime: uptime, windowReady: windowReady)
    }

    private func open(_ path: String, on service: AppXPCService, startBy: UInt64? = nil) async throws -> XPCResponse {
        let request = try JSONEncoder().encode(XPCRequest(verb: XPCVerb.sessionNew, payload: try JSONEncoder().encode(SessionNewRequest(path: path)), startBy: startBy))
        let reply: Data = await withCheckedContinuation { continuation in
            service.perform(request, connectionID: nil) { continuation.resume(returning: $0) }
        }
        return try JSONDecoder().decode(XPCResponse.self, from: reply)
    }

    private func reply(_ response: XPCResponse) throws -> SessionNewReply {
        try JSONDecoder().decode(SessionNewReply.self, from: try #require(response.payload, "\(response.error ?? "")"))
    }

    private func sessions(_ store: AppStateStore) -> [SessionRuntime] { store.windows.flatMap(\.sessions) }

    @Test func itOpensTheFolderAndRepliesWithThatSession() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        let before = Set(sessions(store).map(\.id))
        let reply = try reply(await open("/tmp", on: service(store)))
        let new = try #require(sessions(store).first { !before.contains($0.id) })
        #expect(sessions(store).count == before.count + 1)
        #expect(reply == SessionNewReply(sessionID: new.id, paneID: new.tree.focusedPaneID))
        #expect(new.focusedPaneAnyKind.tabs.first?.workingDirectory == "/tmp")
        #expect(store.windows.first?.selectedSessionID == new.id)
    }

    @Test func itNeverReturnsARestoredSessionInTheSameFolder() async throws {
        let old = UUID()
        let store = restoredStore(path: "/tmp", sessionID: old)
        #expect(sessions(store).map(\.id) == [old], "precondition")
        let reply = try reply(await open("/tmp", on: service(store)))
        #expect(reply.sessionID != old)
        #expect(sessions(store).map(\.id) == [old, reply.sessionID])
        #expect(sessions(store).first?.focusedPaneAnyKind.tabs.count == 1)
    }

    @Test func twoRequestsForOneFolderGetTheirOwnSessions() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        let service = service(store)
        async let first = open("/tmp", on: service)
        async let second = open("/tmp", on: service)
        let ids = [try reply(try await first).sessionID, try reply(try await second).sessionID]
        #expect(Set(ids).count == 2)
        #expect(Set(ids).isSubset(of: sessions(store).map(\.id)))
    }

    @Test func itWaitsForTheFirstWindow() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        let before = sessions(store).count
        let gate = AsyncGate()
        let answer = Task { try await open("/tmp", on: service(store, windowReady: { _ in await gate.enterAndWait() })) }
        await gate.waitUntilEntered()
        #expect(sessions(store).count == before)
        gate.open()
        _ = try reply(await answer.value)
        #expect(sessions(store).count == before + 1)
    }

    @Test func aRequestThatExpiresWhileWaitingForTheWindowOpensNothing() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        let before = sessions(store).count
        let clock = TestClock()
        let gate = AsyncGate()
        let service = service(store, clock: clock, windowReady: { _ in await gate.enterAndWait() })
        let answer = Task { try await open("/tmp", on: service, startBy: 15_000_000_000) }
        await gate.waitUntilEntered()
        await clock.waitForSleepers(1)
        await clock.advance(by: .seconds(15))
        #expect(try await answer.value.error == XPCNotStartedSignal.busy)
        gate.open()
        // A second request gets its turn after the first one's.
        let other = try await open("/nonexistent", on: service)
        #expect(!other.ok)
        #expect(sessions(store).count == before)
    }

    @Test(arguments: ["/nonexistent/folder", "/etc/hosts", "tmp"])
    func aMissingFolderIsRefused(_ path: String) async throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        let before = sessions(store).count
        #expect(try await open(path, on: service(store)).error == "not a directory: \(path)")
        #expect(sessions(store).count == before)
    }

    @Test func itBringsTheWindowForward() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        var activated: [WindowID] = []
        store.windowActivationObserver = { activated.append($0.id) }
        _ = try reply(await open("/tmp", on: service(store)))
        #expect(activated == [try #require(store.windows.first?.id)])
    }

    @Test func registeringAWindowResumesTheWaiters() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        let windowID = try #require(store.windows.first?.id)
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        var isReady = false
        let waiter = Task { @MainActor in
            await store.contentWindowRegistered()
            isReady = true
        }
        // Runs after the waiter's first turn.
        await Task { @MainActor in }.value
        #expect(!isReady)
        store.registerNSWindow(window, for: windowID)
        await waiter.value
        #expect(isReady)
        await store.contentWindowRegistered() // at once, now that one is there
    }
}
