// RemoteTargetOptionTests.swift

import ArgumentParser
import BattyCLICore
@testable import BattyCLITestSupport
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct RemoteTargetOptionTests {
    private static let verbs = ["new", "project list", "project open", "project create", "project edit",
                                "server start", "server serve", "server list", "server wait", "server stop",
                                "server restart", "server share", "server unshare", "server tailnet"]
    /// Not in `verbs`, which are refused without a channel.
    private static let asking = ["status", "ping"]
    private nonisolated static let session = "11111111-1111-1111-1111-111111111111"

    private struct Outcome {
        var ran: [String?] = []
        var reports: [String] = []
        var exitCode: Int32 = 0
    }

    private func dispatch(_ arguments: [String], environment: [String: String] = ChannelDispatch.belfry, channel: (any RemoteChannelTransport)? = nil) throws -> Outcome {
        var outcome = Outcome()
        do {
            try BattyCLI.dispatch(
                arguments, environment: environment, channel: channel, terminal: ChannelDispatch.noTerminal, wait: ChannelDispatch.quiet,
                output: { Issue.record("printed \($0)") }, report: { outcome.reports.append($0) },
                execute: { outcome.ran.append(RemoteTerminalRouter.verbPath(of: type(of: $0))) })
        } catch let code as ExitCode {
            outcome.exitCode = code.rawValue
        }
        return outcome
    }

    private func line(_ path: String, on target: String?) -> [String] {
        path.split(separator: " ").map(String.init) + (target.map { ["--on", $0] } ?? []) + (RemoteTerminalRouterTests.arguments[path] ?? [])
    }

    @Test func onlyTheseVerbsTakeOnAndOnlyWithTheRemoteVerbs() throws {
        let listed = CapabilitiesCommand.verbs(flags: MCPToolGroupsFixtures.remoteOn).filter { $0.inputSchema.properties["on"] != nil }
        #expect(Set(listed.map(\.name)) == Set(Self.verbs + Self.asking))
        #expect(listed.allSatisfy { $0.inputSchema.properties["on"]?.enumValues == ["client", "host"] })
        let off = CapabilitiesCommand.verbs(flags: FeatureFlags(sharedProjectImages: true))
        #expect(off.allSatisfy { $0.inputSchema.properties["on"] == nil })
    }

    @Test func onHostRuns() throws {
        for path in Self.verbs {
            let outcome = try dispatch(line(path, on: "host"))
            #expect(outcome.ran == [path])
            #expect(outcome.reports.isEmpty)
        }
    }

    @Test func onClientIsTheDefault() throws {
        for path in Self.verbs {
            let explicit = try dispatch(line(path, on: "client"))
            let plain = try dispatch(line(path, on: nil))
            #expect(explicit.ran == plain.ran && explicit.reports == plain.reports)
            // The `server` verbs have nothing but the server's Batty without a channel.
            guard !path.hasPrefix("server ") else {
                #expect(explicit.ran == [path] && explicit.reports.isEmpty)
                continue
            }
            #expect(explicit.ran.isEmpty && explicit.exitCode == 1)
            #expect(explicit.reports == [RemoteVerbTable.refusalMessage(path: path, context: RemoteChannelClientTests.context)])
        }
    }

    @Test func onIsRefusedOutsideARemoteTerminal() throws {
        let otherApp = AgentContextNoteFixtures.battyPane.merging([BattyContextEnvironment.bundleIDKey: "com.example.other"]) { $1 }
        for environment in [[:], AgentContextNoteFixtures.full, AgentContextNoteFixtures.battyPane, otherApp] {
            for path in Self.verbs {
                for target in ["client", "host"] {
                    let outcome = try dispatch(line(path, on: target), environment: environment)
                    #expect(outcome.ran.isEmpty)
                    #expect(outcome.exitCode == 1)
                    #expect(outcome.reports == [RemoteTerminalRouter.onOutsideMessage(path: path)])
                }
            }
        }
        #expect(RemoteTerminalRouter.onOutsideMessage(path: "project list", own: .prod)
            == "batty: `--on` is only for a remote terminal; here `batty project list` already uses Batty on this Mac.")
    }

    @Test func onIsUnavailableWithoutTheRemoteVerbs() throws {
        var reports: [String] = []
        #expect(throws: ExitCode.failure) {
            _ = try RemoteTerminalRouter.route(
                try ProjectListCommand.parse(["--on", "host"]), environment: ChannelDispatch.belfry, channel: nil,
                flags: FeatureFlags(sharedProjectImages: true), report: { reports.append($0) })
        }
        #expect(reports == ["batty: --on isn't available in this build"])
    }

    @Test func anotherValueIsAUsageError() {
        for arguments in [["project", "list", "--on", "server"], ["project", "edit", "Web", "--on", "host"]] {
            do {
                _ = try dispatch(arguments)
                Issue.record("no error for \(arguments)")
            } catch {
                #expect(BattyCLI.exitCode(for: error) == .validationFailure)
            }
        }
    }

    @Test func fromSessionOnHostNeedsASession() throws {
        for verb in [["project", "create"], ["project", "edit", "Web"]] {
            let outcome = try dispatch(verb + ["--from-session", "--on", "host"])
            #expect(outcome.ran.isEmpty)
            #expect(outcome.exitCode == 1)
            #expect(outcome.reports == [RemoteTerminalRouter.onHostNeedsSessionMessage(context: RemoteChannelClientTests.context)])
            #expect(try dispatch(verb + ["--from-session", "--session", Self.session, "--on", "host"]).ran.count == 1)
        }
        #expect(RemoteTerminalRouter.onHostNeedsSessionMessage(context: RemoteChannelClientTests.context, own: .prod)
            == "batty: `--from-session` with `--on host` needs `--session <id>`: this terminal isn't in a Session of Batty on cameron.")
    }

    @Test func onHostNeverUsesTheChannel() throws {
        for path in Self.verbs {
            let transport = ScriptedChannelTransport(.noClient)
            #expect(try dispatch(line(path, on: "host"), channel: transport).ran == [path])
            #expect(transport.sent.isEmpty)
        }
    }

    @Test func statusAndPingRunWithEitherTarget() throws {
        for path in Self.asking {
            for target in [nil, "client", "host"] {
                #expect(try dispatch(line(path, on: target)).ran == [path])
                #expect(try dispatch(line(path, on: target), channel: ScriptedChannelTransport(.noClient)).ran == [path])
            }
            #expect(try dispatch(line(path, on: "host"), environment: [:]).reports == [RemoteTerminalRouter.onOutsideMessage(path: path)])
        }
    }

    @Test func bareBattyTakesOn() throws {
        #expect(try dispatch(["--on", "host", "/tmp"]).ran == ["new"])
        #expect(try dispatch(["/tmp"]).ran.isEmpty)
    }

    /// Outside a remote terminal. A call that passes it all the same gets the command's own message.
    @Test func mcpDoesNotOfferOnOutsideARemoteTerminal() throws {
        let catalog = MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: MCPToolGroupsFixtures.remoteOn))
        for path in Self.verbs + Self.asking {
            let name = path.replacingOccurrences(of: " ", with: "_")
            let tool = try #require(catalog.tool(named: name))
            guard case let .object(schema) = tool.inputSchema, case let .object(properties)? = schema["properties"] else {
                Issue.record("no properties for \(name)")
                continue
            }
            #expect(properties["on"] == nil)
        }
    }
}
