// RemoteTerminalBridgeShowTests.swift

import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

/// The first showing of a restored Tab that listened in control: its stream
/// stays, and a second one brings the history (#1253).
nonisolated struct RemoteTerminalBridgeShowTests {
    typealias Base = RemoteTerminalBridgeFixtures
    typealias Harness = RemoteTerminalBridgeListenTests.Harness
    typealias Requests = RemoteTerminalBridgeProgramRequestFixtures.Frames

    /// A Tab that listened to `heard`, printed from offset 0 on, and is shown
    /// now. Returns its own stream and the one for the history.
    private func shown(_ heard: Data = Data(), _ harness: Harness) async throws -> (own: FakeRemoteChannel.Open, history: FakeRemoteChannel.Open) {
        let own = try await harness.listening()
        if !heard.isEmpty { own.events(.frame(.output(heard))) }
        harness.show()
        return (own, try await harness.nextOpen())
    }

    private func shown(_ heard: String, _ harness: Harness) async throws -> (own: FakeRemoteChannel.Open, history: FakeRemoteChannel.Open) {
        try await shown(Data(heard.utf8), harness)
    }

    /// All that reached the surface, in order.
    private func drawn(_ harness: Harness) -> Data {
        harness.sink.calls.reduce(into: Data()) { all, call in
            switch call {
            case .receive(let data), .replay(let data), .unseenReplay(let data, _): all.append(data)
            case .discard, .finish, .wait: break
            }
        }
    }

    /// The alerts the surface tells of: a quiet replay's stay quiet. The Tab takes only the bells from it.
    private func rungBySurface(_ harness: Harness) -> [TerminalAlert] {
        var scanner = TerminalAlertScanner()
        var alerts: [TerminalAlert] = []
        for call in harness.sink.calls {
            switch call {
            case .replay(let data): scanner.feed(data) { _, _ in }
            case .receive(let data): scanner.feed(data) { alert, _ in alerts.append(alert) }
            case .unseenReplay: Issue.record("the history isn't quiet")
            case .discard, .finish, .wait: break
            }
        }
        return alerts
    }

    private func resizes(_ open: FakeRemoteChannel.Open) -> [StreamFrame] {
        open.handle.sent.buffered.filter { if case .resize = $0 { true } else { false } }
    }

    private func output(_ text: String) -> GatewayStreamEvent { .frame(.output(Data(text.utf8))) }

    // MARK: - Control and requests

    @Test func theStreamStaysAndAnObserverFetchesTheHistory() async throws {
        let harness = Harness()
        let (own, history) = try await shown("$ ", harness)
        #expect(history.role == .observer)
        #expect(!history.ifUncontrolled)
        #expect(history.since == 0)
        #expect(history.advertisement == nil)
        #expect(own.handle.closed.buffered.isEmpty)
        history.replay("$ ")
        #expect(own.handle.closed.buffered.isEmpty)
        #expect(history.handle.closed.buffered == [true])
        #expect(history.handle.sent.buffered.isEmpty)
        #expect(harness.sink.calls == [.discard, .replay(Data("$ ".utf8))])
        #expect(harness.channel.opens.buffered.isEmpty)
        own.events(output("ls"))
        #expect(harness.sink.calls.last == .receive(Data("ls".utf8)))
    }

    @Test func anOpenQuestionSurvivesTheShowing() async throws {
        let harness = Harness()
        let own = try await harness.listening("$ ")
        for id in ["r1", "r2"] {
            own.events(.frame(Requests.request(id)))
            own.events(.frame(Requests.proceed(id)))
        }
        var keys: [UUID] = []
        for _ in 0..<2 {
            guard case .ready(let request)? = await harness.requests.next() else { throw Missing() }
            keys.append(request.key)
        }
        // One is being asked, and the other hasn't reached the main actor.
        #expect(harness.bridge.claimProgramRequest(keys[0]))
        own.events(.frame(RemoteTerminalBridgeLinkRequestTests.request("link")))
        harness.show()
        let history = try await harness.nextOpen()
        #expect(harness.bridge.claimProgramRequest(keys[1]))
        history.replay("$ ")
        #expect(harness.requests.buffered.isEmpty)
        for key in keys { harness.bridge.answerProgramRequest(key, Data("{}".utf8)) }
        harness.bridge.answerLinkRequest("link", .opened)
        #expect(RemoteTerminalBridgeLinkRequestFixtures.replies(own.handle).map(\.answer) == [.received, .received, .done, .done, .opened])
    }

    private struct Missing: Error {}

    /// Asked while the Tab isn't shown, and the 100 s end before the showing,
    /// while the history loads, while it is drawn, or after that.
    @Test(arguments: ["listening", "loading", "drawing", "shown"])
    func waitingIsSentWhateverTheShowingDoes(_ moment: String) async throws {
        let harness = Harness()
        let own = try await harness.listening("$ ")
        own.events(.frame(Requests.request("r1")))
        own.events(.frame(Requests.proceed("r1")))
        guard case .ready(let request)? = await harness.requests.next() else { throw Missing() }
        #expect(harness.bridge.claimProgramRequest(request.key))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: RemoteProgramRequestInbox.answerLimit - .seconds(1)) == 0)
        var hasSize = false
        /// The one answer, which has to come at this moment.
        func waits() async throws {
            #expect(await harness.clock.advance(by: .seconds(1)) == 1)
            while let frame = await own.handle.sent.next() {
                if frame == .resize(Base.grid) { hasSize = true }
                guard case .clientReply(let reply) = frame, reply.answer == .done else { continue }
                #expect(reply.id == "r1")
                #expect(try ChannelAnswer.decode(Data(try #require(reply.body).utf8)).status == .waiting)
                return
            }
            throw Missing()
        }
        if moment == "listening" { try await waits() }
        harness.show()
        let history = try await harness.nextOpen()
        if moment == "loading" { try await waits() }
        if moment == "drawing" {
            let (drawing, go) = (AsyncMailbox<Void>(), DispatchSemaphore(value: 0))
            harness.sink.onReplay = { _ in
                drawing.put(())
                go.wait()
            }
            DispatchQueue.global().async { history.replay("$ ") }
            _ = await drawing.next()
            try await waits()
            go.signal()
        } else {
            history.replay("$ ")
        }
        if moment == "shown" { try await waits() }
        // Nothing more is sent for it, and the Tab is drawn on the same stream.
        harness.bridge.answerProgramRequest(request.key, Data("{}".utf8))
        if !hasSize { #expect(await own.handle.sent.next { $0 == .resize(Base.grid) } != nil) }
        #expect(!own.handle.sent.buffered.contains { if case .clientReply = $0 { true } else { false } })
        #expect(harness.requests.buffered.isEmpty)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func aRequestDuringTheShowingIsTaken() async throws {
        let harness = Harness()
        let (own, history) = try await shown("$ ", harness)
        own.events(.frame(Requests.request("r1")))
        history.replay("$ ")
        own.events(.frame(Requests.proceed("r1")))
        guard case .ready(let request)? = await harness.requests.next() else { throw Missing() }
        #expect(harness.bridge.claimProgramRequest(request.key))
    }

    @Test func controlIsNeverReleased() async throws {
        let controls = RemoteControlRegistry()
        let harness = Harness(controls: controls)
        let (_, history) = try await shown("$ ", harness)
        let claim = RemoteControlClaim(pin: Base.server.pin, terminalID: "t1", restoring: false)
        #expect(harness.bridge.controlClaim == claim)
        history.replay("$ ")
        #expect(harness.bridge.controlClaim == claim)
        #expect(harness.states.buffered.map(\.connection) == [.live(.controller)])
        #expect(harness.bridge.persistedRecord?.role == .controller)
    }

    /// Another program's terminal, which the user allowed the Tab (#1234).
    @Test func anAgreedTabKeepsItsStreamToo() async throws {
        let harness = Harness([RemoteAgreedTabTests.theirs()], isAgreed: true)
        let (own, history) = try await shown("$ ", harness)
        #expect(history.role == .observer)
        history.replay("$ ")
        #expect(own.handle.closed.buffered.isEmpty)
        #expect(harness.sink.calls == [.discard, .replay(Data("$ ".utf8))])
        #expect(resizes(own) == [.resize(Base.grid)])
        #expect(harness.bridge.persistedRecord?.agreed == true)
        #expect(harness.bridge.persistedRecord?.role == .controller)
    }

    @Test func aTabThatOnlyObservesOpensOneNewStream() async throws {
        let harness = Harness([RemoteTerminalBridgeListenTests.elsewhere])
        let own = try await harness.listening("$ ")
        harness.show()
        let next = try await harness.nextOpen()
        #expect(own.handle.closed.buffered == [true])
        next.replay("$ ")
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.connection == .live(.observer))
    }

    // MARK: - The size

    @Test func theSizeIsSentAfterDrawing() async throws {
        let harness = Harness()
        let (own, history) = try await shown("$ ", harness)
        own.events(output("a"))
        harness.show()
        let larger = TerminalGrid(columns: 120, rows: 40, pixelWidth: 960, pixelHeight: 800)
        harness.bridge.handleResize(larger)
        #expect(own.handle.sent.buffered.isEmpty)
        let sentWhileDrawing = AsyncMailbox<Int>()
        harness.sink.onReplay = { _ in sentWhileDrawing.put(own.handle.sent.buffered.count) }
        harness.sink.onReceive = { _ in sentWhileDrawing.put(own.handle.sent.buffered.count) }
        history.replay("$ ")
        #expect(sentWhileDrawing.buffered == [0, 0])
        #expect(own.handle.sent.buffered == [.resize(larger)])
        harness.show()
        #expect(own.handle.sent.buffered == [.resize(larger), .resize(Base.grid)])
    }

    @Test func typingDuringTheShowingIsSent() async throws {
        let harness = Harness()
        let (own, history) = try await shown("$ ", harness)
        harness.bridge.handleWrite(Data("ls\r".utf8))
        #expect(own.handle.sent.buffered == [.sequencedInput(seq: 1, Data("ls\r".utf8))])
        history.replay("$ ")
        #expect(harness.bridge.snapshot.lostInput == nil)
    }

    // MARK: - The join

    /// Text, colors, a title, both kinds of alert, and characters of two, three and four bytes.
    static let printed = Data("a\u{07}é\u{1B}[31m世\u{1B}]9;ab\u{07}\u{1B}[0m😀\u{1B}]0;t\u{1B}\\\r\n\u{07}z".utf8)

    /// The terminal prints `printed`. The Tab is shown when it has heard some
    /// of it, the history ends somewhere, and its own stream has come somewhere
    /// else by then: every byte is drawn once, and every alert rings once.
    @Test func outputDuringTheShowingIsDrawnOnce() async throws {
        let all = Self.printed
        var expected: [TerminalAlert] = []
        var scanner = TerminalAlertScanner()
        scanner.feed(all) { alert, _ in expected.append(alert) }
        #expect(expected == [.bell, .notification(title: "", body: "ab"), .bell])
        // Nothing heard; inside é; inside a color; inside a notification.
        for start in [0, 3, 6, 15] {
            for end in start...all.count {
                for arrived in Set([start, max(start, end - 1), end, min(all.count, end + 1), all.count]) {
                    let place = Comment(rawValue: "shown at \(start), history to \(end), own stream at \(arrived)")
                    let harness = Harness()
                    let own = try await harness.listening()
                    var rung: [TerminalAlert] = []
                    func arrive(_ range: Range<Int>) {
                        // A byte at a time, so no two alerts are merged.
                        for index in range {
                            own.events(.frame(.output(all.subdata(in: index..<index + 1))))
                            rung += harness.bridge.takeAlerts()
                        }
                    }
                    arrive(0..<start)
                    harness.show()
                    let history = try await harness.nextOpen()
                    arrive(start..<arrived)
                    history.events(.frame(.replayPosition(ReplayPosition(start: 0, end: UInt64(end), truncated: false, droppedBytes: 0))))
                    history.events(.frame(.replay(all.prefix(end))))
                    history.events(.frame(.replayEnd))
                    let merged = harness.bridge.takeAlerts()
                    arrive(arrived..<all.count)
                    #expect(drawn(harness) == all, place)
                    let onSurface = rungBySurface(harness)
                    var unheard: [TerminalAlert] = []
                    var from = TerminalAlertScanner()
                    from.feed(all.prefix(start)) { _, _ in }
                    from.feed(all.subdata(in: start..<end)) { alert, _ in unheard.append(alert) }
                    // One bell stands for those in the history; the surface rings the later ones.
                    let isBell = { (alert: TerminalAlert) in alert == .bell }
                    #expect(merged.count(where: isBell) == (unheard.contains(.bell) ? 1 : 0), place)
                    #expect((rung + unheard + onSurface).count(where: isBell) == 2, place)
                    // The notification comes from the bridge, whichever stream had it.
                    #expect((rung + merged).filter { !isBell($0) } == [.notification(title: "", body: "ab")], place)
                    #expect(harness.channel.opens.buffered.isEmpty, place)
                    // The next stream goes on where this one ended.
                    let next = try await harness.reopened(own)
                    #expect(next.since == UInt64(all.count), place)
                }
            }
        }
    }

    /// The same in one piece each, cut at every pair of bytes.
    @Test func theJoinIsExactAtEveryByte() {
        let all = Self.printed
        for first in [0, 4] {
            for start in first...all.count {
                for end in start...all.count {
                    for arrived in start...all.count {
                        var showing = RemoteShowing(id: 1, start: UInt64(start))
                        let fits = showing.wait(all.subdata(in: start..<arrived))
                        showing.startReplay(at: ReplayPosition(start: UInt64(first), end: UInt64(end), truncated: first > 0, droppedBytes: UInt64(first)))
                        showing.addReplay(all.subdata(in: first..<end))
                        guard fits, let join = showing.join() else {
                            Issue.record("no join for \(first), \(start), \(end), \(arrived)")
                            return
                        }
                        let rest = all.dropFirst(arrived).dropFirst(Int(join.overlap))
                        guard join.replay + join.after + rest == all.dropFirst(first), join.unheard == all.subdata(in: start..<end) else {
                            Issue.record("a wrong join for \(first), \(start), \(end), \(arrived)")
                            return
                        }
                    }
                }
            }
        }
    }

    @Test func outputBeforeTheReplaysEndIsSkipped() async throws {
        let harness = Harness()
        let (own, history) = try await shown("ab", harness)
        history.replay("abcdef")
        for text in ["cd", "efg", "h"] { own.events(output(text)) }
        #expect(harness.sink.calls == [.discard, .replay(Data("abcdef".utf8)), .receive(Data("g".utf8)), .receive(Data("h".utf8))])
    }

    @Test func aBellAroundTheEndRingsOnce() async throws {
        for end in 2...4 {
            let harness = Harness()
            let (own, history) = try await shown("a", harness)
            own.events(output("b\u{07}c"))
            history.replay(String("ab\u{07}c".prefix(end)))
            #expect((harness.bridge.takeAlerts() + rungBySurface(harness)) == [.bell])
        }
    }

    @Test func theFirstShowingRunsNoOldCopy() async throws {
        let harness = Harness()
        let copy = "\u{1B}]52;c;b2xk\u{07}"
        // One from before the Tab listened and one that it heard.
        let own = try await harness.listening("a" + copy)
        own.events(output("b" + copy))
        harness.show()
        let history = try await harness.nextOpen()
        history.replay("a" + copy + "b" + copy)
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])
        own.events(output(copy))
        #expect(harness.sink.calls.last == .receive(Data(copy.utf8)))
    }

    /// The history ends at every byte, the Tab's own stream anywhere.
    @Test func aCopyAcrossTheEndOfTheHistoryRunsOnce() async throws {
        let copy = Data("\u{1B}]52;c;b2xk\u{07}".utf8)
        let all = Data("a".utf8) + copy + Data("b\u{07}".utf8)
        for end in 0...all.count {
            for arrived in 0...all.count {
                let harness = Harness()
                let (own, history) = try await shown("", harness)
                own.events(.frame(.output(Data(all.prefix(arrived)))))
                history.replay(String(decoding: all.prefix(end), as: UTF8.self))
                own.events(.frame(.output(Data(all.dropFirst(arrived)))))
                let expected = end < 1 + copy.count ? all : Data("ab\u{07}".utf8)
                #expect(drawn(harness) == expected, "history to \(end), own stream at \(arrived)")
            }
        }
    }

    /// Output that comes while the history is drawn goes behind it.
    @Test func outputWhileDrawingKeepsItsPlace() async throws {
        let harness = Harness()
        let (own, history) = try await shown("a", harness)
        own.events(output("b"))
        harness.sink.onReplay = { _ in own.events(.frame(.output(Data("c".utf8)))) }
        history.replay("a")
        #expect(harness.sink.calls == [.discard, .replay(Data("a".utf8)), .receive(Data("b".utf8)), .receive(Data("c".utf8))])
    }

    /// The program set its modes long ago, and the server's buffer lost them. It
    /// changes one more while the Tab is shown; the cut goes through that.
    @Test func modesAreRestored() async throws {
        let heard = Data(String(repeating: "x", count: 40).utf8)
        let later = Data("\u{1B}[?1hé".utf8)
        for end in 0...later.count {
            for arrived in 0...later.count {
                let harness = Harness(savedModes: RemoteTerminalBridgeListenTests.modes(at: 500))
                let own = try await harness.listening(String(decoding: heard, as: UTF8.self), start: 500)
                harness.show()
                let history = try await harness.nextOpen()
                own.events(.frame(.output(later.prefix(arrived))))
                let body = heard.suffix(30) + later.prefix(end)
                history.events(.frame(.replayPosition(ReplayPosition(start: 510, end: UInt64(540 + end), truncated: true, droppedBytes: 510))))
                history.events(.frame(.replay(Data(body))))
                history.events(.frame(.replayEnd))
                own.events(.frame(.output(Data(later.dropFirst(arrived)))))
                var surface = OutputModeTracker()
                surface.feed(drawn(harness))
                #expect(surface.modes == [2004: true, 1: true], "\(end), \(arrived)")
                // Put in between two characters or sequences, never inside one.
                let text = String(decoding: drawn(harness), as: UTF8.self)
                #expect(text.replacingOccurrences(of: "\u{1B}[?2004h", with: "").replacingOccurrences(of: "\u{1B}[?1h", with: "") == String(repeating: "x", count: 30) + "é", "\(end), \(arrived)")
                #expect(harness.bridge.persistedModes.map { OutputModeTracker($0).modes } == [2004: true, 1: true])
            }
        }
    }

    // MARK: - In doubt, a new stream draws everything

    /// The Tab's stream goes, as at the first showing without this, and a new
    /// one takes control and draws `text` once.
    private func expectNewStream(_ harness: Harness, own: FakeRemoteChannel.Open, history: FakeRemoteChannel.Open, draws text: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(own.handle.closed.buffered == [true], sourceLocation: sourceLocation)
        #expect(history.handle.closed.buffered == [true], sourceLocation: sourceLocation)
        #expect(harness.sink.calls.isEmpty, sourceLocation: sourceLocation)
        let next = try await harness.nextOpen()
        #expect(next.role == .controller && next.ifUncontrolled && next.since == 0, sourceLocation: sourceLocation)
        // Late frames of both streams change nothing.
        history.replay("late")
        own.events(output("late"))
        next.replay(text)
        #expect(harness.sink.calls == [.discard, .replay(Data(text.utf8))], sourceLocation: sourceLocation)
        #expect(own.handle.sent.buffered.isEmpty, sourceLocation: sourceLocation)
        #expect(next.handle.sent.buffered == [.resize(Base.grid)], sourceLocation: sourceLocation)
        #expect(harness.connection == .live(.controller), sourceLocation: sourceLocation)
        #expect(harness.channel.opens.buffered.isEmpty, sourceLocation: sourceLocation)
    }

    @Test func aRefusedObserverReattaches() async throws {
        let harness = Harness()
        let (own, history) = try await shown("a", harness)
        own.events(output("b\u{07}"))
        history.events(.ended(.refused("too many observers"), terminal: nil))
        // The new stream draws it as old output, so it rings now.
        #expect(harness.bridge.takeAlerts() == [.bell])
        try await expectNewStream(harness, own: own, history: history, draws: "ab\u{07}c")
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    @Test func noPositionReattaches() async throws {
        let harness = Harness()
        let (own, history) = try await shown("a", harness)
        history.events(.frame(.replay(Data("a".utf8))))
        history.events(.frame(.replayEnd))
        try await expectNewStream(harness, own: own, history: history, draws: "a")
    }

    /// The Tab's own stream never said where its output is: no second stream.
    @Test func aServerWithoutOffsetsGetsOneNewStream() async throws {
        let harness = Harness()
        let own = try await harness.listen()
        own.events(.frame(.replay(Data("a".utf8))))
        own.events(.frame(.replayEnd))
        #expect(harness.connection == .live(.controller))
        harness.show()
        let next = try await harness.nextOpen()
        #expect(own.handle.closed.buffered == [true])
        #expect(own.handle.sent.buffered.isEmpty)
        #expect(next.role == .controller)
        next.events(.frame(.replay(Data("ab".utf8))))
        next.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])
        #expect(next.handle.sent.buffered == [.resize(Base.grid)])
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    /// The history begins after what the Tab heard, ends before it, has
    /// another length than it says, or other bytes than the Tab's own stream.
    @Test func aHistoryThatDoesNotFitReattaches() async throws {
        let histories: [(start: UInt64, end: UInt64, text: String)] = [
            (3, 6, "cde"), (0, 1, "a"), (0, 5, "abcd"), (0, 3, "abcd"), (0, 4, "abXd"),
        ]
        for (start, end, text) in histories {
            let harness = Harness()
            let (own, history) = try await shown("ab", harness)
            own.events(output("cd"))
            history.events(.frame(.replayPosition(ReplayPosition(start: start, end: end, truncated: start > 0, droppedBytes: start))))
            history.events(.frame(.replay(Data(text.utf8))))
            history.events(.frame(.replayEnd))
            try await expectNewStream(harness, own: own, history: history, draws: "abcd")
        }
    }

    @Test func tooMuchWaitingOutputReattaches() async throws {
        let harness = Harness()
        let (own, history) = try await shown("", harness)
        let chunk = Data(repeating: 0x78, count: RemoteTerminalBridge.backpressureChunk)
        for _ in 0..<4 { own.events(.frame(.output(chunk))) }
        #expect(own.handle.closed.buffered.isEmpty)
        own.events(output("y"))
        try await expectNewStream(harness, own: own, history: history, draws: "xy")
    }

    /// As much as may wait is drawn, and then the parser is waited for.
    @Test func muchWaitingOutputIsDrawnWhole() async throws {
        let harness = Harness()
        let (own, history) = try await shown("", harness)
        let all = Data((0..<4 * RemoteTerminalBridge.backpressureChunk).map { UInt8(0x61 + $0 % 23) })
        own.events(.frame(.output(all)))
        history.replay("abc")
        #expect(drawn(harness) == all)
        #expect(harness.sink.calls.last == .wait)
    }

    /// The parser can need the main thread before it is done, and the main
    /// thread can be laying the Tab out just then (#1277).
    /// `loses`: another Mac took control, so the Tab has an observer's layout.
    @Test(arguments: [false, true])
    func waitingForTheParserHoldsUpNoLayout(loses: Bool) async throws {
        let harness = Harness()
        let (own, history) = try await shown("a", harness)
        if loses {
            harness.serve([RemoteTerminalBridgeListenTests.elsewhere])
            own.events(.frame(.role(.observer)))
            own.events(.frame(.geometry(Base.grid)))
        }
        let much = Data(repeating: 0x78, count: RemoteTerminalBridge.backpressureChunk)
        own.events(.frame(.output(much)))
        let layouts = harness.sink.layOutDuringWaits(harness.bridge)
        let isOver = AsyncMailbox<Void>()
        DispatchQueue.global().async {
            history.replay("a")
            isOver.put(())
        }
        #expect(await isOver.next() != nil)
        #expect(layouts.buffered == [true])
        own.events(output("z"))
        #expect(harness.sink.calls == [.discard, .replay(Data("a".utf8)), .receive(much), .wait, .receive(Data("z".utf8))])
    }

    // MARK: - What can happen meanwhile

    @Test func aDropDuringTheShowingDrawsOnce() async throws {
        let harness = Harness()
        let (own, history) = try await shown("a", harness)
        own.events(output("b\u{07}"))
        let next = try await harness.reopened(own)
        #expect(history.handle.closed.buffered == [true])
        #expect(harness.bridge.takeAlerts() == [.bell])
        #expect(next.role == .controller && next.since == 0)
        history.replay("ab\u{07}")
        #expect(harness.sink.calls.isEmpty)
        next.replay("ab\u{07}cd")
        #expect(harness.sink.calls == [.discard, .replay(Data("ab\u{07}cd".utf8))])
        #expect(next.handle.sent.buffered == [.resize(Base.grid)])
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    /// The drop comes when the history is drawn, before the Tab's own stream brought all of it.
    @Test func aDropBeforeTheStreamCaughtUpGoesOnAfterTheHistory() async throws {
        let harness = Harness()
        let (own, history) = try await shown("a", harness)
        history.replay("abcd")
        own.events(output("b"))
        let next = try await harness.reopened(own)
        #expect(next.since == 4)
        next.replay("e", start: 4)
        #expect(drawn(harness) == Data("abcde".utf8))
    }

    /// Both streams go at once, in either order.
    @Test func aLostServerDuringTheShowingReconnects() async throws {
        let harness = Harness()
        let (own, history) = try await shown("a", harness)
        own.events(.ended(Base.lost, terminal: nil))
        history.events(.ended(Base.lost, terminal: nil))
        #expect(harness.connection == .reconnecting(attempt: 1))
        try #require(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        try await harness.nextOpen().replay("ab")
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])

        let other = Harness()
        let (first, second) = try await shown("a", other)
        second.events(.ended(Base.lost, terminal: nil))
        first.events(.ended(Base.lost, terminal: nil))
        try await other.nextOpen().replay("ab")
        #expect(other.sink.calls == [.discard, .replay(Data("ab".utf8))])
        #expect(other.channel.opens.buffered.isEmpty)
    }

    /// The Tab stays with the whole output, since nobody has seen it yet.
    @Test(arguments: [true, false])
    func aTerminalThatEndsDuringTheShowingKeepsItsOutput(ownStreamFirst: Bool) async throws {
        let harness = Harness()
        let (own, history) = try await shown("$ make", harness)
        let output = Data("$ make\r\nerror\r\n".utf8)
        harness.channel.reply(RemoteTerminalEndedOutputTests.server(kept: output, end: UInt64(output.count)))
        own.events(.frame(.output(Data("\r\nerr".utf8))))
        let exited = GatewayStreamEvent.frame(.exited(code: 1, runtimeMilliseconds: 5))
        for stream in ownStreamFirst ? [own, history] : [history, own] { stream.events(exited) }
        #expect(await harness.states.next { $0.endedOutput != nil }?.connection == .ended(exitCode: 1))
        #expect(harness.sink.calls == [.discard, .replay(output)])
        #expect(own.handle.sent.buffered.isEmpty)
        #expect(history.handle.closed.buffered == [true])
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    /// After the join it is an ordinary live Tab, which closes.
    @Test func aTerminalThatEndsAfterTheShowingFinishes() async throws {
        let harness = Harness()
        let (own, history) = try await shown("a", harness)
        history.replay("ab")
        own.events(output("bc"))
        own.events(.frame(.exited(code: 0, runtimeMilliseconds: 5)))
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8)), .receive(Data("c".utf8)), .finish(0)])
    }

    /// Another Mac takes control: as for any observer, the screen waits for that Mac's grid.
    @Test func losingControlDuringTheShowingWaitsForTheGrid() async throws {
        let harness = Harness()
        let (own, history) = try await shown("a", harness)
        harness.serve([RemoteTerminalBridgeListenTests.elsewhere])
        own.events(.frame(.role(.observer)))
        own.events(output("b"))
        history.replay("a")
        #expect(harness.sink.calls.isEmpty)
        own.events(output("c"))
        own.events(.frame(.geometry(Base.grid)))
        #expect(drawn(harness) == Data("abc".utf8))
        #expect(own.handle.sent.buffered.isEmpty)
        #expect(own.handle.closed.buffered.isEmpty)
        #expect(harness.connection == .live(.observer))
    }

    @Test func observingByChoiceDuringTheShowingDrawsOnce() async throws {
        let harness = Harness()
        let (own, history) = try await shown("a", harness)
        harness.bridge.observeOnly()
        let next = try await harness.nextOpen()
        #expect(next.role == .observer && next.since == 0)
        #expect(own.handle.closed.buffered == [true])
        history.replay("a")
        next.events(.frame(.geometry(Base.grid)))
        next.replay("ab")
        #expect(harness.sink.calls == [.discard, .replay(Data("ab".utf8))])
    }

    @Test(arguments: [true, false])
    func closingDuringTheShowingClosesBoth(quits: Bool) async throws {
        let harness = Harness()
        let (own, history) = try await shown("a", harness)
        own.events(output("\u{07}"))
        if quits { harness.bridge.detach() } else { harness.bridge.close() }
        #expect(own.handle.closed.buffered == [true])
        #expect(history.handle.closed.buffered == [true])
        history.replay("a")
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.announced.buffered.isEmpty)
        #expect(harness.bridge.closeForget == nil)
    }
}
