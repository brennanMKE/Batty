// ProgramLaunchGuardTests.swift

@testable import BattyKit
@testable import BattyHostTerminals
import Foundation
import Testing

/// `BattyTestBootstrap` asks `ProgramLaunchGuard` before any `Process` starts, so no test can
/// start a program of whoever is using this Mac.
@Suite nonisolated struct ProgramLaunchGuardTests {
    private static let home = NSHomeDirectory()

    @Test(arguments: [
        [home + "/.lmstudio/bin/lms", "log", "stream"], ["/usr/local/bin/lms"], ["/opt/homebrew/bin/lms", "ps"],
        ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "status"], ["/opt/homebrew/bin/belfry"],
        ["/usr/bin/log", "stream"], ["/usr/bin/open", "/Applications"], ["/bin/launchctl", "print", "gui/501"], ["/usr/bin/pkill", "x"],
        ["/usr/bin/defaults", "read"], ["/usr/bin/say", "x"], ["/usr/sbin/networksetup"], ["/bin/kill", "1"], ["/usr/bin/env", "defaults", "read"],
        ["/usr/bin/env", "lms-not-there"], ["/usr/bin/env", "-i", "A=b", "/opt/homebrew/bin/lms"], ["/usr/bin/env", "open"],
        ["/usr/bin/env", "git", "--no-optional-locks", "-C", home + "/a/repo", "status"], ["/usr/bin/env", "git", "config", "--global", "a.b", "c"],
        [""],
    ])
    func refuses(command: [String]) {
        #expect(ProgramLaunchGuard.refusal(executable: command[0], arguments: Array(command.dropFirst())) != nil)
    }

    @Test(arguments: [
        ["/bin/sh", "-c", "exit 0"], ["/bin/cat"], ["/usr/bin/xcrun", "swiftc"], ["/usr/bin/codesign"],
        ["/usr/bin/env"], ["/usr/bin/env", "A=b", "cat"],
        ["/usr/bin/env", "git", "-C", "/", "status"], ["/usr/bin/env", "git", "-C", home, "status"], ["/usr/bin/env", "git", "-C", NSTemporaryDirectory() + "repo", "status"],
        [NSTemporaryDirectory() + "batty-tests/x/tool"], ["/nonexistent/lms", "ps"],
    ])
    func allows(command: [String]) {
        #expect(ProgramLaunchGuard.refusal(executable: command[0], arguments: Array(command.dropFirst())) == nil)
    }

    /// A fixture's `git` names its folder this way instead of with `-C`.
    @Test func gitIsCheckedByItsWorkingDirectory() {
        func refusal(in directory: String) -> String? {
            ProgramLaunchGuard.refusal(executable: "/usr/bin/env", arguments: ["git", "init"], directory: directory)
        }
        #expect(refusal(in: Self.home) != nil)
        #expect(refusal(in: Self.home + "/a/repo") != nil)
        #expect(refusal(in: NSTemporaryDirectory() + "repo") == nil)
    }

    /// A link that a test made leads to the user's program all the same.
    @Test func aLinkIsJudgedByWhatItLeadsTo() throws {
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("guard-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/usr/bin/open"))
        defer { try? FileManager.default.removeItem(at: link) }
        #expect(ProgramLaunchGuard.refusal(executable: link.path, arguments: []) != nil)
    }

    /// The program doesn't exist, so nothing would start without the guard either.
    @Test func startingAUsersProgramFailsTheTest() {
        let missing = URL(fileURLWithPath: Self.home + "/.lmstudio/bin/lms-\(UUID().uuidString)")
        let process = LMStudioCLI.makeLogStreamProcess(executableURL: missing, source: "model", includeStats: true)
        var domain: String?
        withKnownIssue {
            do { try process.run() } catch { domain = (error as NSError).domain }
        } matching: { issue in
            issue.description.contains("must not start")
        }
        #expect(domain == "BattyTestBootstrap")

        domain = nil
        withKnownIssue {
            do { _ = try Process.run(missing, arguments: []) } catch { domain = (error as NSError).domain }
        } matching: { issue in
            issue.description.contains("must not start")
        }
        #expect(domain == "BattyTestBootstrap")
    }

    /// The guard sees only `Process`.
    @Test func onlyTheKnownSourcesStartProgramsAnotherWay() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var found: Set<String> = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            guard source.contains("posix_spawn") || source.contains("popen") else { continue }
            if source.contains(/\b(posix_spawnp?|popen)\(/) { found.insert(url.lastPathComponent) }
        }
        #expect(found == ["HostRelauncher.swift", "HostHandoffProbe.swift", "ServerRun.swift"])
    }
}
