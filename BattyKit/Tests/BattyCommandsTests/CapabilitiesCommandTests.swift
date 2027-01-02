// CapabilitiesCommandTests.swift

import BattyChannelCore
import BattyCLICore
@testable import BattyCLITestSupport
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import batty

/// Covers `batty capabilities` (#0384). Calls `CapabilitiesCommand.verbs()`
/// / `.buildPayload()` directly rather than `.run()`: both are pure, local,
/// no-XPC functions by design (the pinned decision this issue records — no
/// app round trip, must work even when Batty is not running), so calling
/// them here exercises the real production code path without ever touching
/// a live app or broker connection, unlike most other commands in this
/// target — `StatusCommand.run()` itself takes no injectable parameters, so
/// it still isn't unit-testable directly (see `AppConnectDanceTests` for the
/// wiring it delegates to, which #0365 made testable).
struct CapabilitiesCommandTests {

    // MARK: - Verb roster

    static let roster: Set<String> = [
        "new", "ping", "status", "list",
        "session info", "session focus", "session close", "session remind", "session rename", "session set", "session mute", "session unmute",
        "pane split", "pane close", "pane focus", "pane hide", "pane show", "pane wait", "pane state", "pane output",
        "tab focus",
        "tab new", "tab rename", "tab close",
        "project list", "project open", "project create", "project edit", "background list", "background apply",
        "reminder list", "reminder cancel",
        "bell list", "bell clear", "bell jump",
        "server start", "server share", "server serve", "server list", "server stop", "server restart", "server unshare", "server tailnet", "server wait",
        "id", "notify", "mcp", "agent install", "agent context", "capabilities",
        "remote servers", "remote list", "remote output", "remote usage", "remote open", "remote attach", "remote set", "remote terminate",
        "terminal show",
    ]

    static let serverVerbs: Set<String> = [
        "server start", "server share", "server serve", "server list", "server stop", "server restart", "server unshare", "server tailnet", "server wait",
    ]

    @Test func verbRosterListsEveryShippedVerb() {
        #expect(Set(CapabilitiesCommand.verbs().map(\.name)) == Self.roster)
    }

    @Test func skillInstallLinesNameAgentInstallThenTheSiteZip() throws {
        let lines = CapabilitiesCommand.skillInstallLines()
        let text = lines.joined(separator: "\n")
        #expect(CapabilitiesCommand.skillDownloadURL == "https://batty.sstools.co/docs/skill/batty-cli-skill-latest.zip")
        let installIndex = try #require(lines.firstIndex { $0.contains("agent install [--dry-run] [--project DIR]") })
        let urlIndex = try #require(lines.firstIndex { $0.contains(CapabilitiesCommand.skillDownloadURL) })
        #expect(installIndex < urlIndex)
        #expect(!text.contains("git clone"))
    }

    @Test func prodPayloadListsMcpAndAgentVerbs() {
        let prod = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier)
        for payload in [CapabilitiesCommand.buildPayload(flags: prod), CapabilitiesCommand.buildPayload()] {
            let names = Set(payload.verbs.map(\.name))
            #expect(names.isSuperset(of: ["mcp", "agent install", "agent context"]))
        }
    }

    @Test func prodPayloadListsServerVerbs() {
        let prod = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier)
        for payload in [CapabilitiesCommand.buildPayload(flags: prod), CapabilitiesCommand.buildPayload()] {
            #expect(Set(payload.verbs.map(\.name)).isSuperset(of: Self.serverVerbs))
        }
    }

    @Test func prodPayloadListsRemoteViewOptions() throws {
        let prod = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:])
        for payload in [CapabilitiesCommand.buildPayload(flags: prod), CapabilitiesCommand.buildPayload()] {
            let split = try #require(payload.verbs.first { $0.name == "pane split" })
            #expect(split.inputSchema.properties["server"] != nil)
            #expect(split.inputSchema.properties["predicate"] != nil)
            #expect(split.inputSchema.properties["level"] != nil)
            #expect((try #require(split.inputSchema.properties["view"]).enumValues ?? []).contains("logs"))
        }
    }

    @Test func stopAndRestartAreDestructive() {
        #expect(CapabilitiesCommand.annotations(forVerbPath: "server stop").destructiveHint)
        #expect(CapabilitiesCommand.annotations(forVerbPath: "server restart").destructiveHint)
    }

    @Test func shareIsIdempotentAndUnshareIsNotDestructive() {
        let share = CapabilitiesCommand.annotations(forVerbPath: "server share")
        #expect(share.idempotentHint && !share.destructiveHint && !share.readOnlyHint)
        let unshare = CapabilitiesCommand.annotations(forVerbPath: "server unshare")
        #expect(!unshare.destructiveHint && !unshare.idempotentHint)
        #expect(CapabilitiesCommand.annotations(forVerbPath: "server list").readOnlyHint)
    }

    @Test func tailnetIsIdempotentNotDestructiveAndOpenWorld() {
        #expect(CapabilitiesCommand.annotations(forVerbPath: "server tailnet")
            == .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: true))
    }

    @Test func capabilitiesListsSessionRemind() {
        #expect(CapabilitiesCommand.verbs().contains { $0.name == "session remind" })
        #expect(CapabilitiesCommand.annotations(forVerbPath: "session remind")
            == .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false))
    }

    @Test func verbRosterDoesNotAdvertiseWatch() {
        // #0384 pinned decision: `XPCVerb.watch` exists app-side but has no
        // CLI command (#0145 owns finishing it) — capabilities must not
        // claim a verb the CLI cannot actually run.
        let names = CapabilitiesCommand.verbs().map(\.name)
        #expect(!names.contains("watch"))
    }

    @Test func nounSubcommandsAreReportedAsNounVerbNotBareNoun() {
        // `session` and `pane` are never directly invocable; only their
        // leaves should appear, joined with the noun.
        let names = Set(CapabilitiesCommand.verbs().map(\.name))
        #expect(!names.contains("session"))
        #expect(!names.contains("pane"))
        #expect(names.contains("session info"))
        #expect(names.contains("pane split"))
        #expect(names.contains("pane close"))
    }

    @Test func idVerbReportsItsWhoamiAlias() {
        let idVerb = CapabilitiesCommand.verbs().first { $0.name == "id" }
        #expect(idVerb?.aliases == ["whoami"])
    }

    @Test func paneSplitAbstractMentionsCommandAndWait() throws {
        let abstract = try #require(CapabilitiesCommand.verbs().first { $0.name == "pane split" }).abstract
        #expect(abstract.contains("--command"))
        #expect(abstract.contains("--wait"))
    }

    @Test func everyVerbHasANonEmptyAbstract() {
        for verb in CapabilitiesCommand.verbs() {
            #expect(!verb.abstract.isEmpty, "\(verb.name) is missing an abstract")
        }
    }

    @Test func capabilitiesVerbReportsItself() {
        // The roster is derived from BattyCLI's own subcommand tree, which
        // capabilities is registered in — so it must see itself.
        let names = Set(CapabilitiesCommand.verbs().map(\.name))
        #expect(names.contains("capabilities"))
    }

    // MARK: - Exit-code vocabulary

    @Test func exitCodeTableMatchesXPCExitCodeConstants() {
        let codes = Dictionary(uniqueKeysWithValues: CapabilitiesCommand.buildPayload().exitCodes.map { ($0.code, $0.meaning) })
        #expect(codes[XPCExitCode.brokerUnreachable] != nil)
        #expect(codes[XPCExitCode.appUnavailable] != nil)
        #expect(codes[XPCExitCode.requestFailed] != nil)
        #expect(codes[XPCExitCode.sessionTerminated] != nil)
        #expect(codes[XPCExitCode.appRunningUnregistered] != nil)
        #expect(codes[XPCExitCode.appBundleUnresolved] != nil)
        #expect(codes[XPCExitCode.commandFailed] != nil)
        #expect(codes[XPCExitCode.waitIncomplete] != nil)
        #expect(codes[0] != nil, "success (0) must be documented")
        #expect(codes[1] != nil, "CLI-side failure (1) must be documented")
        #expect(codes[64] != nil, "ArgumentParser's invalid-syntax code (64) must be documented")
    }

    @Test func exitCodeTableIsSortedAscendingWithNoDuplicates() {
        let codes = CapabilitiesCommand.buildPayload().exitCodes.map(\.code)
        #expect(codes == codes.sorted())
        #expect(Set(codes).count == codes.count)
    }

    @Test func waitExitCodeMeaningsSayTheCommandNotBattyFailed() throws {
        let codes = Dictionary(uniqueKeysWithValues: CapabilitiesCommand.buildPayload().exitCodes.map { ($0.code, $0.meaning) })
        let failed = try #require(codes[XPCExitCode.commandFailed])
        let incomplete = try #require(codes[XPCExitCode.waitIncomplete])
        #expect(failed.contains("exitCode"))
        #expect(incomplete.contains("waitResult"))
        for meaning in [failed, incomplete] {
            #expect(!meaning.contains("replied with a failure"))
        }
    }

    @Test func exitCodeTableHasExactlySixteenEntries() {
        // 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 13, 64 — the full vocabulary (8 is the
        // awaiting-confirmation code; 9 and 10 are the wait outcomes; 13 says that nothing was done) — plus
        // the remote limit code, `awaitingUser` (12) and `partlyDone` (14), listed in both variants
        // with the `remoteTerminals` flag. A future code added to XPCExitCode should
        // grow this list, so this count is meant to be revisited
        // deliberately, not silently pass.
        #expect(CapabilitiesCommand.buildPayload().exitCodes.count == 16)
        #expect(CapabilitiesCommand.exitCodes(flags: FeatureFlags(sharedProjectImages: false)).count == 13)
    }

    // MARK: - JSON encoding

    @Test func payloadJSONTopLevelKeysAreStable() throws {
        let data = try JSONEncoder().encode(CapabilitiesCommand.buildPayload())
        let raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        // #0402: `jsonSchemaDialect` is additive; the original three keys
        // (#0384) are untouched.
        #expect(Set(raw.keys) == ["cliVersion", "verbs", "exitCodes", "jsonSchemaDialect"])
        let verbs = try #require(raw["verbs"] as? [[String: Any]])
        // #0402: `inputSchema`/`annotations` are additive; `{name, abstract,
        // aliases}` (#0384) is untouched.
        #expect(Set(verbs[0].keys) == ["name", "abstract", "aliases", "inputSchema", "annotations", "remoteTerminal"])
        let exitCodes = try #require(raw["exitCodes"] as? [[String: Any]])
        #expect(Set(exitCodes[0].keys) == ["code", "meaning"])
    }

    @Test func payloadRoundTrips() throws {
        let payload = CapabilitiesCommand.buildPayload()
        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(CapabilitiesPayload.self, from: data)
        #expect(decoded == payload)
    }

    // MARK: - Agent skill install pointer (#0403)

    @Test func plainTextSummaryAppendsTheSkillBlockExactlyOnceAfterExitCodes() throws {
        let payload = CapabilitiesCommand.buildPayload()
        let text = CapabilitiesCommand.plainTextSummary(payload)
        let lines = text.components(separatedBy: "\n")
        #expect(lines.filter { $0 == "agent skill:" }.count == 1)
        let exitCodesIndex = try #require(lines.firstIndex(of: "exit codes:"))
        let skillIndex = try #require(lines.firstIndex(of: "agent skill:"))
        #expect(skillIndex > exitCodesIndex)
        #expect(lines.suffix(from: skillIndex).elementsEqual(CapabilitiesCommand.skillInstallLines()))
    }

    @Test func plainTextSummaryNeverLeaksIntoTheJSONPayloadShape() throws {
        // Structural guarantee, not a substring check: `--json` encodes
        // `CapabilitiesPayload` directly (see `run()`), which has no field
        // this text could occupy — `payloadJSONTopLevelKeysAreStable` above
        // already pins the exact key set. This test pins the companion half:
        // the plain-text renderer is a pure function of the payload with no
        // side channel back into it.
        let payload = CapabilitiesCommand.buildPayload()
        let data = try JSONEncoder().encode(payload)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("agent skill"))
        #expect(!json.contains("git clone"))
    }

    @Test func plainTextMarksVerbsOnlyInARemoteTerminal() {
        let payload = CapabilitiesCommand.buildPayload()
        let usual = CapabilitiesCommand.plainTextSummary(payload)
        #expect(!usual.contains("(refused here)"))
        #expect(!usual.contains("(acts on "))
        let remote = CapabilitiesCommand.plainTextSummary(payload, remote: BelfryTerminalContext(terminalID: "t-1", host: "cameron"), own: .beta)
        let lines = remote.components(separatedBy: "\n")
        #expect(lines.contains { $0.hasPrefix("  remote list (refused here) — ") })
        #expect(lines.contains { $0.hasPrefix("  id (alias: whoami) (client: the user's Batty) — ") })
        #expect(lines.contains { $0.hasPrefix("  status (client: the user's Batty) — ") })
        #expect(lines.contains { $0.hasPrefix("  server share (acts on Batty Beta on cameron) — ") })
        #expect(lines.contains { $0.hasPrefix("  notify (client: the user's Batty) — ") })
        #expect(lines.contains { $0.hasPrefix("  capabilities — ") })
        #expect(remote.replacingOccurrences(of: " (refused here)", with: "").replacingOccurrences(of: " (client: the user's Batty)", with: "").replacingOccurrences(of: " (acts on Batty Beta on cameron)", with: "") == usual)
    }

    @Test func agentNotesReachTheVerbPayload() throws {
        let verbs = CapabilitiesCommand.verbs(flags: .allOnForTests)
        let mute = try #require(verbs.first { $0.name == "session mute" })
        #expect(mute.agentNotes != nil)
        let ping = try #require(verbs.first { $0.name == "ping" })
        #expect(ping.agentNotes == nil)
        let raw = try #require(JSONSerialization.jsonObject(with: try JSONEncoder().encode(ping)) as? [String: Any])
        #expect(raw["agentNotes"] == nil)
    }

    // MARK: - In a remote terminal

    private func run(_ arguments: [String] = ["--json"], environment: [String: String] = ChannelDispatch.belfry, channel: (any RemoteChannelTransport)?) throws -> String {
        var output: [String] = []
        // Throws for any exit code but 0.
        try CapabilitiesCommand.parse(arguments).run(environment: environment, channel: channel) { output.append($0) }
        #expect(output.count == 1)
        return output.first ?? ""
    }

    private func payload(environment: [String: String] = ChannelDispatch.belfry, channel: (any RemoteChannelTransport)?) throws -> CapabilitiesPayload {
        try JSONDecoder().decode(CapabilitiesPayload.self, from: Data(run(environment: environment, channel: channel).utf8))
    }

    /// `ChannelDispatch.belfry` has no secret, which is what a channel needs.
    private static let withChannel = ChannelDispatch.belfry.merging(["BELFRY_SOCKET": "/nowhere/s", "BELFRY_STATUS_SECRET": "s3cret"]) { $1 }

    @Test func marksFollowTheUsersBatty() throws {
        let transport = try RemoteClientToolsFixtures.answering(RemoteClientToolsFixtures.older)
        let marked = try payload(environment: Self.withChannel, channel: transport)
        let places = Dictionary(uniqueKeysWithValues: marked.verbs.map { ($0.name, $0.remoteTerminal) })
        #expect(places["id"] == .client && places["pane split"] == .client)
        #expect(places["tab new"] == .refused)
        #expect(places["server share"] == .host && places["capabilities"] == .local)
        #expect(marked.client?.answers == true && marked.client?.mac == "MacBook" && marked.client?.app == "Batty/1.6.10")
        #expect(transport.actions == [.hello])
        #expect(transport.sent.allSatisfy { $0.limit == .seconds(3) && $0.total == .seconds(4) })

        let plain = try run([], environment: Self.withChannel, channel: transport).components(separatedBy: "\n")
        #expect(plain[1].hasPrefix("the user's Batty: Batty 1.6.10 on MacBook answers. Batty 1.6.10 on MacBook can't do these; update it there: "))
        #expect(plain[2] == "verbs:")
        #expect(plain.contains { $0.hasPrefix("  tab new (refused here) — ") })
    }

    @Test func noAnswerKeepsTheTableAndExitsZero() throws {
        for outcome in [RemoteChannelOutcome.noClient, .unknown, .unreachable] {
            let marked = try payload(environment: Self.withChannel, channel: ScriptedChannelTransport(outcome))
            #expect(marked.verbs == CapabilitiesCommand.verbs())
            #expect(marked.client?.answers == false && marked.client?.reason != nil)
        }
    }

    @Test func nothingIsAskedOutsideARemoteTerminal() throws {
        for environment in [[:], AgentContextNoteFixtures.full, AgentContextNoteFixtures.battyPane] {
            let transport = ScriptedChannelTransport(.noClient)
            #expect(try payload(environment: environment, channel: transport) == CapabilitiesCommand.buildPayload())
            #expect(transport.sent.isEmpty)
        }
    }

    @Test func theClientKeyIsOnlyInARemoteTerminal() throws {
        func keys(_ environment: [String: String]) throws -> Set<String> {
            let text = try run(environment: environment, channel: ScriptedChannelTransport(.noClient))
            return Set(try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]).keys)
        }
        let usual: Set<String> = ["cliVersion", "verbs", "exitCodes", "jsonSchemaDialect"]
        #expect(try keys([:]) == usual)
        #expect(try keys(Self.withChannel) == usual.union(["client"]))
    }

    @Test func withoutAChannelItSaysSo() throws {
        let marked = try payload(channel: nil)
        #expect(marked.client?.status == "noChannel" && marked.client?.answers == false)
        #expect(marked.verbs.first { $0.name == "id" }?.remoteTerminal == .refused)
        #expect(marked.verbs.first { $0.name == "server start" }?.remoteTerminal == .host)
    }
}
