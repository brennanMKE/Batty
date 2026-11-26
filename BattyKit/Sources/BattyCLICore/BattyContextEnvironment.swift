// BattyContextEnvironment.swift

import BattyXPCCore
import Foundation

/// The `BATTY_*` environment variables Batty injects into every surface at
/// spawn (#0281), so every child process in the pane — the shell, `batty`
/// itself, an agent like Claude Code — inherits them. A fourth variable,
/// ``BattyContextEnvironment/bundleIDKey``, names the app that set them; it
/// is deliberately not a case here, because `allCases` means the identity
/// triple.
///
/// `nonisolated` at the type level: under this package's
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, an unannotated type's
/// synthesized conformances (and its static members) are themselves
/// main-actor-isolated, which fails to compile from `batty`'s `nonisolated
/// func run()` command bodies (`ArgumentParser`'s own requirement). Same
/// discipline as `BattyXPCCore`'s payload types.
public nonisolated enum BattyContextEnvironmentKey: String, Sendable, CaseIterable {
    case sessionID = "BATTY_SESSION_ID"
    case paneID = "BATTY_PANE_ID"
    case tabID = "BATTY_TAB_ID"
}

/// Foundation-only environment lookup shared by ``BattyIdentityContext``
/// (`batty id`) and ``BattyTargetResolver`` (the explicit-flag → env →
/// focused-element chain). No XPC, no app round-trip.
public nonisolated enum BattyContextEnvironment {
    /// The bundle identifier of the app that spawned the Pane. Prod and Beta
    /// each have their own CLI; one must never adopt the other's Pane ids,
    /// which name nothing in its own app.
    public static let bundleIDKey = "BATTY_BUNDLE_ID"

    /// The libghostty `env` entry for the marker, or nil when the app has
    /// no bundle identifier.
    public static func bundleIDEntry(_ bundleIdentifier: String?) -> String? {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return nil }
        return "\(bundleIDKey)=\(bundleIdentifier)"
    }

    /// Whose Pane the environment describes, relative to the CLI's variant.
    /// An unknown bundle id is `other`: the CLI never acts on ids it can't
    /// vouch for. `unmarked` is a shell from a build older than the marker.
    public enum Ownership: Equatable, Sendable {
        case unmarked
        case own
        case other(bundleID: String)
    }

    /// `own` defaults to the CLI's compile-time variant. The app itself is
    /// never built with the Beta flag, so it must not call this with the
    /// default.
    public static func ownership(
        in environment: [String: String],
        own: ServiceNames.Variant = ServiceNames.current
    ) -> Ownership {
        guard let raw = environment[bundleIDKey], !raw.isEmpty else { return .unmarked }
        return raw == own.appBundleIdentifier ? .own : .other(bundleID: raw)
    }

    /// Distinguishes "not set" from "set but not a UUID" — callers need
    /// both cases, and they treat them differently (`BattyIdentityContext`
    /// errors on either; `BattyTargetResolver` treats a malformed env value
    /// as absent — see its doc for why).
    public enum LookupResult: Equatable, Sendable {
        case absent
        case malformed(String)
        case value(UUID)
    }

    /// Reads and parses one `BATTY_*` variable from `environment`, which
    /// defaults to the real process environment. Tests should always pass
    /// an explicit fixture dictionary so the absent/malformed paths are
    /// hermetic rather than depending on the test runner's own env. Ids set
    /// by another app's Pane read as absent.
    public static func lookup(
        _ key: BattyContextEnvironmentKey,
        in environment: [String: String] = ProcessInfo.processInfo.environment,
        own: ServiceNames.Variant = ServiceNames.current
    ) -> LookupResult {
        if case .other = ownership(in: environment, own: own) { return .absent }
        guard let raw = environment[key.rawValue], !raw.isEmpty else { return .absent }
        guard let uuid = UUID(uuidString: raw) else { return .malformed(raw) }
        return .value(uuid)
    }
}
