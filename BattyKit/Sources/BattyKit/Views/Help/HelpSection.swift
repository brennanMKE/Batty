// HelpSection.swift

import Foundation
import BattyXPCCore

struct HelpSection: Identifiable, Hashable {
    let id: String
    let title: String
    let resourceName: String
    let requiredFlag: KeyPath<FeatureFlags, Bool>?

    init(id: String, title: String, resourceName: String, requiredFlag: KeyPath<FeatureFlags, Bool>? = nil) {
        self.id = id
        self.title = title
        self.resourceName = resourceName
        self.requiredFlag = requiredFlag
    }
}
