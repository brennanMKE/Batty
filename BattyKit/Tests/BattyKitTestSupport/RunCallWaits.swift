// RunCallWaits.swift

@testable import BattyKit
import Testing

/// A store whose questions to a server go through `calls`.
@MainActor
protocol RunCallWaits: AnyObject {
    var store: AppStateStore { get }
    var calls: RunCallProxy { get }
}

extension RunCallWaits {
    /// `awaitTaskBounded` for a task that asks the server: each question and
    /// each answer counts as progress, so a slow server isn't given up. A task
    /// that asks without end is.
    @discardableResult
    func finish(_ task: Task<Void, Never>?, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        await awaitTaskBounded(task, progress: calls.progressOfOneWait(), sourceLocation: sourceLocation)
    }

    /// The store's task at `path`, as it is now.
    @discardableResult
    func finish(_ path: KeyPath<AppStateStore, Task<Void, Never>?>, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        await finish(store[keyPath: path], sourceLocation: sourceLocation)
    }
}
