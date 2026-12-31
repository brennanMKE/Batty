// HostSpawnSpecBuilder.swift

import Foundation
import HostProtocol
import BattySystemSupport
import BattyXPCCore
import BattyServe
import BattyPaneModel
import PTYShim
import BattyCLICore

/// What the app knows about a Tab when its Terminal Session must start on a
/// PTY Batty owns: the inputs libghostty's exec backend would have used.
nonisolated package struct HostSpawnInputs: Sendable, Equatable {
    package var tabID: UUID
    package var paneID: UUID?
    package var sessionID: UUID?
    package var commandOverride: String?
    package var shell: String
    package var workingDirectory: String?
    /// What an exec-backend child inherits: the app's own environment.
    package var baseEnvironment: [String: String]
    /// `GhosttyRuntimeResources.directoryURL`, the `.../Ghostty` directory.
    package var resourcesDirectory: String?
    package var homeDirectory: String
    package var bundlePath: String
    package var cursorBlink: Bool
    package var termProgramVersion: String
    /// Set as `BATTY_BUNDLE_ID`, as the exec backend's `env` config does.
    package var bundleIdentifier: String? = nil

    package init(tabID: UUID, paneID: UUID? = nil, sessionID: UUID? = nil, commandOverride: String? = nil, shell: String, workingDirectory: String? = nil, baseEnvironment: [String: String], resourcesDirectory: String? = nil, homeDirectory: String, bundlePath: String, cursorBlink: Bool, termProgramVersion: String, bundleIdentifier: String? = nil) {
        self.tabID = tabID
        self.paneID = paneID
        self.sessionID = sessionID
        self.commandOverride = commandOverride
        self.shell = shell
        self.workingDirectory = workingDirectory
        self.baseEnvironment = baseEnvironment
        self.resourcesDirectory = resourcesDirectory
        self.homeDirectory = homeDirectory
        self.bundlePath = bundlePath
        self.cursorBlink = cursorBlink
        self.termProgramVersion = termProgramVersion
        self.bundleIdentifier = bundleIdentifier
    }
}

/// Reproduces what libghostty's `termio.Exec` and `shell_integration.zig`
/// do at spawn, at the pinned ref, minus `GHOSTTY_BIN_DIR` (#0364) and
/// `GHOSTTY_SURFACE_ID` (a surface pointer only libghostty knows). The
/// helper does not go through `/usr/bin/login`, so the shell is started as a
/// login shell by argv0 instead.
nonisolated enum HostSpawnSpecBuilder {
    /// Batty declares `shell-integration-features = ssh-env` on top of
    /// libghostty's defaults (`cursor`, `path`, `title` on; `sudo`,
    /// `ssh-terminfo` off), sorted the way `setupFeatures` sorts them.
    static func shellFeatures(cursorBlink: Bool) -> String {
        "cursor:\(cursorBlink ? "blink" : "steady"),path,ssh-env,title"
    }

    static func build(_ inputs: HostSpawnInputs, cols: UInt16, rows: UInt16) -> SpawnSpec {
        var env = inputs.baseEnvironment
        env.removeValue(forKey: "VTE_VERSION")
        env.removeValue(forKey: "GHOSTTY_BIN_DIR")
        env.removeValue(forKey: "GHOSTTY_SURFACE_ID")

        if let resources = inputs.resourcesDirectory {
            env["GHOSTTY_RESOURCES_DIR"] = resources
            env["TERM"] = "xterm-ghostty"
            env["TERMINFO"] = (resources as NSString).deletingLastPathComponent + "/terminfo"
            env["XDG_DATA_DIRS"] = appending(env["XDG_DATA_DIRS"] ?? "/usr/local/share:/usr/share", resources + "/..")
            env["MANPATH"] = (env["MANPATH"] ?? "") + ":" + resources + "/../man"
        } else {
            env["TERM"] = "xterm-256color"
        }
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "ghostty"
        env["TERM_PROGRAM_VERSION"] = inputs.termProgramVersion
        env["GHOSTTY_SHELL_FEATURES"] = shellFeatures(cursorBlink: inputs.cursorBlink)

        env["BATTY_TAB_ID"] = inputs.tabID.uuidString
        if let paneID = inputs.paneID { env["BATTY_PANE_ID"] = paneID.uuidString }
        if let sessionID = inputs.sessionID { env["BATTY_SESSION_ID"] = sessionID.uuidString }
        if let entry = BattyContextEnvironment.bundleIDEntry(inputs.bundleIdentifier) {
            env[BattyContextEnvironment.bundleIDKey] = String(entry.dropFirst(BattyContextEnvironment.bundleIDKey.count + 1))
        }
        env["PATH"] = TabRuntimeCLIPathSeam.injectedPath(basePath: inputs.baseEnvironment["PATH"], bundlePath: inputs.bundlePath)

        let cwd = inputs.workingDirectory.flatMap { $0.isEmpty ? nil : $0 } ?? inputs.homeDirectory
        env["PWD"] = cwd

        if let command = inputs.commandOverride, !command.isEmpty {
            return SpawnSpec(path: "/bin/bash", argv: ["/bin/bash", "--noprofile", "--norc", "-c", "exec -l \(command)"], env: env, cwd: cwd, cols: cols, rows: rows)
        }

        let shell = inputs.shell.isEmpty ? "/bin/zsh" : inputs.shell
        let name = (shell as NSString).lastPathComponent
        var argv = ["-\(name)"]
        if let resources = inputs.resourcesDirectory {
            switch name {
            case "zsh":
                if let existing = inputs.baseEnvironment["ZDOTDIR"] {
                    env["GHOSTTY_ZSH_ZDOTDIR"] = existing
                }
                env["ZDOTDIR"] = resources + "/shell-integration/zsh"
            // Apple's /bin/bash 3.2 disables the ENV startup path, so
            // libghostty skips it too.
            case "bash" where shell != "/bin/bash":
                argv.append("--posix")
                if let existing = inputs.baseEnvironment["ENV"] {
                    env["GHOSTTY_BASH_ENV"] = existing
                }
                env["ENV"] = resources + "/shell-integration/bash/ghostty.bash"
                env["GHOSTTY_BASH_INJECT"] = "1"
                if env["HISTFILE"] == nil {
                    env["HISTFILE"] = inputs.homeDirectory + "/.bash_history"
                    env["GHOSTTY_BASH_UNEXPORT_HISTFILE"] = "1"
                }
            default:
                break
            }
        }
        return SpawnSpec(path: shell, argv: argv, env: env, cwd: cwd, cols: cols, rows: rows)
    }

    private static func appending(_ list: String, _ entry: String) -> String {
        list.isEmpty ? entry : list + ":" + entry
    }
}
