// GatewayLivenessTests.swift

@testable import BattyHostTestSupport
@testable import BattyGatewayCore
@testable import BattyKitTestSupport
import Foundation
import Testing

/// When a connection counts as silent, and when it is given up (#0921). Only the test's clock
/// moves, and each step waits for what it causes.
nonisolated struct GatewayLivenessTests {
    /// A connection under watch, and what the rules said about it.
    private struct Line {
        let pinger: FakePinger
        let silences: AsyncMailbox<Bool>
        let over: AsyncMailbox<Bool>
        let watch: GatewayLiveness.Watch
    }

    /// The answers of the servers on another connection.
    private final class Elsewhere: @unchecked Sendable {
        private let lock = NSLock()
        private var gates: [String: AsyncMailbox<Bool>] = [:]
        private var scripted: [String: Bool] = [:]
        /// The server's name, with each question.
        let asked = AsyncMailbox<String>()

        func answers(_ server: String, _ answer: Bool) { lock.withLock { scripted[server] = answer } }
        /// From now on a question to `server` waits for `reply`.
        func hold(_ server: String) { lock.withLock { gates[server] = AsyncMailbox<Bool>() } }
        func reply(_ server: String, _ answer: Bool) { lock.withLock { gates[server] }?.put(answer) }

        func ask(_ server: String) async -> Bool {
            asked.put(server)
            let (gate, answer) = lock.withLock { (gates[server], scripted[server] ?? false) }
            guard let gate else { return answer }
            return await withTaskCancellationHandler { await gate.next() ?? false } onCancel: { gate.put(false) }
        }
    }

    private struct Harness {
        let clock = TestClock()
        let elsewhere = Elsewhere()
        let liveness: GatewayLiveness

        init() { liveness = GatewayLiveness(clock: clock) }

        func line(_ server: String = "gordon", holds: Bool = true) -> Line {
            let (pinger, silences, over) = (FakePinger(), AsyncMailbox<Bool>(), AsyncMailbox<Bool>())
            if holds { pinger.hold() }
            let watch = liveness.watch(server: server, rule: .askServer(answers: { [elsewhere] in await elsewhere.ask(server) }),
                                       ping: { try await pinger.ping() }, silence: { silences.put($0) }, giveUp: { over.put(true) })
            return Line(pinger: pinger, silences: silences, over: over, watch: watch)
        }

        /// `seconds`, one by one, so that no timer comes late.
        func wait(_ seconds: Int) async throws {
            for _ in 0..<seconds { try await pass(.seconds(1)) }
        }

        /// One step of the clock. Returns once the timer is set again.
        func pass(_ duration: Duration) async throws {
            try #require(await clock.waitForSleepers(1))
            await clock.advance(by: duration)
            try #require(await clock.waitForSleepers(1))
        }

        /// To the first round, whose pings stay without an answer.
        func ask(_ lines: Line...) async throws {
            try await pass(.seconds(15))
            for line in lines { #expect(await line.pinger.pings.next() == 1) }
        }

        /// The question on another connection is answered and counted.
        func settled(_ server: String = "gordon") async throws {
            #expect(await elsewhere.asked.next() == server)
            await liveness.serverTask(server)?.value
            try #require(await clock.waitForSleepers(1))
        }
    }

    // MARK: - Asking

    @Test func everyStreamIsAskedAtTheSameMoment() async throws {
        let harness = Harness()
        let first = harness.line()
        try await harness.pass(.seconds(9))
        let second = harness.line("yoyo")
        try await harness.pass(.seconds(5))
        #expect(first.pinger.count + second.pinger.count == 0)
        try await harness.pass(.seconds(1))
        #expect(await first.pinger.pings.next() == 1)
        #expect(await second.pinger.pings.next() == 1)
        #expect(harness.clock.pendingCount == 1)
    }

    @Test func aPongKeepsTheStreamQuietlyLive() async throws {
        let harness = Harness()
        let line = harness.line(holds: false)
        for round in 1...4 {
            try await harness.pass(.seconds(15))
            #expect(await line.pinger.pings.next() == round)
            await harness.liveness.pingTask(line.watch)?.value
        }
        #expect(line.silences.buffered.isEmpty)
        #expect(line.over.buffered.isEmpty)
        #expect(harness.elsewhere.asked.buffered.isEmpty)
    }

    /// Also when the pong is held up by what comes first.
    @Test func anyFrameIsAnAnswer() async throws {
        let harness = Harness()
        let line = harness.line()
        try await harness.ask(line)
        for _ in 0..<5 {
            try await harness.wait(4)
            line.watch.heard()
        }
        #expect(line.silences.buffered.isEmpty)
        // Then nothing more comes.
        try await harness.wait(5)
        #expect(await line.silences.next() == true)
        line.watch.heard()
        #expect(await line.silences.next() == false)
        #expect(line.over.buffered.isEmpty)
    }

    @Test func noAnswerForFiveSecondsIsSaidOnce() async throws {
        let harness = Harness()
        let line = harness.line()
        try await harness.ask(line)
        try await harness.pass(.milliseconds(4999))
        #expect(line.silences.buffered.isEmpty)
        try await harness.pass(.milliseconds(1))
        #expect(await line.silences.next() == true)
        try await harness.settled()
        try await harness.wait(60)
        #expect(line.silences.buffered.isEmpty)
        #expect(line.pinger.count == 1)
    }

    @Test func typingAsksAtOnce() async throws {
        let harness = Harness()
        let line = harness.line()
        try await harness.pass(.seconds(2))
        line.watch.queued(20, typed: true)
        #expect(await line.pinger.pings.next() == 1)
        try await harness.pass(.seconds(5))
        #expect(await line.silences.next() == true)
    }

    @Test func typingWhileAQuestionIsOpenAsksNothing() async throws {
        let harness = Harness()
        let line = harness.line()
        line.watch.queued(20, typed: true)
        #expect(await line.pinger.pings.next() == 1)
        for _ in 0..<4 {
            try await harness.pass(.seconds(1))
            line.watch.queued(20, typed: true)
        }
        #expect(line.pinger.count == 1)
        // Typing doesn't put it off either.
        try await harness.pass(.seconds(1))
        #expect(await line.silences.next() == true)
    }

    @Test func aResizeAsksNothing() async throws {
        let harness = Harness()
        let line = harness.line()
        line.watch.queued(20, typed: false)
        try await harness.pass(.seconds(5))
        #expect(line.pinger.count == 0)
    }

    @Test func aFailedPingIsAskedAgain() async throws {
        let harness = Harness()
        let line = harness.line()
        try await harness.ask(line)
        let ping = harness.liveness.pingTask(line.watch)
        line.pinger.fail()
        await ping?.value
        #expect(line.silences.buffered.isEmpty)
        try await harness.pass(.seconds(5))
        #expect(await line.silences.next() == true)
        try await harness.settled()
        try await harness.wait(10)
        #expect(await line.pinger.pings.next() == 2)
        #expect(await line.silences.next() == false)
    }

    // MARK: - A silent server

    @Test func aSilentServerIsAskedOnceForAllItsStreams() async throws {
        let harness = Harness()
        let lines = (0..<30).map { _ in harness.line() }
        try await harness.pass(.seconds(15))
        try await harness.pass(.seconds(5))
        for line in lines { #expect(await line.silences.next() == true) }
        var asked: [Duration] = []
        for wait in [5, 10, 20, 30, 30] {
            try await harness.settled()
            asked.append(harness.clock.uptime)
            try await harness.wait(wait)
        }
        try await harness.settled()
        #expect(asked == [20, 25, 35, 55, 85].map { .seconds($0) })
        #expect(harness.elsewhere.asked.buffered.isEmpty)
        #expect(lines.allSatisfy { $0.over.buffered.isEmpty })
    }

    @Test func aFrozenServerNeverLosesItsStreams() async throws {
        let harness = Harness()
        let line = harness.line()
        try await harness.ask(line)
        try await harness.pass(.seconds(5))
        #expect(await line.silences.next() == true)
        try await harness.wait(300)
        #expect(line.over.buffered.isEmpty)
        let ping = harness.liveness.pingTask(line.watch)
        line.pinger.answer()
        await ping?.value
        #expect(await line.silences.next() == false)
        #expect(harness.liveness.serverTask("gordon") == nil)
        try await harness.pass(.seconds(3))
        #expect(line.over.buffered.isEmpty)
    }

    /// The question that was waiting is answered the moment the server goes on, before the pong.
    @Test func aServerThatGoesOnKeepsItsStreams() async throws {
        let harness = Harness()
        harness.elsewhere.hold("gordon")
        let line = harness.line()
        try await harness.ask(line)
        try await harness.pass(.seconds(5))
        // Asked after 0, 5 and 15 s; the third question is open when the server goes on.
        for untilNext in [5, 10] {
            #expect(await harness.elsewhere.asked.next() == "gordon")
            let question = harness.liveness.serverTask("gordon")
            harness.elsewhere.reply("gordon", false)
            await question?.value
            try await harness.wait(untilNext)
        }
        #expect(await harness.elsewhere.asked.next() == "gordon")
        try await harness.wait(2)
        let question = harness.liveness.serverTask("gordon")
        harness.elsewhere.reply("gordon", true)
        await question?.value
        try await harness.pass(.milliseconds(4900))
        #expect(line.over.buffered.isEmpty)
        let ping = harness.liveness.pingTask(line.watch)
        line.pinger.answer()
        await ping?.value
        try await harness.pass(.seconds(3))
        #expect(line.over.buffered.isEmpty)
    }

    @Test func aDeadStreamEndsWhenTheServerAnswersElsewhere() async throws {
        let harness = Harness()
        harness.elsewhere.answers("gordon", true)
        let line = harness.line()
        let live = harness.line(holds: false)
        try await harness.ask(line)
        await harness.liveness.pingTask(live.watch)?.value
        try await harness.pass(.seconds(5))
        try await harness.settled()
        try await harness.pass(.milliseconds(4999))
        #expect(line.over.buffered.isEmpty)
        try await harness.pass(.milliseconds(1))
        #expect(await line.over.next() == true)
        #expect(live.over.buffered.isEmpty)
        #expect(live.silences.buffered.isEmpty)
        #expect(harness.liveness.serverTask("gordon") == nil)
    }

    @Test func aSlowInfoAnswerEndsNothing() async throws {
        let harness = Harness()
        harness.elsewhere.hold("gordon")
        let line = harness.line()
        try await harness.ask(line)
        try await harness.pass(.seconds(5))
        #expect(await harness.elsewhere.asked.next() == "gordon")
        let question = harness.liveness.serverTask("gordon")
        try await harness.pass(.seconds(6))
        harness.elsewhere.reply("gordon", true)
        await question?.value
        try await harness.pass(.milliseconds(1))
        #expect(line.over.buffered.isEmpty)
        try await harness.wait(6)
        #expect(line.over.buffered.isEmpty)
    }

    /// The answer says nothing about a stream that was heard after the question.
    @Test func anInfoAnswerFromBeforeThePingEndsNothing() async throws {
        let harness = Harness()
        harness.elsewhere.hold("gordon")
        let silent = harness.line()
        let other = harness.line()
        try await harness.ask(silent, other)
        try await harness.pass(.seconds(4))
        other.watch.heard()
        try await harness.pass(.seconds(1))
        #expect(await harness.elsewhere.asked.next() == "gordon")
        other.watch.heard()
        try await harness.pass(.seconds(1))
        other.watch.heard()
        let question = harness.liveness.serverTask("gordon")
        harness.elsewhere.reply("gordon", true)
        await question?.value
        // The silent one goes. The other gets its whole time from its last answer, and a new question.
        try await harness.pass(.seconds(4))
        try await harness.pass(.seconds(1))
        #expect(await silent.over.next() == true)
        #expect(await other.silences.next() == true)
        try await harness.wait(12)
        #expect(other.over.buffered.isEmpty)
    }

    @Test func anotherServersStreamsAreLeftAlone() async throws {
        let harness = Harness()
        harness.elsewhere.answers("yoyo", true)
        harness.elsewhere.answers("gordon", false)
        let gordon = harness.line("gordon")
        let yoyo = harness.line("yoyo", holds: false)
        try await harness.ask(gordon, yoyo)
        try await harness.pass(.seconds(5))
        try await harness.settled("gordon")
        try await harness.wait(16)
        #expect(gordon.over.buffered.isEmpty)
        #expect(yoyo.over.buffered.isEmpty)
        #expect(yoyo.silences.buffered.isEmpty)
        #expect(!harness.elsewhere.asked.buffered.contains("yoyo"))
    }

    // MARK: - No false alarms

    @Test func wakingAsksAtOnce() async throws {
        let harness = Harness()
        let line = harness.line()
        try await harness.pass(.seconds(3))
        harness.liveness.networkChanged(online: false)
        #expect(harness.clock.pendingCount == 0)
        await harness.clock.sleepMac(for: .seconds(3600))
        harness.liveness.networkChanged(online: true)
        #expect(await line.pinger.pings.next() == 1)
        try await harness.pass(.milliseconds(4999))
        #expect(line.silences.buffered.isEmpty)
        try await harness.pass(.milliseconds(1))
        #expect(await line.silences.next() == true)
    }

    @Test func offlineEndsAnOpenQuestion() async throws {
        let harness = Harness()
        let line = harness.line()
        try await harness.ask(line)
        try await harness.pass(.seconds(4))
        harness.liveness.networkChanged(online: false)
        line.watch.queued(20, typed: true)
        await harness.clock.advance(by: .seconds(100))
        #expect(harness.clock.pendingCount == 0)
        #expect(line.pinger.openCount == 0)
        #expect(line.silences.buffered.isEmpty)
    }

    /// Without a word from the app, as in the few seconds that a sleeping Mac is awake.
    @Test func timeAsleepIsNotSilence() async throws {
        let harness = Harness()
        harness.elsewhere.answers("gordon", true)
        let line = harness.line()
        try await harness.ask(line)
        try await harness.pass(.seconds(4))
        try #require(await harness.clock.waitForSleepers(1))
        await harness.clock.sleepMac(for: .seconds(3600))
        try await harness.pass(.milliseconds(4999))
        #expect(line.silences.buffered.isEmpty)
        try await harness.pass(.milliseconds(1))
        #expect(await line.silences.next() == true)
        try await harness.settled()
        await harness.clock.sleepMac(for: .seconds(3600))
        try await harness.pass(.seconds(4))
        #expect(line.over.buffered.isEmpty)
    }

    /// The gateway itself stood still.
    @Test func aLateTimerGivesTheServerItsTimeAgain() async throws {
        let harness = Harness()
        let line = harness.line()
        try await harness.ask(line)
        try await harness.pass(.seconds(60))
        #expect(line.silences.buffered.isEmpty)
        try await harness.pass(.milliseconds(4999))
        #expect(line.silences.buffered.isEmpty)
        try await harness.pass(.milliseconds(1))
        #expect(await line.silences.next() == true)
    }

    /// The system puts off a long wait by up to a tenth. That isn't a pause, or a connection with
    /// a long limit would get its time again at each round and never be given up.
    @Test func aTimerThatIsALittleLateGivesNoTimeAgain() async throws {
        let clock = TestClock()
        let liveness = GatewayLiveness(clock: clock)
        let (pinger, over) = (FakePinger(), AsyncMailbox<Bool>())
        pinger.hold()
        let watch = liveness.watch(server: "gordon", rule: .giveUp(after: .seconds(40)), ping: { try await pinger.ping() }, giveUp: { over.put(true) })
        // Asked at 16.5 s, then two rounds, each 1.5 s late, and the last 7 s.
        for step in [16_500, 16_500, 16_500, 7_000] {
            try #require(await clock.waitForSleepers(1))
            #expect(over.buffered.isEmpty)
            await clock.advance(by: .milliseconds(step))
        }
        #expect(await over.next() == true)
        watch.end()
    }

    @Test func aLargePasteGetsLonger() async throws {
        let harness = Harness()
        harness.elsewhere.answers("gordon", true)
        let line = harness.line()
        let part = 256 * 1024
        for _ in 0..<2 { line.watch.queued(part, typed: true) }
        #expect(await line.pinger.pings.next() == 1)
        // 32 s for the upload, 5 for the answer.
        try await harness.wait(36)
        #expect(line.silences.buffered.isEmpty)
        // The pong comes from before the second part, which is still on its way.
        line.watch.written(part)
        let ping = harness.liveness.pingTask(line.watch)
        line.pinger.answer()
        await ping?.value
        line.pinger.hold()
        try await harness.wait(9)
        #expect(await line.pinger.pings.next() == 2)
        line.watch.written(part)
        try await harness.wait(36)
        #expect(line.silences.buffered.isEmpty)
        try await harness.pass(.seconds(1))
        #expect(await line.silences.next() == true)
        try await harness.settled()
        try await harness.pass(.milliseconds(4999))
        #expect(line.over.buffered.isEmpty)
    }

    /// A pong for all of it, and the time is short again.
    @Test func whatArrivedCostsNoTime() async throws {
        let harness = Harness()
        let line = harness.line(holds: false)
        line.watch.queued(4 * 1024 * 1024, typed: false)
        line.watch.written(4 * 1024 * 1024)
        try await harness.pass(.seconds(15))
        #expect(await line.pinger.pings.next() == 1)
        await harness.liveness.pingTask(line.watch)?.value
        line.pinger.hold()
        try await harness.pass(.seconds(15))
        #expect(await line.pinger.pings.next() == 2)
        try await harness.pass(.seconds(5))
        #expect(await line.silences.next() == true)
    }

    @Test func aSlowAppIsNotASilentServer() async throws {
        let harness = Harness()
        let line = harness.line()
        try await harness.ask(line)
        line.watch.delivering()
        for _ in 0..<10 { try await harness.pass(.seconds(5)) }
        #expect(line.silences.buffered.isEmpty)
        line.watch.delivered()
        try await harness.pass(.milliseconds(4999))
        #expect(line.silences.buffered.isEmpty)
        try await harness.pass(.milliseconds(1))
        #expect(await line.silences.next() == true)
    }

    // MARK: - A replay

    /// Belfry's server hears each ping, whether or not its pong gets through.
    @Test func aStreamToKeepOpenIsPingedEachTimeAndNeverSilent() async throws {
        let harness = Harness()
        harness.elsewhere.answers("gordon", true)
        let (pinger, silences, over) = (FakePinger(), AsyncMailbox<Bool>(), AsyncMailbox<Bool>())
        pinger.hold()
        let watch = harness.liveness.watch(server: "gordon", rule: .keepOpen, ping: { try await pinger.ping() },
                                           silence: { silences.put($0) }, giveUp: { over.put(true) })
        for round in 1...8 {
            // In steps, since a timer that comes late would give the stream its time again.
            for _ in 0..<3 { try await harness.pass(.seconds(5)) }
            try #require(await pinger.pings.next() == round)
        }
        #expect(silences.buffered.isEmpty)
        #expect(over.buffered.isEmpty)
        #expect(harness.elsewhere.asked.buffered.isEmpty)
        let ping = harness.liveness.pingTask(watch)
        watch.end()
        await ping?.value
        #expect(pinger.openCount == 0)
        #expect(harness.clock.pendingCount == 0)
    }

    // MARK: - Ends

    @Test func noStreamsNoTimer() async throws {
        let harness = Harness()
        #expect(harness.clock.pendingCount == 0)
        let line = harness.line()
        try #require(await harness.clock.waitForSleepers(1))
        line.watch.end()
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.liveness.timerDue == nil)
    }

    @Test func closingAStreamWithAnOpenPingEndsTheQuestion() async throws {
        let harness = Harness()
        harness.elsewhere.hold("gordon")
        let line = harness.line()
        try await harness.ask(line)
        try await harness.pass(.seconds(5))
        #expect(await line.silences.next() == true)
        #expect(await harness.elsewhere.asked.next() == "gordon")
        let ping = harness.liveness.pingTask(line.watch)
        line.watch.end()
        await ping?.value
        #expect(line.pinger.openCount == 0)
        #expect(harness.liveness.serverTask("gordon") == nil)
        #expect(harness.clock.pendingCount == 0)
        line.watch.heard()
        #expect(line.silences.buffered.isEmpty)
        #expect(line.over.buffered.isEmpty)
    }

    @Test func aConnectionWithoutTypingIsGivenUpAfterItsTime() async throws {
        let clock = TestClock()
        let liveness = GatewayLiveness(clock: clock)
        let (pinger, over) = (FakePinger(), AsyncMailbox<Bool>())
        pinger.hold()
        let watch = liveness.watch(server: "gordon", rule: .giveUp(after: .seconds(10)), ping: { try await pinger.ping() }, giveUp: { over.put(true) })
        for step in [15_000, 9_999] {
            try #require(await clock.waitForSleepers(1))
            await clock.advance(by: .milliseconds(step))
        }
        try #require(await clock.waitForSleepers(1))
        #expect(over.buffered.isEmpty)
        await clock.advance(by: .milliseconds(1))
        #expect(await over.next() == true)
        #expect(clock.pendingCount == 0)
        watch.end()
    }
}
