// RunningInstanceTarget.swift

import Foundation

/// Which bundle the CLI should launch or send a URL to, given the bundle it
/// resolved for itself and the bundles of its variant already running
/// (#0741). Launching the resolved bundle while another bundle of the same
/// variant is running starts a second instance, so a running app always
/// wins over the resolved path. Paths are compared as given; the caller
/// standardizes them.
public nonisolated enum RunningInstanceTarget: Sendable, Equatable {
    case launchResolved(bundlePath: String)
    case useRunning(bundlePath: String)
    /// Several instances are running and none is the resolved bundle, or
    /// nothing is running and there is no resolved bundle
    /// (`runningBundlePaths` is then empty).
    case ambiguous(resolvedBundlePath: String?, runningBundlePaths: [String])

    public static func decide(resolvedBundlePath: String?, runningBundlePaths: [String]) -> RunningInstanceTarget {
        if runningBundlePaths.isEmpty {
            guard let resolvedBundlePath else {
                return .ambiguous(resolvedBundlePath: nil, runningBundlePaths: [])
            }
            return .launchResolved(bundlePath: resolvedBundlePath)
        }
        if let resolvedBundlePath, runningBundlePaths.contains(resolvedBundlePath) {
            return .useRunning(bundlePath: resolvedBundlePath)
        }
        if runningBundlePaths.count == 1 {
            return .useRunning(bundlePath: runningBundlePaths[0])
        }
        return .ambiguous(resolvedBundlePath: resolvedBundlePath, runningBundlePaths: runningBundlePaths)
    }
}
