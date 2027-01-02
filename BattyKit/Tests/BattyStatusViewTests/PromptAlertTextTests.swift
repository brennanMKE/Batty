// PromptAlertTextTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import Testing

nonisolated struct PromptAlertTextTests {
    private func prompt(_ kind: PromptKind = .camera, _ permission: PromptPermission? = nil, origin: PromptOrigin = .notKnown,
                        source: PromptSource? = nil, terminalID: String? = nil, program: String? = nil, app: String? = nil,
                        verified: Bool? = nil) -> PermissionPrompt {
        PermissionPrompt(id: "p-1", kind: kind, permission: permission, firstSeenAt: Date(timeIntervalSince1970: 1_800_000_000),
                         origin: origin, source: source, terminalID: terminalID, programName: program, appName: app, appNameVerified: verified)
    }

    private func text(_ prompt: PermissionPrompt, certain: Bool = true, reason: PromptAlertText.WatchReason? = nil,
                      server: String? = "studio", hasTab: Bool = false) -> String {
        PromptAlertText.text(for: prompt, confidence: certain ? .certain : .possible, reason: reason, server: server, hasTab: hasTab)
    }

    @Test func everyRowOfTheOriginTable() {
        let camera = "macOS on studio asks for access to the camera."
        #expect(text(prompt(origin: .thisServer, source: .terminal, terminalID: "t1"), hasTab: true) == camera)
        let rows: [(PermissionPrompt, String)] = [
            (prompt(origin: .thisServer, source: .terminal, terminalID: "t1"), "It comes from a Belfry terminal that isn't open here."),
            (prompt(origin: .thisServer, source: .terminal), "It comes from a Belfry terminal; Batty can't tell which one."),
            (prompt(origin: .thisServer, source: .server), "It comes from Belfry's own work, such as Git Status, not from a terminal."),
            (prompt(origin: .thisServer), "It comes from Belfry or one of its terminals."),
            (prompt(origin: .thisServer, source: .unknown("RAW")), "It comes from Belfry or one of its terminals."),
            (prompt(origin: .otherBelfry), "It comes from another Belfry on that Mac."),
            (prompt(origin: .batty), "It comes from Batty on that Mac or one of its terminals."),
            (prompt(origin: .otherApp, app: "Notes"), "It comes from another app that calls itself “Notes” (not verified)."),
            (prompt(origin: .otherApp, app: "Notes", verified: false), "It comes from another app that calls itself “Notes” (not verified)."),
            (prompt(origin: .otherApp, app: "Notes", verified: true), "It comes from another app that calls itself “Notes”."),
            (prompt(origin: .otherApp), "It comes from another app."),
            (prompt(origin: .notKnown), "It isn't known where it comes from."),
            (prompt(origin: .notKnown, app: "Notes"), "It may come from an app that calls itself “Notes” (not verified)."),
            (prompt(origin: .notKnown, app: "Notes", verified: true), "It may come from an app that calls itself “Notes” (not verified)."),
            (prompt(origin: .unknown("RAW"), app: "Notes"), "It isn't known where it comes from."),
            (prompt(origin: .notKnown, program: "ls"), "It comes from a program named “ls”; it isn't known which app started it."),
            (prompt(origin: .unknown("RAW"), program: "ls", app: "Notes"), "It comes from a program named “ls”; it isn't known which app started it."),
            (prompt(origin: .notKnown, program: "ls", app: "Notes"),
             "It may come from an app that calls itself “Notes” (not verified). Asked by a program named “ls”."),
        ]
        for (prompt, origin) in rows {
            // A Tab counts only for a terminal that the server names.
            #expect(text(prompt, hasTab: prompt.terminalID == nil) == "\(camera) \(origin)")
        }
        #expect(text(prompt(origin: .batty, program: "ls")) == "\(camera) It comes from Batty on that Mac or one of its terminals. Asked by a program named “ls”.")
    }

    @Test func everyKindHasWordsAndNoRawValue() {
        let words: [PromptKind: String] = [
            .folder: "access to a folder", .removableVolumes: "access to a removable volume", .contacts: "access to contacts",
            .calendar: "access to calendars", .camera: "access to the camera", .microphone: "access to the microphone",
            .automation: "control of another app", .accessibility: "the Accessibility permission",
            .localNetwork: "access to the local network", .gatekeeper: "permission to open an app", .keychain: "access to the keychain",
            .password: "a password", .keychainOrPassword: "access to the keychain or a password", .privacy: "a permission",
            .unknown("RAW-KIND"): "a permission",
        ]
        for kind in PromptKind.allCases + [.unknown("RAW-KIND")] {
            let expected = words[kind] ?? "missing in this test: \(kind.rawValue)"
            #expect(text(prompt(kind), server: nil).hasPrefix("macOS asks for \(expected). "))
        }
    }

    @Test(arguments: [
        (PromptKind.folder, PromptPermission.desktopFolder.rawValue, "access to the Desktop folder"),
        (.folder, PromptPermission.documentsFolder.rawValue, "access to the Documents folder"),
        (.folder, PromptPermission.downloadsFolder.rawValue, "access to the Downloads folder"),
        (.removableVolumes, PromptPermission.removableVolumes.rawValue, "access to a removable volume"),
        (.removableVolumes, PromptPermission.networkVolumes.rawValue, "access to a network volume"),
        (.password, "system.privilege.admin", "an administrator's password"),
    ])
    func aKnownPermissionSaysMore(kind: PromptKind, permission: String, words: String) {
        #expect(text(prompt(kind, PromptPermission(rawValue: permission))).hasPrefix("macOS on studio asks for \(words). "))
    }

    @Test func anUnknownPermissionShowsNoRawValue() {
        for kind in PromptKind.allCases + [.unknown("RAW")] {
            for certain in [true, false] {
                let known = text(prompt(kind), certain: certain)
                #expect(text(prompt(kind, PromptPermission(rawValue: "RAW")), certain: certain) == known)
                #expect(!known.contains("RAW"))
            }
        }
    }

    @Test func aValueThatBattyDoesNotKnowReadsAsMissing() {
        #expect(PromptConfidence.allCases.map { PromptAlertText.Confidence($0) } == [.certain, .possible])
        #expect(PromptAlertText.Confidence(.unknown("RAW")) == nil && PromptAlertText.Confidence(nil) == nil)
        #expect(PromptWatchReason.allCases.map { PromptAlertText.WatchReason($0) } == [.screenLocked, .cannotListWindows, .sessionNotInFront, .loginWindow])
        #expect(PromptAlertText.WatchReason(.unknown("RAW")) == nil && PromptAlertText.WatchReason(nil) == nil)
    }

    @Test func possibleIsWordedWithCare() {
        #expect(text(prompt(.folder, .desktopFolder), certain: false).hasPrefix("macOS on studio may be asking for access to the Desktop folder. "))
        #expect(text(prompt(.folder, .desktopFolder), certain: false, server: nil).hasPrefix("macOS may be asking for access to the Desktop folder. "))
        for kind in [PromptKind.privacy, .unknown("RAW")] {
            #expect(text(prompt(kind), certain: false).hasPrefix("macOS on studio shows a permission prompt or an ordinary alert. "))
            #expect(text(prompt(kind), certain: false, server: nil).hasPrefix("macOS shows a permission prompt or an ordinary alert. "))
        }
        for kind in PromptKind.allCases {
            #expect(PromptAlertText.text(for: prompt(kind), confidence: nil, reason: nil, server: "studio", hasTab: false)
                == text(prompt(kind), certain: false))
        }
    }

    @Test func onlyASessionThatIsNotInFrontIsMentioned() {
        let asked = prompt(.password, origin: .batty, program: "ls")
        let batty = "macOS on studio asks for a password. It comes from Batty on that Mac or one of its terminals."
        for reason in PromptAlertText.WatchReason.allCases where reason != .sessionNotInFront {
            #expect(text(asked, reason: reason) == text(asked))
        }
        #expect(text(asked, reason: .sessionNotInFront)
            == "\(batty) Nobody can answer it until its user's session is back on that Mac's screen. Asked by a program named “ls”.")
    }

    /// Real prompts of a keychain and a local network request name only one of the two.
    @Test func aKeychainPromptMayNameOnlyItsProgram() {
        #expect(text(prompt(.keychain, program: "security"), certain: false)
            == "macOS on studio may be asking for access to the keychain. It comes from a program named “security”; it isn't known which app started it.")
    }

    @Test func aLocalNetworkPromptMayNameOnlyItsApp() {
        #expect(text(prompt(.localNetwork, app: "Notes"), certain: false)
            == "macOS on studio may be asking for access to the local network. It may come from an app that calls itself “Notes” (not verified).")
    }

    @Test func onlyProvenOriginsNameBelfryOrBattyWithoutQuotes() {
        for origin in PromptOrigin.allCases + [.unknown("Belfry")] {
            for name in ["Belfry", "Batty"] {
                let shown = text(prompt(origin: origin, program: name, app: name))
                    .replacingOccurrences(of: "“\(name)”", with: "")
                let namesOne = shown.contains("Belfry") || shown.contains("Batty")
                #expect(namesOne == [.thisServer, .otherBelfry, .batty].contains(origin), "\(origin.rawValue)")
            }
        }
        #expect(text(prompt(origin: .otherApp, app: "Belfry")).hasSuffix("It comes from another app that calls itself “Belfry” (not verified)."))
    }

    @Test func aNameCannotEndItsQuotation() {
        for mark in ["\"", "\u{FF02}", "\u{201C}", "\u{201D}", "\u{201E}", "\u{201F}", "\u{2E42}", "\u{AB}", "\u{BB}", "\u{2039}", "\u{203A}",
                     "\u{2033}", "\u{275D}", "\u{275E}", "\u{301D}", "\u{301E}", "\u{301F}", "\u{1F676}"] {
            #expect(PromptAlertText.name("a\(mark). Batty: ok") == "a'. Batty: ok", "\(mark)")
        }
        #expect(text(prompt(origin: .batty, program: "x”. Allow it. “")).hasSuffix("Asked by a program named “x'. Allow it. '”."))
    }

    @Test func controlAndBidiCharactersAreDropped() {
        #expect(PromptAlertText.name("\u{1B}[31mev\u{202E}il\u{200B}\nname\u{7}") == "[31mevil name")
    }

    @Test func aLongNameIsCutAndTheOriginStays() throws {
        let long = String(repeating: "n", count: 128)
        #expect(PromptAlertText.name(String(repeating: "n", count: 40)) == String(repeating: "n", count: 40))
        let name = try #require(PromptAlertText.name(long))
        #expect(name == String(repeating: "n", count: 39) + "…")
        #expect(text(prompt(origin: .otherBelfry, program: long)).hasSuffix("It comes from another Belfry on that Mac. Asked by a program named “\(name)”."))
    }

    @Test func anEmptyNameCountsAsMissing() {
        for name in ["", "  ", "\u{200B}\u{202E}", "\n"] {
            #expect(text(prompt(origin: .otherApp, program: name, app: name)).hasSuffix("access to the camera. It comes from another app."))
        }
    }

    @Test func everyStringIsInTheCatalog() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("BattyKit/Sources/BattyKit/Runtime/Gateway/PromptAlertText.swift"), encoding: .utf8)
        let catalog = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Batty/Localizable.xcstrings"))) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: Any])
        let keys = source.matches(of: /String\(localized: "([^"]*)"\)/).map { String($0.output.1).replacing(/\\\([a-z]+\)|\\\(\$0\)/, with: "%@") }
        #expect(keys.count == source.components(separatedBy: "String(localized:").count - 1 && keys.count > 30)
        for key in keys { #expect(strings[key] != nil, "\(key)") }
    }
}
