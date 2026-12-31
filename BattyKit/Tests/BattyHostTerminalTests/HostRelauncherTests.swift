// HostRelauncherTests.swift

@testable import BattyHostTerminals
@testable import BattyHostTestSupport
import Darwin
import Foundation
import Testing

nonisolated struct HostRelauncherOutcomeTests {
    @Test func openingMeansThisLaunchIsTheRestarts() {
        #expect(HostRelauncher.parse("started\nopening /Applications/Batty Beta.app\n") == .opened(target: "/Applications/Batty Beta.app"))
        #expect(HostRelauncher.parse("started\nopening -b co.sstools.Batty.beta\n") == .opened(target: "-b co.sstools.Batty.beta"))
    }

    @Test func failedOpenKeepsItsStatusAndOutput() {
        let text = "started\nopening /x.app\nLSOpenURLsWithRole() failed\nwith error -10810\nopen=1\n"
        #expect(HostRelauncher.parse(text) == .openFailed(status: 1, output: "LSOpenURLsWithRole() failed with error -10810"))
    }

    @Test func waiterThatNeverOpenedIsReported() {
        #expect(HostRelauncher.parse("started\n") == .stoppedBeforeOpen(lastStep: "started"))
        #expect(HostRelauncher.parse("") == .stoppedBeforeOpen(lastStep: "nothing"))
    }

    @Test func reportRemovesTheFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("relauncher-\(UUID().uuidString).txt")
        try Data("started\nopening /x.app\n".utf8).write(to: url)
        #expect(HostRelauncher.reportPreviousRestart(outcomeURL: url) == .opened(target: "/x.app"))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(HostRelauncher.reportPreviousRestart(outcomeURL: url) == nil)
    }
}

/// Runs the real script through the real detached spawn. A `cat` child
/// stands in for the app; closing its stdin is the "quit". `open` is
/// replaced so nothing is launched.
nonisolated struct HostRelauncherProcessTests {
    private struct Run {
        var status: Int32
        var outcome: String
        var relauncherSession: pid_t
        var relauncherGroup: pid_t
        var relauncher: pid_t
    }

    private func run(bundlePath: String?, openTool: String) async throws -> Run {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("relauncher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bundle = dir.appendingPathComponent("Batty Test.app", isDirectory: true)
        if bundlePath == nil {
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        }
        let outcome = dir.appendingPathComponent(HostRelauncher.outcomeFileName)

        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/bin/cat")
        let stdin = Pipe()
        app.standardInput = stdin
        app.standardOutput = FileHandle.nullDevice
        try app.run()

        let request = HostRelauncher.Request(
            pid: app.processIdentifier,
            bundlePath: bundlePath ?? bundle.path,
            bundleIdentifier: "co.sstools.Batty.test",
            outcomePath: outcome.path,
            openTool: openTool
        )
        let child = try HostRelauncher.spawnDetached(HostRelauncher.arguments(for: request)).get()
        let session = getsid(child)
        let group = getpgid(child)

        let exited = await awaitBounded {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let source = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: DispatchQueue(label: "HostRelauncherProcessTests"))
                source.setEventHandler {
                    source.cancel()
                    continuation.resume()
                }
                source.activate()
                try? stdin.fileHandleForWriting.close()
            }
        }
        #expect(exited)
        var status: Int32 = 0
        let reaped = waitpid(child, &status, exited ? 0 : WNOHANG)
        let text = (try? String(contentsOf: outcome, encoding: .utf8)) ?? ""
        return Run(status: reaped == child ? status : -1, outcome: text, relauncherSession: session, relauncherGroup: group, relauncher: child)
    }

    @Test func waitsForTheAppThenOpensTheBundleFromItsOwnSession() async throws {
        let result = try await run(bundlePath: nil, openTool: "/bin/echo")
        #expect(result.relauncherSession == result.relauncher)
        #expect(result.relauncherGroup == result.relauncher)
        #expect(result.relauncherSession != getsid(0))
        #expect(result.relauncherGroup != getpgrp())
        #expect(result.status == 0)
        let lines = result.outcome.split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(lines.first == "started")
        #expect(lines.last?.hasPrefix("opening /") == true)
        #expect(lines.last?.hasSuffix("/Batty Test.app") == true)
    }

    @Test func aMissingBundleIsOpenedByBundleID() async throws {
        let result = try await run(bundlePath: "/nonexistent/Batty Gone.app", openTool: "/bin/echo")
        #expect(result.outcome == "started\nopening -b co.sstools.Batty.test\n")
    }

    @Test func aFailedOpenIsRecorded() async throws {
        let result = try await run(bundlePath: nil, openTool: "/usr/bin/false")
        #expect(HostRelauncher.parse(result.outcome) == .openFailed(status: 1, output: ""))
    }
}
