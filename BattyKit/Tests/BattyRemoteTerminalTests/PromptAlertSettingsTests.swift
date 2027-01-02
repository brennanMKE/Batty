// PromptAlertSettingsTests.swift

@testable import BattyKit
import BattyXPCCore
import Foundation
import Testing

@MainActor
struct PromptAlertSettingsTests {
    @Test func onlyServersThatLackSomethingHaveALine() {
        let servers = [(pin: "a", name: "gordon"), (pin: "b", name: "joe"), (pin: "c", name: "ann"), (pin: "d", name: "bob"), (pin: "e", name: "eve"), (pin: "f", name: "max")]
        let lines = PromptAlertSettings.lines(servers: servers, watchers: [
            "b": .off, "a": .notInstalled, "c": .running, "d": .failed, "e": .unknown("paused"), "gone": .off,
        ])
        #expect(lines == [
            .init(id: "a", text: "gordon: promptwatch isn't installed there."),
            .init(id: "b", text: "joe: turned off in Belfry there."),
        ])
    }

    @Test func withTheFlagOffThereIsNoSwitch() {
        func settings(_ isOn: Bool) -> PromptAlertSettings? {
            PromptAlertSettings(flags: FeatureFlags(sharedProjectImages: !isOn, remoteTerminals: true, remoteViews: true, promptAlerts: isOn), store: {
                Issue.record("nothing of the store is needed yet")
                return .shared
            })
        }
        #expect(settings(true) != nil && settings(false) == nil)
    }

    @Test func everyStringIsInTheCatalog() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Batty/Localizable.xcstrings")
        let catalog = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: [String: Any]])
        for key in ["Show permission prompts of servers in the Bell Feed",
                    "When macOS on a server asks for a permission, Batty says so. The server's Belfry must have this turned on too.",
                    "%@: turned off in Belfry there.", "%@: promptwatch isn't installed there.", "Permission Prompts of Servers (Batty Beta)"] {
            #expect(strings[key]?["comment"] != nil, "\(key)")
        }
    }
}
