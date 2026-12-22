// RemoteNotify.swift

import BattyCLICore
import BattyXPCCore
import Darwin
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteNotify")

/// `batty notify` in a remote terminal: the notification goes out in the
/// terminal's own output, which reaches every Mac showing it. It never
/// contacts the server's Batty, whatever fails.
///
/// The process table, the tmux query and the writer have no defaults: a test
/// that combined the live ones would write to the terminal it runs in.
nonisolated struct RemoteNotify {
    struct Reply: Codable, Equatable {
        var result = "sent"
        var route = "terminal"
        var host: String?
        var terminalID: String
        var truncated: Bool
        /// Why the channel wasn't used; nil when there is none.
        var reason: String?
    }

    struct Failure: Error, Equatable {
        let message: String
    }

    let context: BelfryTerminalContext
    let environment: [String: String]
    let own: ServiceNames.Variant
    let processID: pid_t
    let processTable: (pid_t) -> ProcessEntry?
    /// Runs `tmux` with these arguments; nil when it fails or doesn't answer.
    let tmux: ([String]) -> String?
    let write: (Data, String) throws(TerminalDeviceWriter.WriteError) -> Void

    static func live(context: BelfryTerminalContext, environment: [String: String]) -> RemoteNotify {
        RemoteNotify(
            context: context, environment: environment, own: ServiceNames.current, processID: getpid(),
            processTable: LiveProcessTable.entry,
            tmux: { BoundedCommand.output(executable: "/usr/bin/env", arguments: ["tmux"] + $0, timeout: 2) },
            write: { data, path throws(TerminalDeviceWriter.WriteError) in
                // Otherwise `stty tostop` stops a background job here.
                signal(SIGTTOU, SIG_IGN)
                try TerminalDeviceWriter.write(data, to: path, deadline: .now + .seconds(2))
            }
        )
    }

    func send(title: String, body: String?, tab: String?) throws(Failure) -> Reply {
        guard let notification = TerminalNotification(title: title, body: body) else {
            throw Failure(message: NotifyCommand.emptyTitleMessage)
        }
        guard tab == nil else {
            throw failure("--tab isn't available in a remote terminal; the notification goes to the Tab showing this terminal.")
        }
        let location = RemoteTerminalLocator.locate(from: processID, table: processTable)
        guard let path = location.devicePath else {
            throw failure("can't find this terminal: neither this command nor its parent processes have one (a background or detached process?).")
        }
        guard !location.isInsideScreen else {
            throw failure("GNU screen doesn't pass notifications on.")
        }
        var bytes = notification.sequence
        if location.isInsideTmux {
            guard tmux(tmuxQuery)?.trimmingCharacters(in: .whitespacesAndNewlines) != "off" else {
                throw failure("tmux drops notifications unless passthrough is on; run \"tmux set -g allow-passthrough all\" and try again.")
            }
            bytes = TerminalNotification.tmuxPassthrough(bytes)
        }
        do {
            try write(bytes, path)
        } catch {
            logger.error("notify: \(path, privacy: .public): \(error.reason, privacy: .public)")
            throw failure("can't write to this terminal (\(path): \(error.reason)).")
        }
        return Reply(host: context.host, terminalID: context.terminalID, truncated: notification.isTruncated)
    }

    static func plainText(_ reply: Reply) -> String {
        let sent = "batty: sent \(reply.host.map { "from \($0) " } ?? "")"
        return sent + (reply.reason == nil
            ? "to the Mac showing this terminal" : "through this terminal's output; no Batty confirmed it")
    }

    static func jsonText(_ reply: Reply) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(reply), as: UTF8.self)
    }

    private var tmuxQuery: [String] {
        let pane = environment["TMUX_PANE"].flatMap { $0.isEmpty ? nil : ["-t", $0] } ?? []
        return ["show-options", "-Apv"] + pane + ["allow-passthrough"]
    }

    private func failure(_ sentence: String) -> Failure {
        Failure(message: "batty: notify: \(sentence) \(own.appProductName) on \(context.hostLabel) was not used.")
    }
}

nonisolated enum TerminalDeviceWriter {
    struct WriteError: Error, Equatable {
        let reason: String
    }

    /// Waits while the terminal is full or paused, until `deadline`.
    static func write(_ data: Data, to path: String, deadline: ContinuousClock.Instant) throws(WriteError) {
        let fd = open(path, O_WRONLY | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw lastError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFCHR, isatty(fd) == 1 else {
            throw WriteError(reason: "not a terminal")
        }
        let bytes = [UInt8](data)
        var sent = 0
        while sent < bytes.count {
            guard try waitUntilWritable(fd, deadline: deadline) else {
                throw WriteError(reason: "it is full or paused")
            }
            let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, bytes.count - sent) }
            if count > 0 {
                sent += count
            } else if count < 0, errno != EAGAIN, errno != EINTR {
                throw lastError()
            }
        }
    }

    /// `select`, not `poll`: on macOS `poll` answers POLLNVAL for `/dev/tty`.
    private static func waitUntilWritable(_ fd: Int32, deadline: ContinuousClock.Instant) throws(WriteError) -> Bool {
        guard fd < FD_SETSIZE else { throw WriteError(reason: "too many open files") }
        while true {
            let left = max(.zero, ContinuousClock.now.duration(to: deadline)).components
            var timeout = timeval(tv_sec: Int(left.seconds), tv_usec: Int32(left.attoseconds / 1_000_000_000_000))
            var set = fd_set()
            withUnsafeMutableBytes(of: &set) { $0.bindMemory(to: Int32.self)[Int(fd / 32)] = Int32(bitPattern: 1 << UInt32(fd % 32)) }
            let ready = select(fd + 1, nil, &set, nil, &timeout)
            if ready >= 0 { return ready > 0 }
            guard errno == EINTR else { throw lastError() }
        }
    }

    private static func lastError() -> WriteError {
        WriteError(reason: String(cString: strerror(errno)))
    }
}

nonisolated enum BoundedCommand {
    /// Standard output of a command with a short answer, or nil when it
    /// can't start, fails, or is still running after `timeout` seconds.
    static func output(executable: String, arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        guard (try? process.run()) != nil else { return nil }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
    }
}
