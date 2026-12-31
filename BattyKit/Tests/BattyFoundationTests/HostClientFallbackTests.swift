// HostClientFallbackTests.swift

@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattyHostTestSupport
import Darwin
import Foundation
import HostProtocol
import Testing

nonisolated struct HostClientFallbackTests {
    private static let ack = HostMessage.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 4242))

    private func statuses(_ client: HostClient) -> AsyncMailbox<HostClient.Status> {
        let box = AsyncMailbox<HostClient.Status>()
        client.observeStatus { box.put($0) }
        return box
    }

    private func connected(clock: TestClock = TestClock()) async throws -> (HostClient, TestFrameClient, AsyncMailbox<HostClient.Status>) {
        let opener = SocketPairOpener()
        let client = HostClient(opener: opener, clock: clock, helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current)
        let status = statuses(client)
        client.start()
        guard case .hello(let hello)? = await opener.helper.next() else { throw CancellationError() }
        #expect(hello.protocolVersion == HostProtocolVersion.current)
        opener.helper.send(Self.ack)
        _ = await status.next { if case .connected = $0 { true } else { false } }
        return (client, opener.helper, status)
    }

    static let inputs = HostSpawnInputs(tabID: UUID(), paneID: nil, sessionID: nil, commandOverride: nil, shell: "/bin/zsh", workingDirectory: "/tmp", baseEnvironment: [:], resourcesDirectory: nil, homeDirectory: "/Users/me", bundlePath: "/App.app", cursorBlink: true, termProgramVersion: "v")

    @MainActor
    static func fallsBackToExec(_ client: HostClient) -> Bool {
        HostBridgeFactory.helper(client).make(UUID(), inputs) == nil
    }

    @Test func mismatchedVersionReportsMismatchWithoutCrash() async throws {
        let opener = SocketPairOpener()
        let client = HostClient(opener: opener, helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current + 1)
        let status = statuses(client)
        client.start()
        guard case .hello(let hello)? = await opener.helper.next() else {
            Issue.record("no hello")
            return
        }
        #expect(hello.protocolVersion == HostProtocolVersion.current + 1)
        opener.helper.send(.error(HostErrorReply(code: .protocolMismatch, message: "v1 helper")))
        opener.helper.close()
        let mismatch = await status.next { if case .versionMismatch = $0 { true } else { false } }
        #expect(mismatch == .versionMismatch(helper: nil, app: HostProtocolVersion.current + 1))
        #expect(await Self.fallsBackToExec(client))
    }

    @Test func eofMovesToUnavailableAndFailsTransports() async throws {
        let (client, helper, status) = try await connected()
        let transport = HostSocketTransport(client: client)
        let events = AsyncMailbox<TransportEvent>()
        transport.attach(sessionID: UUID(), events: { events.put($0) })
        _ = await helper.next()
        helper.close()
        let lost = await status.next { if case .unavailable = $0 { true } else { false } }
        #expect(lost != nil)
        guard case .failed? = await events.next() else {
            Issue.record("the transport should fail")
            return
        }
        #expect(await Self.fallsBackToExec(client))
    }
}
