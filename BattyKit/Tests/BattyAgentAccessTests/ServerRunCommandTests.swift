// ServerRunCommandTests.swift

@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
@testable import BattyServe
import BattyXPCCore
import Foundation
import os
import Testing
@testable import batty

/// What a remote server's terminal runs, with real short-lived children and a script instead of
/// `tailscale`. They report through FIFOs.
nonisolated struct ServerRunCommandTests {
    init() { SignalAudit.ensureInstalled() }

    /// Holds a FIFO that a child writes to. When nothing has it open for writing any more, its
    /// writer has ended.
    private final class Reports {
        let path: String
        private let handle: FileHandle

        init(in folder: URL, _ name: String) {
            path = folder.appending(path: name).path
            ChildProcessReadiness.makeFIFO(at: path)
            handle = FileHandle(fileDescriptor: open(path, O_RDONLY | O_NONBLOCK), closeOnDealloc: true)
        }

        func next() async -> String? {
            let handle = handle
            return await withCheckedContinuation { continuation in
                let once = ResumeOnce(continuation)
                handle.readabilityHandler = {
                    let data = $0.availableData
                    $0.readabilityHandler = nil
                    once.resume(data.isEmpty ? nil : String(decoding: data, as: UTF8.self))
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + TestBounds.hangGuard) { once.resume(nil) }
            }
        }

        /// Waits until the writer has ended without another word. It closes its output, which others
        /// wait for, a moment before this FIFO.
        /// Looks first: a writer that has ended already causes no event.
        func end() async -> Bool {
            var byte: UInt8 = 0
            switch read(handle.fileDescriptor, &byte, 1) {
            case 0: return true
            case 1...: return false
            default: return await next() == nil && writerHasEnded
            }
        }

        /// 0 bytes without an error is the end; an open writer gives `EAGAIN`.
        var writerHasEnded: Bool {
            var byte: UInt8 = 0
            return read(handle.fileDescriptor, &byte, 1) == 0
        }
    }

    private final class Running: Sendable {
        let output = OSAllocatedUnfairLock(initialState: "")
        let signal = OSAllocatedUnfairLock<(@Sendable (Int32) -> Void)?>(initialState: nil)
        private let status = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        private let done = DispatchSemaphore(value: 0)

        init(_ run: ServerRun, onIPv4: Bool = true, isTaken: Bool = false, wrote: @escaping @Sendable (String) -> Void = { _ in }) {
            // Asked once before the server starts.
            let asked = OSAllocatedUnfairLock(initialState: isTaken)
            let runner = ServerRunner(
                isAnswering: { _ in asked.withLock { asked in defer { asked = true }; return asked } }, isAnsweringOnIPv4: { _ in onIPv4 }, pause: {},
                write: { [output] data in
                    let text = String(decoding: data, as: UTF8.self)
                    output.withLock { $0 += text }
                    wrote(text)
                },
                signals: ServerSignals(watch: { [signal] handler in signal.withLock { $0 = handler } }))
            Thread.detachNewThread { [status, done] in
                let code = runner.run(run, shell: "/bin/sh")
                status.withLock { $0 = code }
                done.signal()
            }
        }

        func send(_ number: Int32) { signal.withLock { $0 }?(number) }

        func exitCode() async -> Int32? {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread { [status, done] in
                    _ = done.wait(timeout: .now() + TestBounds.hangGuard)
                    continuation.resume(returning: status.withLock { $0 })
                }
            }
        }
    }

    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = TestTemporaryDirectory.directory("server-run")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    /// Says how it was called, then stays until something ends it. When nothing does, it says so after
    /// the hang guard, and the test fails.
    /// `isWrapped`: started by a script that waits for it, as the one of Tailscale's app does.
    private func fakeTailscale(in folder: URL, reports: Reports, lifeline: ChildLifeline, says: String = "$*", isWrapped: Bool = false) throws -> ServerRun.Share {
        DispatchQueue.global().asyncAfter(deadline: .now() + TestBounds.hangGuard) { lifeline.release() }
        let script = folder.appending(path: "tailscale")
        try "#!/bin/sh\n\(lifeline.attach)\n\(ChildProcessReadiness.announce(says, to: "'\(reports.path)'"))\nread x <&4\necho outlived >&5\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        guard isWrapped else { return ServerRun.Share(tailscale: script.path, dnsName: "mini.tail1234.ts.net") }
        let wrapper = folder.appending(path: "wrapper")
        try "#!/bin/sh\n'\(script.path)' \"$@\"\nexit $?\n".write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        return ServerRun.Share(tailscale: wrapper.path, dnsName: "mini.tail1234.ts.net")
    }

    private func program(_ script: String, share: ServerRun.Share? = nil) -> ServerRun {
        ServerRun(kind: .photon, port: 3000, arguments: ["/bin/sh", "-c", script], share: share)
    }

    private func giveUpLater(_ said: AsyncStream<Void>.Continuation) {
        DispatchQueue.global().asyncAfter(deadline: .now() + TestBounds.hangGuard) { said.finish() }
    }

    @Test func theExitCodeIsTheServers() async {
        #expect(await Running(program("exit 7")).exitCode() == 7)
        #expect(await Running(program("kill -KILL $$")).exitCode() == 137)
        let missing = Running(ServerRun(kind: .photon, port: 3000, arguments: ["/nonexistent/photon"]))
        #expect(await missing.exitCode() == 127)
        #expect(missing.output.withLock { $0 }.contains("can't be started"))
    }

    @Test(arguments: [(true, "127.0.0.1", false), (false, "localhost", false), (true, "127.0.0.1", true)])
    func theShareEndsWithTheServer(onIPv4: Bool, host: String, isWrapped: Bool) async throws {
        try await withFolder { folder in
            let reports = Reports(in: folder, "tailscale.fifo")
            let (hold, go) = (ChildLifeline(at: folder.appending(path: "hold").path), ChildLifeline(at: folder.appending(path: "go").path))
            defer { hold.release(); go.release() }
            let run = try program("\(go.attach); read x <&4; exit 3", share: fakeTailscale(in: folder, reports: reports, lifeline: hold, isWrapped: isWrapped))
            let running = Running(run, onIPv4: onIPv4)
            #expect(await reports.next() == "serve --https=3000 http://\(host):3000\n")
            #expect(!reports.writerHasEnded)
            go.release()
            #expect(await running.exitCode() == 3)
            #expect(await reports.end())
            // It ended because the server did, which nobody needs to be told.
            #expect(!running.output.withLock { $0 }.contains("isn't shared"))
        }
    }

    @Test func signalsArePassedOn() async throws {
        try await withFolder { folder in
            let (server, tailscale) = (Reports(in: folder, "server.fifo"), Reports(in: folder, "tailscale.fifo"))
            let hold = ChildLifeline(at: folder.appending(path: "hold").path)
            defer { hold.release() }
            let up = ChildProcessReadiness.announce("up", to: "'\(server.path)'")
            let run = try program("\(hold.attach); \(up); \(ChildLifeline.hold)", share: fakeTailscale(in: folder, reports: tailscale, lifeline: hold))
            let running = Running(run)
            #expect(await server.next() == "up\n")
            #expect(await tailscale.next() != nil)
            // The terminal gives Ctrl-C to the server itself; twice would end some programs hard.
            running.send(SIGINT)
            running.send(SIGTERM)
            #expect(await running.exitCode() == 128 + SIGTERM)
            #expect(await server.end())
            #expect(await tailscale.end())
        }
    }

    /// Also when `batty` is killed: the system closes its end of the pipe.
    @Test(arguments: [false, true])
    func theShareEndsWithItsPipe(isWrapped: Bool) async throws {
        try await withFolder { folder in
            let reports = Reports(in: folder, "tailscale.fifo")
            let lifeline = ChildLifeline(at: folder.appending(path: "hold").path)
            defer { lifeline.release() }
            let share = try fakeTailscale(in: folder, reports: reports, lifeline: lifeline, isWrapped: isWrapped)
            let hold = Pipe()
            let pid = try ServerSpawn.spawn(
                "/bin/sh", ["/bin/sh", "-c", ServerShare.holder, "tailscale", share.tailscale, "serve"], ownSession: true,
                descriptors: [0: hold.fileHandleForReading.fileDescriptor, 1: 1, 2: 2]).get()
            #expect(await reports.next() == "serve\n")
            #expect(getpgid(pid) == pid, "a terminal's signals don't reach it")
            try hold.fileHandleForWriting.close()
            let status = await withCheckedContinuation { continuation in
                Thread.detachNewThread { continuation.resume(returning: ServerSpawn.wait(for: pid)) }
            }
            // Not 0, with which the script would end by itself.
            #expect(status == 128 + SIGTERM)
            #expect(await reports.end())
        }
    }

    /// The shell that holds `tailscale` can be killed too.
    @Test(arguments: [false, true])
    func theShareEndsWithTheShellThatHoldsIt(isWrapped: Bool) async throws {
        try await withFolder { folder in
            let reports = Reports(in: folder, "tailscale.fifo")
            let (hold, go) = (ChildLifeline(at: folder.appending(path: "hold").path), ChildLifeline(at: folder.appending(path: "go").path))
            defer { hold.release(); go.release() }
            // It leads the group.
            let share = try fakeTailscale(in: folder, reports: reports, lifeline: hold, says: "$(/bin/ps -o pgid= -p $$)", isWrapped: isWrapped)
            let (said, tell) = AsyncStream.makeStream(of: Void.self)
            let running = Running(program("\(go.attach); read x <&4; exit 3", share: share)) {
                if $0.contains("isn't shared") { tell.finish() }
            }
            giveUpLater(tell)
            let shell = try #require(await reports.next().flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
            #expect(ProcessSignal.send(SIGKILL, toPid: shell) == 0)
            for await _ in said {}
            #expect(await reports.end())
            go.release()
            #expect(await running.exitCode() == 3)
        }
    }

    /// The port of another program isn't shared in the server's name.
    @Test func aPortThatIsTakenIsNotShared() async throws {
        try await withFolder { folder in
            let started = folder.appending(path: "started")
            let script = folder.appending(path: "tailscale")
            try "#!/bin/sh\n: > '\(started.path)'\n".write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            let running = Running(program("exit 1", share: .init(tailscale: script.path, dnsName: "x.ts.net")), isTaken: true)
            #expect(await running.exitCode() == 1)
            #expect(running.output.withLock { $0 }.contains("in use by another program"))
            #expect(!FileManager.default.fileExists(atPath: started.path))
        }
    }

    @Test func aShareThatFailsLeavesTheServer() async throws {
        try await withFolder { folder in
            let go = ChildLifeline(at: folder.appending(path: "go").path)
            defer { go.release() }
            let script = folder.appending(path: "tailscale")
            try "#!/bin/sh\necho Serve is not enabled on your tailnet.\nexit 1\n".write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            let (said, tell) = AsyncStream.makeStream(of: Void.self)
            let running = Running(program("\(go.attach); read x <&4; exit 0", share: .init(tailscale: script.path, dnsName: "x.ts.net"))) {
                if $0.contains("isn't shared") { tell.finish() }
            }
            giveUpLater(tell)
            for await _ in said {}
            #expect(running.output.withLock { $0 }.contains("Serve is not enabled on your tailnet."))
            go.release()
            #expect(await running.exitCode() == 0)
        }
    }

    @Test func aFolderIsServedUntilASignal() async throws {
        try await withFolder { folder in
            try "<p>hello</p>".write(to: folder.appending(path: "index.html"), atomically: true, encoding: .utf8)
            let port = try #require(LoopbackPortPicker.pick())
            let (said, tell) = AsyncStream.makeStream(of: Void.self)
            let running = Running(ServerRun(kind: .static, port: port, root: folder.path)) {
                if $0.contains("Press Ctrl-C") { tell.finish() }
            }
            giveUpLater(tell)
            for await _ in said {}
            #expect(LoopbackListener.isAnsweringOnIPv4(on: port))
            running.send(SIGHUP)
            #expect(await running.exitCode() == 128 + SIGHUP)
            #expect(!LoopbackListener.isAnswering(on: port))
        }
    }

    @Test func theDescriptionSurvivesTheCommandLine() throws {
        let run = ServerRun(kind: .static, port: 8080, title: "a \"b\"", root: "/tmp/it's here", reloads: false, share: .init(tailscale: "/x/tailscale", dnsName: "a.ts.net"))
        #expect(ServerRun.parse(run.json) == run)
        #expect(ServerRun.parse("{}") == nil)
    }
}
