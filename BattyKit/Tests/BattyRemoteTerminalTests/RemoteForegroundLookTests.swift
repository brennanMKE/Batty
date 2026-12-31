// RemoteForegroundLookTests.swift

@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// The one look at the program in front of a remote terminal (#1331).
@MainActor
struct RemoteForegroundLookTests {
    private static func event(_ state: ProcessRunState, _ process: ProcessDetail? = nil) throws -> RemoteDataEvent {
        .snapshot(seq: 1, json: try RemoteDataFixtures.json(encoding: BelfryProtocol.ProcessSnapshot(
            runState: state, pid: 42, process: process, sampledAt: RemoteDataFixtures.processSampledAt)))
    }

    private static func activity(_ name: String, _ commandLine: String?, truncated: Bool? = nil) throws -> ForegroundActivity? {
        RemoteForegroundLook.activity(try event(.running, RemoteDataFixtures.processDetail(name: name, commandLine: commandLine, commandLineTruncated: truncated)))
    }

    @Test func aSnapshotGoesThroughTheRule() throws {
        #expect(try Self.activity("zsh", "-zsh") == .idle)
        #expect(try Self.activity("bash", "bash --login -i") == .idle)
        #expect(try Self.activity("zsh", "zsh -l -c make test") == .running(program: "zsh"))
        #expect(try Self.activity("vim", "vim notes") == .running(program: "vim"))
        #expect(try Self.activity("zsh", "-zsh", truncated: true) == .unknown)
        #expect(try Self.activity("zsh", nil) == .unknown)
        #expect(RemoteForegroundLook.activity(try Self.event(.permissionDenied)) == .running(program: nil))
    }

    @Test func everythingElseIsUnknown() throws {
        let error = RemoteDataFixtures.error(.unreachable)
        let shell = RemoteDataFixtures.processDetail(name: "zsh", commandLine: "-zsh")
        let events: [RemoteDataEvent] = [
            try Self.event(.running), try Self.event(.noForeground), try Self.event(.exited, shell), try Self.event(.waiting, shell),
            try Self.event(ProcessRunState(rawValue: "new"), shell), .snapshot(seq: 1, json: Data("{".utf8)), .events(seq: 1, json: Data(), droppedHere: 0),
            .interrupted(error, attempt: 1, retrying: true), .notPermitted(error), .needsUser(error), .ended(error),
        ]
        for event in events { #expect(RemoteForegroundLook.activity(event) == .unknown, "\(event)") }
        #expect(RemoteForegroundLook.activity(.opened(DataOpened(service: "processes", version: 1))) == nil, "the answer is still to come")
    }

    @Test func aClosedGateIsUnknown() async {
        #expect(await RemoteForegroundLook(data: FakeRemoteData(gateOpen: false), server: RemoteDataFixtures.server, terminalID: "t1").result() == .unknown)
    }

    @Test(arguments: [true, false])
    func itCancelsAfterTheFirstSnapshot(beforeSubscribeReturns: Bool) async throws {
        let data = FakeRemoteData()
        let first = try Self.event(.running, RemoteDataFixtures.processDetail(name: "vim", commandLine: "vim"))
        if beforeSubscribeReturns { data.onSubscribe = { $0.send(first) } }
        let look = RemoteForegroundLook(data: data, server: RemoteDataFixtures.server, terminalID: "t1")
        let subscription = try #require(data.subscriptions.first)
        if !beforeSubscribeReturns {
            #expect(subscription.cancelCount == 0)
            subscription.send(first)
        }
        #expect(subscription.cancelCount == 1)
        subscription.send(try Self.event(.running, RemoteDataFixtures.processDetail(name: "zsh", commandLine: "-zsh")))
        look.cancel()
        #expect(await look.result() == .running(program: "vim"))
        #expect(subscription.cancelCount == 1)
    }

    /// Equal opens share one subscription, whose last snapshot can be old.
    @Test func noOtherSubscriptionHasTheSameOpen() throws {
        let opens = (0..<20).map { _ in RemoteForegroundLook.open(terminalID: "t1") }
        for (index, open) in opens.enumerated() {
            #expect(!opens[..<index].contains(open))
            let params = try #require(open.params).decode(ProcessParams.self)
            #expect(params.target == .terminal(id: "t1"))
            #expect(ProcessesService.intervalRange.contains(try #require(params.interval)))
        }
    }
}
