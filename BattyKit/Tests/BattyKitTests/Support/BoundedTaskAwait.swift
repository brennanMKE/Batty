// BoundedTaskAwait.swift

import Testing

/// Awaits `task` under the main-queue hang guard and records an issue when
/// the guard fires, so a task a regression keeps alive fails the test
/// instead of running into the test allowance. A nil task has nothing to
/// wait for.
@discardableResult
func awaitTaskBounded(_ task: Task<Void, Never>?, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
    guard let task else { return true }
    let finished = await awaitMainQueueBoundedValue { await task.value; return true } ?? false
    #expect(finished, "the task finished before the hang guard", sourceLocation: sourceLocation)
    return finished
}

/// Value sibling of `awaitTaskBounded`: the task's value, or nil (with a
/// recorded issue) when the guard fires.
func awaitTaskValueBounded<T: Sendable>(_ task: Task<T, Never>, sourceLocation: SourceLocation = #_sourceLocation) async -> T? {
    let value = await awaitMainQueueBoundedValue { await task.value }
    #expect(value != nil, "the task finished before the hang guard", sourceLocation: sourceLocation)
    return value
}
