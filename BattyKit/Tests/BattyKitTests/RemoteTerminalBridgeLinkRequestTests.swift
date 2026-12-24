// RemoteTerminalBridgeLinkRequestTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct RemoteTerminalBridgeLinkRequestTests {
    final class Harness: @unchecked Sendable {
        let channel = FakeRemoteChannel()
        let sink = RecordingRemoteSink()
        let requests = AsyncMailbox<RemoteLinkRequest>()
        let bridge: RemoteTerminalBridge

        init(role: TerminalRole = .controller) {
            let requests = requests
            bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeTests.server, request: .attach(terminalID: "t1", role: role),
                                          channel: channel, clock: TestClock(), onLinkRequest: { requests.put($0) })
            bridge.setSink(sink)
        }

        func start() async throws -> FakeRemoteChannel.Open {
            bridge.start()
            bridge.handleResize(RemoteTerminalBridgeTests.grid)
            let open = try #require(await channel.opens.next())
            await bridge.pendingAttach?.value
            return open
        }

        func live() async throws -> FakeRemoteChannel.Open {
            let open = try await start()
            open.events(.frame(.replayEnd))
            return open
        }
    }

    static func request(_ id: String = "r1", token: String = ClientRequestToken.open, url: String = "https://example.com/a") -> StreamFrame {
        .clientRequest(ClientRequest(id: id, token: token, url: url))
    }

    static func replies(_ handle: FakeRemoteHandle) -> [ClientRequestReply] {
        handle.sent.buffered.compactMap { if case .clientReply(let reply) = $0 { reply } else { nil } }
    }

    @Test func controllerAttachAcceptsOpen1() async throws {
        let open = try await Harness().start()
        #expect(open.advertisement?.accepts.contains("open/1") == true)
        #expect(open.advertisement?.app?.hasPrefix("Batty/") == true)
    }

    @Test func reconnectAsControllerAcceptsOpen1Again() async throws {
        let harness = Harness()
        _ = try await harness.live()
        harness.bridge.reattach(role: .controller)
        let second = try #require(await harness.channel.opens.next())
        #expect(second.advertisement?.accepts.contains("open/1") == true)
    }

    @Test func observerAttachAcceptsNothing() async throws {
        let open = try await Harness(role: .observer).start()
        #expect(open.advertisement == nil)
    }

    @Test func requestOnALiveControllerReachesTheHandler() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(Self.request()))
        let request = try #require(await harness.requests.next())
        #expect(request.id == "r1")
        #expect(request.url.absoluteString == "https://example.com/a")
        #expect(Self.replies(open.handle).isEmpty)
    }

    @Test func requestOnAnObserverIsDeclined() async throws {
        let harness = Harness(role: .observer)
        let open = try await harness.live()
        open.events(.frame(Self.request()))
        #expect(Self.replies(open.handle) == [ClientRequestReply(id: "r1", answer: .declined)])
        #expect(harness.requests.buffered.isEmpty)
    }

    @Test func unknownTokenIsUnsupported() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(Self.request(token: "show/1")))
        #expect(Self.replies(open.handle) == [ClientRequestReply(id: "r1", answer: .unsupported)])
        #expect(harness.requests.buffered.isEmpty)
    }

    @Test func secondRequestWhilePendingIsDeclined() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(Self.request("r1")))
        open.events(.frame(Self.request("r2")))
        #expect(Self.replies(open.handle) == [ClientRequestReply(id: "r2", answer: .declined)])
        #expect(harness.requests.buffered.map(\.id) == ["r1"])
    }

    @Test(arguments: ["file:///etc/hosts", "javascript:alert(1)", "https://user@evil.example/", "https://example.com/a b"])
    func invalidURLIsDeclinedWithoutTheHandler(url: String) async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(Self.request(url: url)))
        #expect(Self.replies(open.handle) == [ClientRequestReply(id: "r1", answer: .declined)])
        #expect(harness.requests.buffered.isEmpty)
    }

    @Test func answerSendsOneFrameWithTheRequestID() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(Self.request()))
        harness.bridge.answerLinkRequest("r1", .opened)
        harness.bridge.answerLinkRequest("r1", .declined)
        #expect(Self.replies(open.handle) == [ClientRequestReply(id: "r1", answer: .opened)])
    }

    @Test func answerForAStaleIDSendsNothing() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(Self.request("r1")))
        harness.bridge.answerLinkRequest("other", .opened)
        #expect(Self.replies(open.handle).isEmpty)
    }

    @Test func closeWithAPendingRequestSendsDeclined() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(Self.request()))
        harness.bridge.close()
        #expect(Self.replies(open.handle) == [ClientRequestReply(id: "r1", answer: .declined)])
        harness.bridge.answerLinkRequest("r1", .opened)
        #expect(Self.replies(open.handle).count == 1)
    }

    @Test func reattachWithAPendingRequestDeclinesOnTheOldStream() async throws {
        let harness = Harness()
        let first = try await harness.live()
        first.events(.frame(Self.request()))
        harness.bridge.reattach(role: .controller)
        let second = try #require(await harness.channel.opens.next())
        #expect(Self.replies(first.handle) == [ClientRequestReply(id: "r1", answer: .declined)])
        harness.bridge.answerLinkRequest("r1", .opened)
        #expect(Self.replies(second.handle).isEmpty)
    }
}
