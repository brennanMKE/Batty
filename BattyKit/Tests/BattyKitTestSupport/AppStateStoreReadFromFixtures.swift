// AppStateStoreReadFromFixtures.swift

@testable import BattyKit
import Foundation
import GatewayProtocol

/// View content that only records its source and lifecycle; no sampler or
/// subscription starts.
@MainActor
final class SourceRecordingContent: PaneContentLifecycle {
    let kind: PaneContentKind
    let source: PaneSource
    private let controller = PaneLifecycleController()

    init(kind: PaneContentKind, source: PaneSource) {
        self.kind = kind
        self.source = source
    }

    var lifecyclePhase: PaneLifecyclePhase { controller.phase }
    func setUp(visible: Bool) { controller.apply(.setUp(visible: visible)) }
    func setVisible(_ visible: Bool) { controller.apply(visible ? .show : .hide) }
    func tearDown() { controller.apply(.tearDown) }
}

@MainActor
final class ContentFactoryRecorder {
    private(set) var built: [SourceRecordingContent] = []

    func make(_ kind: PaneContentKind, _ source: PaneSource) -> (any PaneContentLifecycle)? {
        let content = SourceRecordingContent(kind: kind, source: source)
        built.append(content)
        return content
    }
}
