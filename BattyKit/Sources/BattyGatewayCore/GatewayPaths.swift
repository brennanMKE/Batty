// GatewayPaths.swift

import BattyXPCCore
import Foundation

public nonisolated enum GatewayPaths {
    /// `<Application Support>/<bundle id>/Belfry/`, one per variant, as Belfry's
    /// Batty integration contract names it.
    public static func belfryFolder(for variant: ServiceNames.Variant, applicationSupport: URL) -> URL {
        applicationSupport
            .appending(path: variant.appBundleIdentifier, directoryHint: .isDirectory)
            .appending(path: "Belfry", directoryHint: .isDirectory)
    }

    public static func deviceKeyURL(for variant: ServiceNames.Variant, applicationSupport: URL) -> URL {
        belfryFolder(for: variant, applicationSupport: applicationSupport).appending(path: "device.key", directoryHint: .notDirectory)
    }

    /// Belfry's `FilePairedDeviceStore` of the servers this Mac paired with.
    public static func pairedServersURL(for variant: ServiceNames.Variant, applicationSupport: URL) -> URL {
        belfryFolder(for: variant, applicationSupport: applicationSupport).appending(path: "paired-servers.json", directoryHint: .notDirectory)
    }

    /// Batty's own record of where each paired server was reached.
    public static func serverAddressesURL(for variant: ServiceNames.Variant, applicationSupport: URL) -> URL {
        belfryFolder(for: variant, applicationSupport: applicationSupport).appending(path: "paired-server-addresses.json", directoryHint: .notDirectory)
    }

    public static func standard(for variant: ServiceNames.Variant) -> URL {
        deviceKeyURL(for: variant, applicationSupport: applicationSupport)
    }

    public static func standardPairedServersURL(for variant: ServiceNames.Variant) -> URL {
        pairedServersURL(for: variant, applicationSupport: applicationSupport)
    }

    public static func standardServerAddressesURL(for variant: ServiceNames.Variant) -> URL {
        serverAddressesURL(for: variant, applicationSupport: applicationSupport)
    }

    private static var applicationSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Application Support", directoryHint: .isDirectory)
    }
}
