// AppStateStoreNotifyFixtures.swift

import Foundation
@testable import BattyKit

extension AppStateStore.NotifyOutcome {
    var reply: NotifyReply? {
        if case .posted(let reply) = self { reply } else { nil }
    }
}
