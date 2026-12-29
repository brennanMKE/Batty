// TailscaleCLI.swift

import BattyXPCCore
import Darwin
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "TailscaleCLI")

public nonisolated struct TailscaleCommandResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool

    public init(exitCode: Int32, stdout: String = "", stderr: String = "", timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }

    /// The tool's own words, stderr first, trimmed to 400 characters.
    public var message: String {
        let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = err.isEmpty ? stdout.trimmingCharacters(in: .whitespacesAndNewlines) : err
        return String(text.prefix(400))
    }
}

/// Every `tailscale` invocation goes through this seam, so tests and UI
/// tests never run the real CLI.
public nonisolated protocol TailscaleCommandRunning: Sendable {
    func run(executable: URL, arguments: [String], timeout: Duration) async -> TailscaleCommandResult
}

/// Runs the CLI with stdin on `/dev/null`, so an interactive prompt (the
/// HTTPS-enable flow, the multi-handler `off` confirmation) reads EOF
/// instead of waiting on the user.
///
/// The installed `tailscale` can be a script that starts the real program and
/// waits, so a run is over only when the script has ended and nothing holds
/// its output any more. After `timeout`, or once the caller is cancelled, the
/// process that Batty started is ended, and the call returns at most `grace`
/// twice later. What that process started is left alone: Batty has no number
/// for it that is sure to be still its own.
public nonisolated struct ProcessTailscaleCommandRunner: TailscaleCommandRunning {
    /// Between SIGTERM and SIGKILL, and after SIGKILL.
    public static let grace: Duration = .seconds(1)
    private let sleep: @Sendable (Duration) async -> Void

    public init() {
        self.init(sleep: { try? await Task.sleep(for: $0) })
    }

    public init(sleep: @escaping @Sendable (Duration) async -> Void) {
        self.sleep = sleep
    }

    public func run(executable: URL, arguments: [String], timeout: Duration) async -> TailscaleCommandResult {
        guard !Task.isCancelled else { return TailscaleCommandResult(exitCode: -1, timedOut: true) }
        let run = TailscaleRun(sleep: sleep)
        do {
            try run.start(executable: executable, arguments: arguments)
        } catch {
            logger.error("tailscale launch failed: \(error.localizedDescription, privacy: .public)")
            return TailscaleCommandResult(exitCode: -1, stderr: error.localizedDescription)
        }
        let limit = Task.detached { [sleep] in
            await sleep(timeout)
            guard !Task.isCancelled else { return }
            run.end()
        }
        defer { limit.cancel() }
        return await withTaskCancellationHandler {
            await run.result()
        } onCancel: {
            run.end()
        }
    }
}

/// One command. Its state is confined to `queue`, and reading its output
/// blocks no thread.
nonisolated private final class TailscaleRun: @unchecked Sendable {
    private static let maxOutputBytes = 16 * 1024 * 1024

    private let sleep: @Sendable (Duration) async -> Void
    private let queue = DispatchQueue(label: "co.sstools.batty.tailscale-run", qos: .userInitiated)
    private let process = Process()
    private var readers: [DispatchSourceRead] = []
    private var output = [Data(), Data()]
    private var openPipes = 2
    private var status: Int32?
    private var ending: Task<Void, Never>?
    private var finished: TailscaleCommandResult?
    private var waiter: CheckedContinuation<TailscaleCommandResult, Never>?

    init(sleep: @escaping @Sendable (Duration) async -> Void) {
        self.sleep = sleep
    }

    func start(executable: URL, arguments: [String]) throws {
        let pipes = [Pipe(), Pipe()]
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipes[0]
        process.standardError = pipes[1]
        process.terminationHandler = { [self] ended in
            let status = ended.terminationStatus
            queue.async { [self] in
                self.status = status
                finishIfDone()
            }
        }
        try queue.sync {
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                throw error
            }
            readers = pipes.enumerated().map { index, pipe in reader(of: pipe.fileHandleForReading, index) }
            readers.forEach { $0.activate() }
        }
    }

    func result() async -> TailscaleCommandResult {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if let finished { continuation.resume(returning: finished) } else { waiter = continuation }
            }
        }
    }

    /// Ends the command, unless it is over. Idempotent. `ProcessSignal` checks
    /// before each send that the process still runs and is still Batty's child.
    func end() {
        queue.async { [self] in
            guard finished == nil, ending == nil else { return }
            logger.notice("tailscale \(self.process.processIdentifier, privacy: .public) didn't finish; ending it")
            ProcessSignal.send(SIGTERM, to: process)
            ending = Task.detached { [self] in
                await sleep(ProcessTailscaleCommandRunner.grace)
                guard !Task.isCancelled else { return }
                queue.async { [self] in
                    if finished == nil { ProcessSignal.send(SIGKILL, to: process) }
                }
                await sleep(ProcessTailscaleCommandRunner.grace)
                guard !Task.isCancelled else { return }
                queue.async { [self] in finish() }
            }
            finishIfDone()
        }
    }

    private func reader(of handle: FileHandle, _ index: Int) -> DispatchSourceRead {
        let fd = handle.fileDescriptor
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [self] in
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                let room = Self.maxOutputBytes - output[index].count
                output[index].append(contentsOf: buffer[0..<min(count, room)])
                return
            }
            if count < 0, errno == EAGAIN || errno == EINTR { return }
            readers[index].cancel()
            openPipes -= 1
            finishIfDone()
        }
        source.setCancelHandler { try? handle.close() }
        return source
    }

    private func finishIfDone() {
        if status != nil, openPipes == 0 || ending != nil { finish() }
    }

    private func finish() {
        guard finished == nil else { return }
        let result = TailscaleCommandResult(
            exitCode: status ?? -1, stdout: String(decoding: output[0], as: UTF8.self),
            stderr: String(decoding: output[1], as: UTF8.self), timedOut: ending != nil)
        finished = result
        ending?.cancel()
        // Closes this side of a pipe that something still holds.
        readers.forEach { $0.cancel() }
        waiter?.resume(returning: result)
        waiter = nil
    }
}

/// A Finder-launched app's PATH lacks `/usr/local/bin` and
/// `/opt/homebrew/bin`, so those and the app bundle's CLI are checked too.
public nonisolated enum TailscaleExecutableLocator {
    static let fallbacks = [
        "/usr/local/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]

    public static func locate(
        environmentPATH: String? = ProcessInfo.processInfo.environment["PATH"],
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        let fromPATH = (environmentPATH ?? "").split(separator: ":").filter { !$0.isEmpty }.map { "\($0)/tailscale" }
        return (fromPATH + fallbacks).first(where: isExecutable).map { URL(fileURLWithPath: $0) }
    }
}

/// The only arguments Batty ever passes to `tailscale`.
public nonisolated enum TailscaleArgs {
    public static let status = ["status", "--json"]
    public static let serveStatus = ["serve", "status", "--json"]

    public static func serveOn(port: UInt16) -> [String] {
        ["serve", "--bg", "--https=\(port)", localTarget(port: port)]
    }

    /// The docs: add `off` to the command that turned it on.
    public static func serveOff(port: UInt16) -> [String] {
        serveOn(port: port) + ["off"]
    }

    /// Without `--bg` the mapping lasts only as long as this command: Tailscale drops it when the
    /// command's connection ends, however that happens, and refuses a port that has a mapping.
    public static func serveInForeground(port: UInt16, host: String) -> [String] {
        ["serve", "--https=\(port)", localTarget(port: port, host: host)]
    }

    public static func localTarget(port: UInt16, host: String = "127.0.0.1") -> String {
        "http://\(host):\(port)"
    }
}

/// The parts of `tailscale status --json` Batty reads.
nonisolated struct TailscaleStatusJSON: Decodable {
    struct Node: Decodable {
        let DNSName: String?
    }

    let backendState: String
    let selfNode: Node?
    let certDomains: [String]?

    enum CodingKeys: String, CodingKey {
        case backendState = "BackendState"
        case selfNode = "Self"
        case certDomains = "CertDomains"
    }
}

/// The parts of `tailscale serve status --json` (`ipn.ServeConfig`) Batty
/// reads. Unknown keys are ignored.
public nonisolated struct TailscaleServeConfig: Decodable, Sendable, Equatable {
    struct TCPHandler: Decodable, Sendable, Equatable {
        let HTTPS: Bool?
        let HTTP: Bool?
        let TCPForward: String?
    }

    struct HTTPHandler: Decodable, Sendable, Equatable {
        let Proxy: String?
    }

    struct WebServer: Decodable, Sendable, Equatable {
        let Handlers: [String: HTTPHandler]?
    }

    let TCP: [String: TCPHandler]?
    let Web: [String: WebServer]?
    /// Those of commands that run without `--bg`, by session.
    let Foreground: [String: TailscaleServeConfig]?
    /// By name and port. It can outlast the mapping it was made for, and then holds for the next.
    let AllowFunnel: [String: Bool]?

    public static func parse(_ data: Data) -> TailscaleServeConfig? {
        try? JSONDecoder().decode(TailscaleServeConfig.self, from: data)
    }

    /// Exactly Batty's form: HTTPS on `port`, one `/` handler proxying to
    /// `http://127.0.0.1:<port>`.
    public func isOurs(port: UInt16, dnsName: String) -> Bool {
        maps(port: port, dnsName: dnsName, to: ["127.0.0.1"])
    }

    /// Whether a command without `--bg` shares `port` as `serveInForeground` does.
    public func isSharedInForeground(port: UInt16, dnsName: String) -> Bool {
        (Foreground ?? [:]).values.contains { $0.maps(port: port, dnsName: dnsName, to: ["127.0.0.1", "localhost"]) }
    }

    private func maps(port: UInt16, dnsName: String, to hosts: [String]) -> Bool {
        guard TCP?["\(port)"]?.HTTPS == true, TCP?["\(port)"]?.TCPForward == nil else { return false }
        let webKeys = (Web ?? [:]).keys.filter { $0.hasSuffix(":\(port)") }
        guard webKeys == ["\(dnsName):\(port)"], let handlers = Web?["\(dnsName):\(port)"]?.Handlers,
              handlers.count == 1, var proxy = handlers["/"]?.Proxy else { return false }
        while proxy.hasSuffix("/") { proxy.removeLast() }
        return hosts.contains { proxy == TailscaleArgs.localTarget(port: port, host: $0) }
    }

    public func hasAnyMapping(port: UInt16) -> Bool {
        TCP?["\(port)"] != nil || (Web ?? [:]).keys.contains { $0.hasSuffix(":\(port)") }
            || (Foreground ?? [:]).values.contains { $0.hasAnyMapping(port: port) }
    }

    public func allowsFunnel(port: UInt16) -> Bool {
        (AllowFunnel ?? [:]).contains { $0.value && $0.key.hasSuffix(":\(port)") }
            || (Foreground ?? [:]).values.contains { $0.allowsFunnel(port: port) }
    }

    /// The JSON Tailscale prints for `mappings` (port → proxy target), each
    /// on HTTPS with a single `/` handler. For the fakes.
    public static func json(mappings: [UInt16: String], dnsName: String) -> String {
        guard !mappings.isEmpty else { return "{}" }
        let ports = mappings.keys.sorted()
        let tcp = ports.map { "\"\($0)\":{\"HTTPS\":true}" }.joined(separator: ",")
        let web = ports.map { "\"\(dnsName):\($0)\":{\"Handlers\":{\"/\":{\"Proxy\":\"\(mappings[$0]!)\"}}}" }.joined(separator: ",")
        return "{\"TCP\":{\(tcp)},\"Web\":{\(web)}}"
    }
}

public nonisolated enum TailnetURL {
    public static func make(dnsName: String, port: UInt16) -> URL {
        URL(string: port == 443 ? "https://\(dnsName)/" : "https://\(dnsName):\(port)/")!
    }

    /// The `Host` header values a request through `url` can carry,
    /// lowercased. A portless URL is port 443, which clients may send
    /// either bare or explicitly.
    public static func hostHeaders(for url: URL) -> Set<String> {
        guard let host = url.host?.lowercased() else { return [] }
        if let port = url.port { return ["\(host):\(port)"] }
        return [host, "\(host):443"]
    }
}
