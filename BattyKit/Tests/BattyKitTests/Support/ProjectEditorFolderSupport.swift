// ProjectEditorFolderSupport.swift

import Foundation
@testable import BattyKit

extension ProjectEditorViewModel {
    /// The panel opened and answered at once.
    func applyChosenDirectory(_ url: URL, tab: Int?) async -> Bool {
        guard let target = folderTarget(tab: tab) else { return false }
        return await applyChosenDirectory(url, for: target)
    }
}
