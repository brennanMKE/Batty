// RemoteTailnet.swift

import BattyServe
import BattyXPCCore
import Foundation
import os

/// What `server` asks Tailscale in a remote terminal. It only looks: sharing is done by the server's
/// own terminal (`ServerRun.Share`).
nonisolated struct RemoteTailnet {
    static let commandLimit = Duration.seconds(20)
    /// The first request for this server's name can wait for its certificate.
    static let pageLimit = Duration.seconds(20)

    var locate: () -> URL?
    var run: (_ executable: URL, _ arguments: [String]) -> TailscaleCommandResult
    /// Whether anything answered there, whatever its status.
    var requestPage: (URL) -> Bool

    static var live: RemoteTailnet {
        RemoteTailnet(
            locate: { TailscaleExecutableLocator.locate() },
            run: { executable, arguments in
                blocking { await ProcessTailscaleCommandRunner().run(executable: executable, arguments: arguments, timeout: commandLimit) }
            },
            requestPage: { url in blocking { await answers(url) } })
    }

    /// How this server can share `port`. A port that has a mapping is refused, whoever made it.
    func prepare(port: UInt16) -> Result<ServerRun.Share, TailnetError> {
        guard let executable = locate() else { return .failure(.notInstalled) }
        let status = run(executable, TailscaleArgs.status)
        guard !status.timedOut else { return .failure(.statusUnreadable) }
        let dnsName: String
        switch TailnetStatus.parse(Data(status.stdout.utf8)) {
        case .unavailable: return .failure(.statusUnreadable)
        case .notRunning("NeedsLogin"): return .failure(.loggedOut)
        case .notRunning("NoDNSName"): return .failure(.noDNSName)
        case .notRunning(let state): return .failure(.notRunning(state))
        case .running(_, httpsEnabled: false): return .failure(.httpsDisabled)
        case .running(let name, httpsEnabled: true): dnsName = name
        }
        guard let config = serveConfig(executable) else { return .failure(.commandFailed("couldn't read tailscale serve status --json")) }
        // A port that was left open to Funnel would put the page on the internet.
        guard !config.hasAnyMapping(port: port), !config.allowsFunnel(port: port) else { return .failure(.portTaken(port)) }
        return .success(ServerRun.Share(tailscale: executable.path, dnsName: dnsName))
    }

    /// Nil when Tailscale doesn't say.
    func isShared(port: UInt16, dnsName: String) -> Bool? {
        locate().flatMap(serveConfig)?.isSharedInForeground(port: port, dnsName: dnsName)
    }

    private func serveConfig(_ executable: URL) -> TailscaleServeConfig? {
        let result = run(executable, TailscaleArgs.serveStatus)
        guard !result.timedOut, result.exitCode == 0 else { return nil }
        return TailscaleServeConfig.parse(Data(result.stdout.utf8))
    }

    /// The page where the user turns on what `tailscale serve` waits for, if it printed one.
    static func enableLink(in output: String) -> String? {
        output.range(of: #"https://login\.tailscale\.com/[A-Za-z0-9/_?=&.%-]+"#, options: .regularExpression).map { String(output[$0]) }
    }

    /// Only for this process's main thread, which nothing else waits for.
    private static func blocking<Value: Sendable>(_ work: @escaping @Sendable () async -> Value) -> Value {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<Value?>(initialState: nil)
        Task.detached {
            let value = await work()
            result.withLock { $0 = value }
            done.signal()
        }
        done.wait()
        return result.withLock { $0! }
    }

    /// Goes to that address only: no proxy, no redirect, nothing stored.
    private static func answers(_ url: URL) async -> Bool {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = pageLimit / .seconds(1)
        configuration.timeoutIntervalForResource = pageLimit / .seconds(1)
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return (try? await session.bytes(from: url)) != nil
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
