// PromptAlertText.swift

import BattyChannelCore
import BelfryProtocol
import Foundation

/// The Bell Feed text of a permission prompt: Batty's own sentences, with names from other programs
/// only in quotation marks. A value that Batty doesn't know gets general words and is never shown.
nonisolated enum PromptAlertText {
    static let nameLimit = 40

    /// Whether the server is sure that this is a permission prompt: macOS draws an ordinary alert in
    /// the same kind of window.
    enum Confidence: CaseIterable {
        case certain, possible

        /// nil for a value that Batty doesn't know, as for a missing one.
        init?(_ sent: PromptConfidence?) {
            switch sent {
            case .certain: self = .certain
            case .possible: self = .possible
            case .unknown, nil: return nil
            }
        }
    }

    /// Why the server can't see everything on its screen.
    enum WatchReason: CaseIterable {
        case screenLocked, cannotListWindows
        /// The screen shows another user's session or the login window.
        case sessionNotInFront
        case loginWindow

        /// nil for a value that Batty doesn't know, as for a missing one.
        init?(_ sent: PromptWatchReason?) {
            switch sent {
            case .screenLocked: self = .screenLocked
            case .cannotListWindows: self = .cannotListWindows
            case .sessionNotInFront: self = .sessionNotInFront
            case .loginWindow: self = .loginWindow
            case .unknown, nil: return nil
            }
        }
    }

    /// nil for a `confidence` or `reason` that is missing or that Batty doesn't know. A missing
    /// confidence counts as `.possible`; a missing reason says nothing about the screen, not even
    /// that it is unlocked. `server` is its name on this Mac, nil for this Mac itself. `hasTab` says whether
    /// `prompt.terminalID` is open in a Tab here, whose path the entry then shows.
    static func text(for prompt: PermissionPrompt, confidence: Confidence?, reason: WatchReason?, server: String?, hasTab: Bool) -> String {
        let program = name(prompt.programName)
        let onlyProgram = onlyItsProgramIsKnown(prompt) ? program : nil
        return [
            request(prompt, isCertain: confidence == .certain, server: server),
            onlyProgram.map { String(localized: "It comes from a program named “\($0)”; it isn't known which app started it.") }
                ?? origin(prompt, hasTab: hasTab),
            reason == .sessionNotInFront
                ? String(localized: "Nobody can answer it until its user's session is back on that Mac's screen.") : nil,
            onlyProgram != nil ? nil : program.map { String(localized: "Asked by a program named “\($0)”.") },
        ]
        .compactMap(\.self)
        .joined(separator: " ")
    }

    /// Whether the notification, which is sent only once, needs to wait no longer.
    /// A prompt often comes first as `privacy`, and its real kind about a second later: until then
    /// neither a sure server nor a name says what is asked for. A kind that Batty doesn't know is
    /// the real one, so there only a name or a permission is worth the wait.
    static func hasDetails(_ prompt: PermissionPrompt, confidence: Confidence?) -> Bool {
        if prompt.permission != nil { return true }
        let isNamed = name(prompt.programName) != nil || name(prompt.appName) != nil
        return switch prompt.kind {
        case .privacy: false
        case .unknown: isNamed
        default: isNamed || confidence == .certain
        }
    }

    /// Another program's name, safe between quotation marks: one line without control, bidi and
    /// invisible characters, and without a mark that could end the quotation.
    static func name(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var scalars = String.UnicodeScalarView()
        for scalar in ChannelText.clean(raw).unicodeScalars {
            scalars.append(isDoubleQuotationMark(scalar) ? "'" : scalar)
        }
        guard !scalars.isEmpty else { return nil }
        return ChannelText.shortened(String(scalars), to: nameLimit)
    }

    private static func isDoubleQuotationMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x22, 0xFF02, // straight, full width
             0x201C...0x201F, 0x2E42, // curly and low
             0xAB, 0xBB, 0x2039, 0x203A, // angle
             0x2033, 0x2036, 0x275D, 0x275E, 0x301D...0x301F, 0x1F676...0x1F678: // primes and ornaments
            true
        default: false
        }
    }

    private static func request(_ prompt: PermissionPrompt, isCertain: Bool, server: String?) -> String {
        let permission = permission(prompt)
        if isCertain {
            let permission = permission ?? String(localized: "a permission")
            return if let server {
                String(localized: "macOS on \(server) asks for \(permission).")
            } else {
                String(localized: "macOS asks for \(permission).")
            }
        }
        return switch (permission, server) {
        case (let permission?, let server?): String(localized: "macOS on \(server) may be asking for \(permission).")
        case (let permission?, nil): String(localized: "macOS may be asking for \(permission).")
        case (nil, let server?): String(localized: "macOS on \(server) shows a permission prompt or an ordinary alert.")
        case (nil, nil): String(localized: "macOS shows a permission prompt or an ordinary alert.")
        }
    }

    /// What the prompt asks for, or nil when the kind doesn't say.
    private static func permission(_ prompt: PermissionPrompt) -> String? {
        switch prompt.kind {
        case .folder:
            switch prompt.permission {
            case .desktopFolder: String(localized: "access to the Desktop folder")
            case .documentsFolder: String(localized: "access to the Documents folder")
            case .downloadsFolder: String(localized: "access to the Downloads folder")
            default: String(localized: "access to a folder")
            }
        case .removableVolumes:
            prompt.permission == .networkVolumes
                ? String(localized: "access to a network volume") : String(localized: "access to a removable volume")
        case .contacts: String(localized: "access to contacts")
        case .calendar: String(localized: "access to calendars")
        case .camera: String(localized: "access to the camera")
        case .microphone: String(localized: "access to the microphone")
        case .automation: String(localized: "control of another app")
        case .accessibility: String(localized: "the Accessibility permission")
        case .localNetwork: String(localized: "access to the local network")
        case .gatekeeper: String(localized: "permission to open an app")
        case .keychain: String(localized: "access to the keychain")
        case .password:
            prompt.permission?.rawValue == "system.privilege.admin"
                ? String(localized: "an administrator's password") : String(localized: "a password")
        case .keychainOrPassword: String(localized: "access to the keychain or a password")
        case .privacy, .unknown: nil
        }
    }

    /// The server knows neither the origin nor an app that it may come from.
    private static func onlyItsProgramIsKnown(_ prompt: PermissionPrompt) -> Bool {
        switch prompt.origin {
        case .notKnown: name(prompt.appName) == nil
        case .unknown: true
        case .thisServer, .otherBelfry, .batty, .otherApp: false
        }
    }

    /// Only an origin that the server has proven names Belfry or Batty, without quotation marks.
    private static func origin(_ prompt: PermissionPrompt, hasTab: Bool) -> String? {
        switch prompt.origin {
        case .thisServer:
            if prompt.terminalID != nil {
                return hasTab ? nil : String(localized: "It comes from a Belfry terminal that isn't open here.")
            }
            return switch prompt.source {
            case .terminal: String(localized: "It comes from a Belfry terminal; Batty can't tell which one.")
            case .server: String(localized: "It comes from Belfry's own work, such as Git Status, not from a terminal.")
            case .unknown, nil: String(localized: "It comes from Belfry or one of its terminals.")
            }
        case .otherBelfry: return String(localized: "It comes from another Belfry on that Mac.")
        case .batty: return String(localized: "It comes from Batty on that Mac or one of its terminals.")
        case .otherApp:
            guard let app = name(prompt.appName) else { return String(localized: "It comes from another app.") }
            return prompt.appNameVerified == true
                ? String(localized: "It comes from another app that calls itself “\(app)”.")
                : String(localized: "It comes from another app that calls itself “\(app)” (not verified).")
        case .notKnown:
            // Only a claim, so it is never the origin itself.
            guard let app = name(prompt.appName) else { return String(localized: "It isn't known where it comes from.") }
            return String(localized: "It may come from an app that calls itself “\(app)” (not verified).")
        case .unknown: return String(localized: "It isn't known where it comes from.")
        }
    }
}
