// AppBundleLocator.swift

import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppBundleLocator")

/// The filesystem/process-shelling glue around `AppBundleResolution` (#0361):
/// resolves the CLI's own executable path (following symlinks), derives the
/// pure decision, and — only for the `.wellKnownApplicationsFallback` case —
/// confirms the guessed path actually exists before the caller trusts it.
///
/// Never mutates the LaunchServices database (no `lsregister -kill`/`-r`):
/// pruning stale registrations is the user's call, not this CLI's.
nonisolated enum AppBundleLocator {
    enum Failure: Error, Equatable {
        /// Neither the embedded/symlinked case nor the well-known
        /// `/Applications` fallback resolved to a real bundle on disk.
        /// `otherClaimants` is a best-effort, read-only `mdfind` query (not
        /// authoritative, never longer than a few seconds) listing other
        /// bundles Spotlight knows claim the same identifier — exactly the
        /// #0361 symptom, surfaced to the user instead of guessed past.
        case expectedBundleMissing(expectedPath: String, otherClaimants: [String])
        /// Several apps of this variant are running from different bundles
        /// and none of them is the bundle this CLI copy resolved to, so
        /// there is no safe one to pick (#0741).
        case multipleInstancesRunning(resolvedPath: String?, runningPaths: [String])

        var diagnosticMessage: String {
            switch self {
            case .expectedBundleMissing(let expectedPath, let otherClaimants):
                var message = "no app bundle found at the expected install location (\(expectedPath)), and this copy of the CLI isn't embedded in (or symlinked into) any app bundle either"
                if !otherClaimants.isEmpty {
                    message += " — other bundles on this Mac claim the same identifier: \(otherClaimants.joined(separator: ", "))"
                }
                message += ". Reinstall the CLI from Batty's Settings, or run the copy embedded in the app you want to control."
                return message
            case .multipleInstancesRunning(let resolvedPath, let runningPaths):
                let appName = ServiceNames.current.appProductName
                let own = resolvedPath.map { "this CLI belongs to neither (\($0))" } ?? "this CLI copy doesn't belong to any of them"
                return "more than one \(appName) is running (\(runningPaths.joined(separator: ", "))) and \(own); quit the extra copies and retry"
            }
        }
    }

    /// The bundle to launch or send a URL to (#0741): the app of this
    /// variant that is already running, when there is one, and otherwise
    /// the bundle `resolve()` derives. Launching the resolved bundle while
    /// another bundle of the variant runs would start a second instance.
    static func resolveTarget(
        resolve: () -> Swift.Result<URL, Failure> = { AppBundleLocator.resolve() },
        runningBundleURLs: () -> [URL] = { RunningAppChecker.runningBundleURLs(bundleIdentifier: ServiceNames.appBundleIdentifier) }
    ) -> Swift.Result<URL, Failure> {
        let resolved = resolve()
        let resolvedPath: String?
        switch resolved {
        case .success(let url): resolvedPath = normalizedPath(url)
        case .failure: resolvedPath = nil
        }
        var runningPaths: [String] = []
        for url in runningBundleURLs() {
            let path = normalizedPath(url)
            if !runningPaths.contains(path) { runningPaths.append(path) }
        }
        switch RunningInstanceTarget.decide(resolvedBundlePath: resolvedPath, runningBundlePaths: runningPaths) {
        case .launchResolved(let path):
            return .success(URL(fileURLWithPath: path, isDirectory: true))
        case .useRunning(let path):
            if path != resolvedPath {
                logger.notice("resolveTarget: using the running app at \(path, privacy: .public) instead of the resolved bundle \(resolvedPath ?? "<none>", privacy: .public)")
            }
            return .success(URL(fileURLWithPath: path, isDirectory: true))
        case .ambiguous(let resolvedBundlePath, let runningBundlePaths):
            if runningBundlePaths.isEmpty, case .failure(let failure) = resolved {
                return .failure(failure)
            }
            logger.error("resolveTarget: several instances running (\(runningBundlePaths, privacy: .public)), none is \(resolvedBundlePath ?? "<none>", privacy: .public)")
            return .failure(.multipleInstancesRunning(resolvedPath: resolvedBundlePath, runningPaths: runningBundlePaths))
        }
    }

    private static func normalizedPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Resolves the app bundle this CLI copy belongs to.
    /// `ownExecutablePath` defaults to `Bundle.main.executableURL`, which is
    /// absolute even when the CLI was run by `PATH` lookup (when `argv[0]`
    /// is a bare name and its symlink can't be followed); it is read at each
    /// call so a fake path can be injected in tests.
    static func resolve(
        ownExecutablePath: String = Bundle.main.executableURL?.path ?? CommandLine.arguments[0],
        variant: ServiceNames.Variant = ServiceNames.current,
        fileManager: FileManager = .default,
        findOtherClaimants: (String) -> [String] = { mdfindClaimants(bundleIdentifier: $0) }
    ) -> Swift.Result<URL, Failure> {
        let resolvedOwnPath = realPath(of: ownExecutablePath, fileManager: fileManager)
        let resolution = AppBundleResolution.resolve(resolvedOwnExecutablePath: resolvedOwnPath, variant: variant)
        switch resolution {
        case .derivedFromOwnLocation(let bundlePath):
            logger.info("resolve: derived \(bundlePath, privacy: .public) from this CLI's own location (\(resolvedOwnPath, privacy: .public))")
            return .success(URL(fileURLWithPath: bundlePath, isDirectory: true))
        case .wellKnownApplicationsFallback(let bundlePath):
            guard fileManager.fileExists(atPath: bundlePath) else {
                let claimants = findOtherClaimants(ServiceNames.appBundleIdentifier(for: variant)).filter { $0 != bundlePath }
                logger.error("resolve: expected bundle missing at \(bundlePath, privacy: .public); other claimants: \(claimants, privacy: .public)")
                return .failure(.expectedBundleMissing(expectedPath: bundlePath, otherClaimants: claimants))
            }
            logger.info("resolve: this CLI copy (\(resolvedOwnPath, privacy: .public)) isn't embedded in a bundle — falling back to \(bundlePath, privacy: .public)")
            return .success(URL(fileURLWithPath: bundlePath, isDirectory: true))
        }
    }

    private static func realPath(of path: String, fileManager: FileManager) -> String {
        let absolute = path.hasPrefix("/") ? path : fileManager.currentDirectoryPath + "/" + path
        return URL(fileURLWithPath: absolute).resolvingSymlinksInPath().path
    }

    /// Best-effort, read-only Spotlight query — never `lsregister`, never a
    /// mutation. Bounded to `timeout` so a slow/wedged `mdfind` can't hang
    /// the one error path that calls this.
    private static func mdfindClaimants(bundleIdentifier: String, timeout: TimeInterval = 2.0) -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = ["kMDItemCFBundleIdentifier == '\(bundleIdentifier)'"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            logger.notice("mdfindClaimants: failed to launch mdfind: \(error.localizedDescription, privacy: .public)")
            return []
        }
        let watchdog = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        let text = String(data: data, encoding: .utf8) ?? ""
        return text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }
}
