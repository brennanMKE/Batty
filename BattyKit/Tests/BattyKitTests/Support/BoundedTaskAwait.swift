// BoundedTaskAwait.swift

import Testing

/// Awaits `task` under the main-queue hang guard and records an issue when
/// the guard fires, so a task a regression keeps alive fails the test
/// instead of running into the test allowance. A nil task has nothing to
/// wait for. `progress` counts the steps that the task's own work shows, such
/// as answered questions.
@discardableResult
func awaitTaskBounded(
    _ task: Task<Void, Never>?, scheduler: ProgressGuardScheduler = .live, progress: @escaping @Sendable () -> Int = { 0 },
    sourceLocation: SourceLocation = #_sourceLocation
) async -> Bool {
    guard let task else { return true }
    let finished = await awaitMainQueueBoundedValue(scheduler: scheduler, progress: progress) { await task.value; return true } ?? false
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
