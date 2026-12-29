// StatusJSONPayload.swift

import Foundation

/// Whether the Batty showing a remote terminal takes requests from it.
public nonisolated struct StatusClientPayload: Codable, Sendable, Equatable {
    public let answers: Bool
    /// `ok`, or why not, as in a failed verb's `--json`.
    public let status: String
    public let mac: String?
    public let app: String?
    /// The verbs it takes, as typed after `batty`.
    public let verbs: [String]?

    public init(answers: Bool, status: String, mac: String?, app: String?, verbs: [String]?) {
        self.answers = answers
        self.status = status
        self.mac = mac
        self.app = app
        self.verbs = verbs
    }
}

/// The `batty status --json` wire shape (#0384). Wraps `StatusPayload`
/// rather than duplicating its fields onto a new type, because `status
/// --json` must also represent every failure `status` can hit *before* it
/// ever reaches the app — broker unreachable, app unavailable, the app
/// running but unregistered, an unresolved app bundle, a declined request,
/// or the app terminating mid-request. That is the entire point of asking
/// for `--json` on a diagnostic command: a script gets valid JSON on stdout
/// in every one of those cases, never prose on stderr and empty stdout.
///
/// `state` uses the same symbolic names as `BattyXPCCore.XPCExitCode`'s
/// constants (`"ok"` for success), and `exitCode` is always the exact code
/// the process exits with, so the JSON can never say something different
/// from the exit code a caller already checked.
public nonisolated struct StatusJSONPayload: Codable, Sendable, Equatable {
    public let state: String
    public let exitCode: Int32
    public let message: String?
    public let status: StatusPayload?
    /// Only in a remote terminal that has a way to reach the Batty showing it. The rest is then
    /// about that Batty too, and there is no `status`.
    public let client: StatusClientPayload?

    public init(state: String, exitCode: Int32, message: String?, status: StatusPayload?, client: StatusClientPayload? = nil) {
        self.state = state
        self.exitCode = exitCode
        self.message = message
        self.status = status
        self.client = client
    }

    public static func ok(_ status: StatusPayload) -> StatusJSONPayload {
        StatusJSONPayload(state: "ok", exitCode: 0, message: nil, status: status)
    }

    /// The Batty showing a remote terminal answers; it doesn't tell its pid or counts.
    public static func ok(client: StatusClientPayload) -> StatusJSONPayload {
        StatusJSONPayload(state: "ok", exitCode: 0, message: nil, status: nil, client: client)
    }

    public static func failure(state: String, exitCode: Int32, message: String, client: StatusClientPayload? = nil) -> StatusJSONPayload {
        StatusJSONPayload(state: state, exitCode: exitCode, message: message, status: nil, client: client)
    }
}
