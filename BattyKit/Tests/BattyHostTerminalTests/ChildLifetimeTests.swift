// ChildLifetimeTests.swift

import Darwin
import Foundation
import Testing
@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyHostTestSupport

nonisolated struct ChildLifetimeTests {

    /// Arms `process`'s `terminationHandler`, so call it before `run()`. The
    /// returned closure awaits the exit as an event, `false` only on the hang guard.
    private static func exitEvent(of process: Process) -> () async -> Bool {
        let stream = AsyncStream<Void> { continuation in
            process.terminationHandler = { _ in
                continuation.yield()
                continuation.finish()
            }
        }
        return {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let once = ResumeOnce(continuation)
                let timeout = DispatchWorkItem { once.resume(false) }
                once.setOnResumed { timeout.cancel() }
                Task {
                    for await _ in stream { break }
                    once.resume(true)
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + TestBounds.hangGuard, execute: timeout)
            }
        }
    }

    @Test func aHeldChildExitsWhenItsStdinCloses() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "echo ready; \(ChildLifetime.holdCommand)"]
        ChildLifetime.hold(process)
        let readyPipe = Pipe()
        process.standardOutput = readyPipe
        let exited = Self.exitEvent(of: process)
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        try fixture.run(process)

        guard await ChildProcessReadiness.waitForData(on: readyPipe) else {
            Issue.record("the held child never started")
            return
        }
        try (process.standardInput as? Pipe)?.fileHandleForWriting.close()

        guard await exited() else {
            Issue.record("the held child outlived its stdin")
            return
        }
        #expect(process.terminationReason == .exit)
    }

    @Test func aHeldChildIgnoringSIGTERMStillDiesOnSIGKILL() async throws {
        let (directory, cleanup) = try LMStudioSIGTERMIgnoringFixture.makeReadyDirectory(callerTag: "child-lifetime")
        defer { cleanup() }
        let readyURL = directory.appendingPathComponent("ready")
        let process = LMStudioSIGTERMIgnoringFixture.makeProcess(readyFileURL: readyURL)
        let exited = Self.exitEvent(of: process)
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        try fixture.run(process)

        guard await LMStudioSIGTERMIgnoringFixture.waitForReadyFile(readyURL) else {
            Issue.record("the child never installed its SIGTERM trap")
            return
        }
        ProcessSignal.send(SIGTERM, toPid: process.processIdentifier)
        ProcessSignal.send(SIGKILL, toPid: process.processIdentifier)

        guard await exited() else {
            Issue.record("the child survived SIGKILL")
            return
        }
        #expect(process.terminationReason == .uncaughtSignal)
        #expect(process.terminationStatus == SIGKILL)
    }

    // MARK: - The test process is gone

    private struct Folder {
        let url = TestTemporaryDirectory.directory("lifetime")
        var ready: String { url.appendingPathComponent("ready").path }
        var life: String { url.appendingPathComponent("life").path }

        init() { ChildProcessReadiness.makeFIFO(at: ready) }
        func remove() { try? FileManager.default.removeItem(at: url) }
    }

    @Test func aChildThatNobodyReadsReadyFromEndsWithItsParent() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let parent = try await StandInParent(running: LMStudioSIGTERMIgnoringFixture.script(readyPath: folder.ready), life: folder.life)
        defer { await parent.finish() }
        parent.die()
        #expect(await parent.child.hasEnded())
    }

    @Test func aChildThatSaidReadyEndsWithItsParent() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let parent = try await StandInParent(running: LMStudioSIGTERMIgnoringFixture.script(readyPath: folder.ready), life: folder.life)
        defer { await parent.finish() }
        #expect(await ChildProcessReadiness.waitForFIFOReady(at: folder.ready))
        parent.die()
        #expect(await parent.child.hasEnded())
    }

    @Test func aChildOnALifelineThatIgnoresSignalsEndsWithItsParent() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let script = #"trap '' HUP INT TERM; \#(ChildLifeline.attach(#""$2""#)); \#(ChildProcessReadiness.announce("ready", to: #""$1""#)); \#(ChildLifeline.hold)"#
        let parent = try await StandInParent(running: script, arguments: [folder.ready, folder.life], life: folder.life)
        defer { await parent.finish() }
        #expect(await ChildProcessReadiness.waitForFIFOReady(at: folder.ready))
        parent.die()
        #expect(await parent.child.hasEnded())
    }

    @Test func aChildThatAttachesAfterTheTestProcessIsGoneEnds() async throws {
        let folder = Folder()
        defer { folder.remove() }
        ChildProcessReadiness.makeFIFO(at: folder.life)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "\(ChildLifeline.attach("'\(folder.life)'")); \(ChildLifeline.hold)"]
        let exited = ChildProcessFixture.exitEvent(of: process)
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        try fixture.run(process)
        try #require(await exited())
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0)
    }

    @Test func releasingALifelineEndsItsChild() async throws {
        let folder = Folder()
        let lifeline = ChildLifeline(at: folder.life)
        defer {
            lifeline.release()
            folder.remove()
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "\(lifeline.attach); \(ChildProcessReadiness.announce("ready", to: "'\(folder.ready)'")); \(ChildLifeline.hold)"]
        let exited = ChildProcessFixture.exitEvent(of: process)
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        try fixture.run(process)
        #expect(await ChildProcessReadiness.waitForFIFOReady(at: folder.ready))
        #expect(process.isRunning)
        lifeline.release()
        try #require(await exited())
        #expect(process.terminationReason == .exit)
    }
}
