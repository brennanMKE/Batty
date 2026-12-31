// LogsTestSupport.swift

import Foundation
@testable import BattyKit

/// ndjson lines in the shape `log stream --style ndjson` writes them (fields trimmed to the ones
/// Batty reads plus a few it ignores).
nonisolated enum LogsFixtures {
    static let banner = "Filtering the log data using \"subsystem == \\\"com.example\\\"\""

    /// Copied from real `log show --style ndjson` output for launchd.
    static let launchdLine = #"{"timezoneName":"","messageType":"Default","eventType":"logEvent","source":null,"launchPersonaName":"","formatString":"","userID":2863311530,"activityIdentifier":0,"subsystem":"","category":"","personaType":0,"threadID":570127843,"launchPersonaType":0,"senderImageUUID":"D339377B-2AD6-3AED-8AF7-2A437F8C71FE","launchPersonaID":0,"backtrace":{"frames":[{"imageOffset":245888,"imageUUID":"D339377B-2AD6-3AED-8AF7-2A437F8C71FE"}]},"bootUUID":"7731D5F2-C521-46F3-95A7-6981C24F9147","processImagePath":"\/sbin\/launchd","senderImagePath":"\/sbin\/launchd","personaID":0,"timestamp":"2026-12-10 00:54:40.695033-0800","machTimestamp":178444902813748,"personaName":"","eventMessage":"Remove subscription with token 318402","processImageUUID":"D339377B-2AD6-3AED-8AF7-2A437F8C71FE","traceID":0,"processID":1,"senderProgramCounter":245888,"parentActivityIdentifier":0}"#

    static func line(
        message: String = "hello",
        type: String = "Info",
        eventType: String = "logEvent",
        subsystem: String = "com.example.app",
        category: String = "net",
        pid: Int = 42
    ) -> String {
        let escaped = message.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return #"{"eventType":"\#(eventType)","messageType":"\#(type)","timestamp":"2026-12-10 00:54:40.695033-0800","subsystem":"\#(subsystem)","category":"\#(category)","processImagePath":"\/usr\/bin\/example","processID":\#(pid),"eventMessage":"\#(escaped)","machTimestamp":1}"#
    }

    static func data(_ lines: [String]) -> Data {
        Data(lines.map { $0 + "\n" }.joined().utf8)
    }

    static func entry(_ message: String) -> LogsEntry {
        LogsEntry(time: Date(timeIntervalSince1970: 0), level: "info", process: "example", pid: 1, message: message)
    }
}

/// A launcher that runs nothing: it records each launch and hands back a `FakeLogsChild` the test
/// drives by pushing stdout and an exit.
nonisolated final class FakeLogsLauncher: LogsProcessLaunching, @unchecked Sendable {
    struct LaunchError: Error {}

    private let lock = NSLock()
    private var launched: [FakeLogsChild] = []
    var failsToLaunch = false

    var children: [FakeLogsChild] { lock.withLock { launched } }

    func launch(
        executable: URL,
        arguments: [String],
        label: String,
        onStdout: @escaping @Sendable (Data) -> Void,
        onExit: @escaping @Sendable (Int32, String) -> Void
    ) throws -> any LogsChildProcess {
        if lock.withLock({ failsToLaunch }) { throw LaunchError() }
        let child = FakeLogsChild(executable: executable, arguments: arguments, label: label, onStdout: onStdout, onExit: onExit)
        lock.withLock { launched.append(child) }
        return child
    }
}

nonisolated final class FakeLogsChild: LogsChildProcess, @unchecked Sendable {
    let executable: URL
    let arguments: [String]
    let label: String
    private let onStdout: @Sendable (Data) -> Void
    private let onExit: @Sendable (Int32, String) -> Void
    private let lock = NSLock()
    private var stops = 0

    init(executable: URL, arguments: [String], label: String = "log-stream", onStdout: @escaping @Sendable (Data) -> Void,
         onExit: @escaping @Sendable (Int32, String) -> Void) {
        self.executable = executable
        self.arguments = arguments
        self.label = label
        self.onStdout = onStdout
        self.onExit = onExit
    }

    var stopCount: Int { lock.withLock { stops } }

    func stopAndReap() {
        lock.withLock { stops += 1 }
    }

    func push(_ lines: [String]) {
        onStdout(LogsFixtures.data(lines))
    }

    func push(_ data: Data) {
        onStdout(data)
    }

    func exit(status: Int32, stderr: String = "") {
        onExit(status, stderr)
    }
}
