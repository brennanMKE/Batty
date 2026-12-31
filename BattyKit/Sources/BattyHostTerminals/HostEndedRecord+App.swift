// HostEndedRecord+App.swift

import BattyXPCCore
import Foundation
import HostProtocol
import BattySystemSupport
import BattyServe
import BattyPaneModel
import PTYShim
import BattyCLICore

extension HostEndedRecord {
    /// Next to the layout snapshot, in the folder BattyHost writes to. Never
    /// the user's folder in a process that isn't Batty.
    nonisolated package static func app(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        processBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> HostEndedRecord? {
        let variant = ServiceNames.Variant(bundleIdentifier: bundleIdentifier) ?? .prod
        return UserDataFolders.applicationSupport(processBundleIdentifier: processBundleIdentifier).map {
            HostEndedRecord(applicationSupport: $0, variant: variant)
        }
    }
}
