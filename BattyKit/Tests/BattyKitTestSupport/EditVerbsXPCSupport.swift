// EditVerbsXPCSupport.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit

@MainActor
enum EditVerbsTestSupport {
    static func makeStore(_ defaults: TestDefaults, localFolders: LocalFolders = .unhurried()) -> AppStateStore {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-edit-verbs-\(UUID().uuidString)")
            .appendingPathComponent("session-name-cache.json")
        defaults.defaults.set(true, forKey: ThemePreference.migrationDoneKey)
        return AppStateStore(
            nameCache: SessionNameCache(fileURL: cacheURL, debounce: .zero, homeDirectory: "/Users/test"),
            localFolders: localFolders,
            preferences: defaults.defaults,
            reminderClock: TestClock(now: ReminderFixture.anchor),
            reminderCalendar: { ReminderFixture.calendar() })
    }

    static func reply<T>(_ outcome: CLIOutcome<T>, sourceLocation: SourceLocation = #_sourceLocation) -> T? {
        switch outcome {
        case .success(let reply): return reply
        case .failure(let message):
            Issue.record("failed: \(message)", sourceLocation: sourceLocation)
            return nil
        }
    }

    static func failure<T>(_ outcome: CLIOutcome<T>) -> String? {
        if case .failure(let message) = outcome { return message }
        return nil
    }
}
