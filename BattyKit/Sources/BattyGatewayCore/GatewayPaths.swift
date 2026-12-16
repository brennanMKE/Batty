// GatewayPaths.swift

import BattyXPCCore
import Foundation

/// Batty's own per-variant Belfry folder. This Mac's key and paired hosts live in Belfry's
/// client store for the variant (`BelfryClientStore`); this folder keeps the address book, the
/// import marker, and the files from before that store, which only the import reads.
public nonisolated enum GatewayPaths {
    /// `<Application Support>/<bundle id>/Belfry/`, one per variant.
    public static func belfryFolder(for variant: ServiceNames.Variant, applicationSupport: URL) -> URL {
        applicationSupport
            .appending(path: variant.appBundleIdentifier, directoryHint: .isDirectory)
            .appending(path: "Belfry", directoryHint: .isDirectory)
    }

    /// The variant's device key from before the shared store.
    public static func deviceKeyURL(for variant: ServiceNames.Variant, applicationSupport: URL) -> URL {
        belfryFolder(for: variant, applicationSupport: applicationSupport).appending(path: "device.key", directoryHint: .notDirectory)
    }

    /// Belfry's `FilePairedDeviceStore` of the servers the variant paired with before the shared store.
    public static func pairedServersURL(for variant: ServiceNames.Variant, applicationSupport: URL) -> URL {
        belfryFolder(for: variant, applicationSupport: applicationSupport).appending(path: "paired-servers.json", directoryHint: .notDirectory)
    }

    /// Batty's own record of where each paired server was reached, keyed by pin.
    public static func serverAddressesURL(for variant: ServiceNames.Variant, applicationSupport: URL) -> URL {
        belfryFolder(for: variant, applicationSupport: applicationSupport).appending(path: "paired-server-addresses.json", directoryHint: .notDirectory)
    }

    /// Written once the variant's import into the shared store has run.
    public static func importMarkerURL(for variant: ServiceNames.Variant, applicationSupport: URL) -> URL {
        belfryFolder(for: variant, applicationSupport: applicationSupport).appending(path: "shared-store-import.json", directoryHint: .notDirectory)
    }

    public static var standardApplicationSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Application Support", directoryHint: .isDirectory)
    }
}
