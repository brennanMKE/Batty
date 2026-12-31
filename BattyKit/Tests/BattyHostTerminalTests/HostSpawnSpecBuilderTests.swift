// HostSpawnSpecBuilderTests.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
import Foundation
import HostProtocol
import Testing

struct HostSpawnSpecBuilderTests {
    private let resources = "/App.app/Contents/Resources/Ghostty"

    private func inputs(shell: String = "/bin/zsh", base: [String: String] = ["PATH": "/usr/bin:/bin"], command: String? = nil, cwd: String? = "/tmp/work", paneID: UUID? = UUID(), sessionID: UUID? = UUID(), resources: String? = "/App.app/Contents/Resources/Ghostty", bundleIdentifier: String? = "co.sstools.Batty.beta") -> HostSpawnInputs {
        HostSpawnInputs(
            tabID: UUID(),
            paneID: paneID,
            sessionID: sessionID,
            commandOverride: command,
            shell: shell,
            workingDirectory: cwd,
            baseEnvironment: base,
            resourcesDirectory: resources,
            homeDirectory: "/Users/me",
            bundlePath: "/App.app",
            cursorBlink: true,
            termProgramVersion: "1.3.2-test",
            bundleIdentifier: bundleIdentifier
        )
    }

    @Test func zshGetsLoginArgv0AndZdotdir() {
        let spec = HostSpawnSpecBuilder.build(inputs(), cols: 80, rows: 24)
        #expect(spec.path == "/bin/zsh")
        #expect(spec.argv == ["-zsh"])
        #expect(spec.env["ZDOTDIR"] == resources + "/shell-integration/zsh")
        #expect(spec.env["GHOSTTY_ZSH_ZDOTDIR"] == nil)
        #expect(spec.cols == 80 && spec.rows == 24)
    }

    @Test func existingZdotdirMovesToGhosttyZshZdotdir() {
        let spec = HostSpawnSpecBuilder.build(inputs(base: ["ZDOTDIR": "/Users/me/.config/zsh"]), cols: 80, rows: 24)
        #expect(spec.env["GHOSTTY_ZSH_ZDOTDIR"] == "/Users/me/.config/zsh")
        #expect(spec.env["ZDOTDIR"] == resources + "/shell-integration/zsh")
    }

    @Test func bashGetsPosixAndEnvInjection() {
        let spec = HostSpawnSpecBuilder.build(inputs(shell: "/opt/homebrew/bin/bash", base: ["ENV": "/Users/me/.shrc"]), cols: 80, rows: 24)
        #expect(spec.argv == ["-bash", "--posix"])
        #expect(spec.env["ENV"] == resources + "/shell-integration/bash/ghostty.bash")
        #expect(spec.env["GHOSTTY_BASH_INJECT"] == "1")
        #expect(spec.env["GHOSTTY_BASH_ENV"] == "/Users/me/.shrc")
        #expect(spec.env["HISTFILE"] == "/Users/me/.bash_history")
        #expect(spec.env["GHOSTTY_BASH_UNEXPORT_HISTFILE"] == "1")
    }

    @Test func systemBashGetsNoInjection() {
        let spec = HostSpawnSpecBuilder.build(inputs(shell: "/bin/bash"), cols: 80, rows: 24)
        #expect(spec.argv == ["-bash"])
        #expect(spec.env["ENV"] == nil)
        #expect(spec.env["GHOSTTY_BASH_INJECT"] == nil)
    }

    @Test func fishGetsNoInjection() {
        let spec = HostSpawnSpecBuilder.build(inputs(shell: "/opt/homebrew/bin/fish"), cols: 80, rows: 24)
        #expect(spec.argv == ["-fish"])
        #expect(spec.env["ZDOTDIR"] == nil)
        #expect(spec.env["ENV"] == nil)
        #expect(spec.env["GHOSTTY_SHELL_FEATURES"] != nil)
    }

    @Test func commandOverrideUsesBashExecL() {
        let spec = HostSpawnSpecBuilder.build(inputs(command: "htop -d 5"), cols: 80, rows: 24)
        #expect(spec.path == "/bin/bash")
        #expect(spec.argv == ["/bin/bash", "--noprofile", "--norc", "-c", "exec -l htop -d 5"])
        #expect(spec.env["ZDOTDIR"] == nil)
    }

    @Test func battyIDsPresentOnlyWhenKnown() {
        let known = inputs()
        let spec = HostSpawnSpecBuilder.build(known, cols: 80, rows: 24)
        #expect(spec.env["BATTY_TAB_ID"] == known.tabID.uuidString)
        #expect(spec.env["BATTY_PANE_ID"] == known.paneID?.uuidString)
        #expect(spec.env["BATTY_SESSION_ID"] == known.sessionID?.uuidString)
        let unknown = HostSpawnSpecBuilder.build(inputs(paneID: nil, sessionID: nil), cols: 80, rows: 24)
        #expect(unknown.env["BATTY_TAB_ID"] != nil)
        #expect(unknown.env["BATTY_PANE_ID"] == nil)
        #expect(unknown.env["BATTY_SESSION_ID"] == nil)
    }

    @Test func termAndTerminfoPointIntoBundle() {
        let spec = HostSpawnSpecBuilder.build(inputs(), cols: 80, rows: 24)
        #expect(spec.env["TERM"] == "xterm-ghostty")
        #expect(spec.env["TERMINFO"] == "/App.app/Contents/Resources/terminfo")
        #expect(spec.env["GHOSTTY_RESOURCES_DIR"] == resources)
        #expect(spec.env["COLORTERM"] == "truecolor")
        #expect(spec.env["TERM_PROGRAM"] == "ghostty")
        #expect(spec.env["TERM_PROGRAM_VERSION"] == "1.3.2-test")
        #expect(spec.env["GHOSTTY_SHELL_FEATURES"] == "cursor:blink,path,ssh-env,title")
    }

    @Test func noResourcesFallsBackToXterm256() {
        let spec = HostSpawnSpecBuilder.build(inputs(resources: nil), cols: 80, rows: 24)
        #expect(spec.env["TERM"] == "xterm-256color")
        #expect(spec.env["TERMINFO"] == nil)
        #expect(spec.env["ZDOTDIR"] == nil)
    }

    @Test func pathUsesCLIPathSeam() {
        let spec = HostSpawnSpecBuilder.build(inputs(base: ["PATH": "/usr/bin:/App.app/Contents/MacOS:/bin"]), cols: 80, rows: 24)
        #expect(spec.env["PATH"] == TabRuntimeCLIPathSeam.injectedPath(basePath: "/usr/bin:/App.app/Contents/MacOS:/bin", bundlePath: "/App.app"))
        #expect(spec.env["PATH"] == "/usr/bin:/bin:/App.app/Contents/Resources/bin")
    }

    @Test func noGhosttyBinDir() {
        let spec = HostSpawnSpecBuilder.build(inputs(base: ["GHOSTTY_BIN_DIR": "/x", "GHOSTTY_SURFACE_ID": "0x1", "VTE_VERSION": "7000"]), cols: 80, rows: 24)
        #expect(spec.env["GHOSTTY_BIN_DIR"] == nil)
        #expect(spec.env["GHOSTTY_SURFACE_ID"] == nil)
        #expect(spec.env["VTE_VERSION"] == nil)
    }

    @Test func inheritedEnvironmentIsKept() {
        let spec = HostSpawnSpecBuilder.build(inputs(base: ["LANG": "en_US.UTF-8", "SSH_AUTH_SOCK": "/tmp/agent", "PATH": "/bin"]), cols: 80, rows: 24)
        #expect(spec.env["LANG"] == "en_US.UTF-8")
        #expect(spec.env["SSH_AUTH_SOCK"] == "/tmp/agent")
    }

    /// The fixture lists what the exec backend adds. Everything it adds must
    /// be built here, except the two keys only libghostty can know or that
    /// Batty removes on purpose; anything extra must be a shell-integration
    /// key the integration script unsets.
    @Test func keySetMatchesExecFixture() throws {
        let url = try #require(Bundle.module.url(forResource: "exec-tab-env", withExtension: "txt", subdirectory: "Fixtures"))
        let fixtureKeys = Set(try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            .filter { !$0.hasPrefix("#") && $0.contains("=") }
            .map { String($0.split(separator: "=", maxSplits: 1)[0]) })
        let spec = HostSpawnSpecBuilder.build(inputs(base: [:]), cols: 80, rows: 24)
        let built = Set(spec.env.keys)
        #expect(fixtureKeys.subtracting(built) == ["GHOSTTY_BIN_DIR", "GHOSTTY_SURFACE_ID"])
        #expect(built.subtracting(fixtureKeys) == ["ZDOTDIR"])
    }

    @Test func setsBattyBundleID() {
        #expect(HostSpawnSpecBuilder.build(inputs(), cols: 80, rows: 24).env["BATTY_BUNDLE_ID"] == "co.sstools.Batty.beta")
        #expect(HostSpawnSpecBuilder.build(inputs(bundleIdentifier: nil), cols: 80, rows: 24).env["BATTY_BUNDLE_ID"] == nil)
    }

    @Test func cwdFallsBackToHome() {
        #expect(HostSpawnSpecBuilder.build(inputs(cwd: nil), cols: 80, rows: 24).cwd == "/Users/me")
        #expect(HostSpawnSpecBuilder.build(inputs(cwd: ""), cols: 80, rows: 24).cwd == "/Users/me")
        let spec = HostSpawnSpecBuilder.build(inputs(cwd: "/tmp/work"), cols: 80, rows: 24)
        #expect(spec.cwd == "/tmp/work")
        #expect(spec.env["PWD"] == "/tmp/work")
    }
}
