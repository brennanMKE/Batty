// RemoteProcessListTextTests.swift

@testable import BattyKit
import Foundation
import Testing

nonisolated struct RemoteProcessListTextTests {
    private let locale = Locale(identifier: "en_US")

    @Test func belowTheCapShowsTheTotal() {
        #expect(RemoteProcessListText.count(shown: 3, total: 3, server: "cameron", locale: locale) == "3 total")
    }

    @Test func atTheCapShowsTheTotal() {
        #expect(RemoteProcessListText.count(shown: 4_000, total: 4_000, server: "cameron", locale: locale) == "4,000 total")
    }

    @Test func aboveTheCapShowsShownOfTotal() {
        #expect(RemoteProcessListText.count(shown: 4_000, total: 5_210, server: "cameron", locale: locale)
            == "Showing 4,000 of 5,210 processes on cameron.")
    }

    @Test func observerLineNamesTheServer() {
        #expect(RemoteProcessListText.observer(server: "cameron")
            == "This Mac can only observe cameron, so its processes aren't listed.")
    }

    @Test func scopeLineNamesTheServer() {
        #expect(RemoteProcessListText.scope(server: "cameron") == "Only processes of Belfry's user on cameron.")
    }
}
