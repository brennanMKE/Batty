// GatewayPaths.swift

import BattyXPCCore
import Foundation

public nonisolated enum GatewayPaths {
    /// `<Application Support>/<bundle id>/Belfry/device.key`, one per variant,
    /// as Belfry's Batty integration contract names it.
    public static func deviceKeyURL(for variant: ServiceNames.Variant, applicationSupport: URL) -> URL {
        applicationSupport
            .appending(path: variant.appBundleIdentifier, directoryHint: .isDirectory)
            .appending(path: "Belfry", directoryHint: .isDirectory)
            .appending(path: "device.key", directoryHint: .notDirectory)
    }

    public static func standard(for variant: ServiceNames.Variant) -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Application Support", directoryHint: .isDirectory)
        return deviceKeyURL(for: variant, applicationSupport: support)
    }
}
