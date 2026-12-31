// PasteAdmissionFixtures.swift

@testable import BattyPaneModel
import Foundation

nonisolated final class RefusalRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [PasteRefusal] = []
    private var observer: (any NSObjectProtocol)?

    init(tabID: UUID) {
        observer = NotificationCenter.default.addObserver(forName: .battyPasteRefused, object: nil, queue: nil) { [weak self] note in
            guard let self, let refusal = note.userInfo?["refusal"] as? PasteRefusal, refusal.tabID == tabID else { return }
            lock.withLock { self.recorded.append(refusal) }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    var refusals: [PasteRefusal] { lock.withLock { recorded } }
}
