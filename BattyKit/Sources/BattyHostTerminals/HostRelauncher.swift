// HostRelauncher.swift

import Darwin
import Foundation
import OSLog
import BattyXPCCore
import BattyServe
import BattySystemSupport
import BattyPaneModel
import HostProtocol
import PTYShim
import BattyCLICore

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostRelauncher")

/// The waiter File › Restart leaves behind (#0696, decision 4): a `/bin/sh`
/// in its own session that waits for the app's pid to exit, then opens the
/// bundle again. It records each step in an outcome file, which the next
/// launch reads and logs, so a Restart that didn't relaunch shows why in
/// `log show`.
nonisolated package enum HostRelauncher {
    package static let outcomeFileName = "restart-relauncher.txt"

    package struct Request: Sendable, Equatable {
        package var pid: pid_t
        package var bundlePath: String
        package var bundleIdentifier: String
        package var outcomePath: String
        var openTool = "/usr/bin/open"

        package init(pid: pid_t, bundlePath: String, bundleIdentifier: String, outcomePath: String, openTool: String = "/usr/bin/open") {
            self.pid = pid
            self.bundlePath = bundlePath
            self.bundleIdentifier = bundleIdentifier
            self.outcomePath = outcomePath
            self.openTool = openTool
        }
    }

    /// `$1` pid, `$2` bundle path, `$3` bundle id, `$4` outcome file, `$5`
    /// the `open` tool. Constant script, positional values: no injection.
    /// `caffeinate -w` waits with a kqueue `NOTE_EXIT`; the `kill -0` loop
    /// only covers caffeinate failing. A bundle that is gone (moved, or an
    /// App Translocation mount torn down) is opened by bundle id instead.
    /// Success writes nothing after `opening`: the new app may already be
    /// reading and removing the file.
    package static let script = #"""
        out="$4"
        echo started > "$out"
        /usr/bin/caffeinate -w "$1" 2>/dev/null
        while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.1; done
        if [ -d "$2" ]; then
            echo "opening $2" >> "$out"
            res=$("$5" -n "$2" 2>&1)
        else
            echo "opening -b $3" >> "$out"
            res=$("$5" -n -b "$3" 2>&1)
        fi
        st=$?
        if [ "$st" -ne 0 ]; then printf '%s\nopen=%s\n' "$res" "$st" >> "$out"; fi
        exit "$st"
        """#

    package static func arguments(for request: Request) -> [String] {
        ["/bin/sh", "-c", script, "batty-restart", String(request.pid), request.bundlePath, request.bundleIdentifier, request.outcomePath, request.openTool]
    }

    /// Starts `argv` with `posix_spawn` in a new session (`POSIX_SPAWN_SETSID`,
    /// so it is in no process group or session of the app), default signal
    /// handling, an empty signal mask, stdio on `/dev/null`, and no other
    /// inherited descriptors. Returns the child's pid, or the errno.
    package static func spawnDetached(_ argv: [String]) -> Result<pid_t, POSIXError> {
        guard let path = argv.first else { return .failure(POSIXError(.EINVAL)) }
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        var all = sigset_t()
        var none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attr, &all)
        posix_spawnattr_setsigmask(&attr, &none)
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attr, Int16(flags))

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)

        let cArgs = argv.map { strdup($0) }
        defer { cArgs.forEach { free($0) } }
        var argvPointers = cArgs + [nil]
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &actions, &attr, &argvPointers, environ)
        guard rc == 0 else { return .failure(POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO)) }
        return .success(pid)
    }

    /// The bundle to open again. Under App Translocation the running path is
    /// a randomized mount that goes away with the app, so the original
    /// location is used.
    package static func relaunchPath(for bundleURL: URL) -> String {
        Translocation.originalURL(for: bundleURL)?.path ?? bundleURL.path
    }

    // MARK: - Outcome

    package enum Outcome: Equatable, Sendable {
        /// `open` was running or succeeded: this launch is the Restart's.
        case opened(target: String)
        /// `open` ran and failed.
        case openFailed(status: Int32, output: String)
        /// The waiter stopped before `open` (killed, or the old app never
        /// exited).
        case stoppedBeforeOpen(lastStep: String)
    }

    package static func parse(_ text: String) -> Outcome {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard let last = lines.last else { return .stoppedBeforeOpen(lastStep: "nothing") }
        if last.hasPrefix("open=") {
            let status = Int32(last.dropFirst("open=".count)) ?? -1
            let output = lines.drop { !$0.hasPrefix("opening") }.dropFirst().dropLast().joined(separator: " ")
            return .openFailed(status: status, output: output)
        }
        if last.hasPrefix("opening ") {
            return .opened(target: String(last.dropFirst("opening ".count)))
        }
        return .stoppedBeforeOpen(lastStep: last)
    }

    /// At launch: logs what the last Restart's waiter recorded, then removes
    /// the file. Nothing when there was no Restart.
    @discardableResult
    package static func reportPreviousRestart(outcomeURL: URL) -> Outcome? {
        guard let data = try? Data(contentsOf: outcomeURL) else { return nil }
        try? FileManager.default.removeItem(at: outcomeURL)
        let outcome = parse(String(decoding: data, as: UTF8.self))
        switch outcome {
        case .opened(let target):
            logger.notice("restart: this launch was started by File › Restart (opened \(target, privacy: .public))")
        case .openFailed(let status, let output):
            logger.error("restart: the last Restart's relauncher couldn't open Batty (open exit \(status, privacy: .public)): \(output, privacy: .public)")
        case .stoppedBeforeOpen(let lastStep):
            logger.error("restart: the last Restart's relauncher stopped before opening Batty (last step: \(lastStep, privacy: .public))")
        }
        return outcome
    }
}

/// `SecTranslocate` is exported by Security.framework but its header is not
/// public, so the two calls are looked up at run time. Absent symbols mean
/// "not translocated".
nonisolated private enum Translocation {
    private typealias IsTranslocated = @convention(c) (CFURL, UnsafeMutablePointer<Bool>, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Bool
    private typealias OriginalPath = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?

    static func originalURL(for url: URL) -> URL? {
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY | RTLD_NOLOAD),
              let isSym = dlsym(handle, "SecTranslocateIsTranslocatedURL"),
              let originalSym = dlsym(handle, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        let isTranslocated = unsafeBitCast(isSym, to: IsTranslocated.self)
        let originalPath = unsafeBitCast(originalSym, to: OriginalPath.self)
        var translocated = false
        guard isTranslocated(url as CFURL, &translocated, nil), translocated,
              let original = originalPath(url as CFURL, nil)?.takeRetainedValue() else { return nil }
        logger.notice("restart: running translocated; relaunching the original at \((original as URL).path, privacy: .public)")
        return original as URL
    }
}
