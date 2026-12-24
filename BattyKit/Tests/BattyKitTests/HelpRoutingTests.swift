// HelpRoutingTests.swift

import ArgumentParser
import Testing
@testable import batty

@Suite struct HelpRoutingTests {
    private let paneSplitHelp: HelpRouting.Route = .help(["pane", "split", "--help"])

    @Test func helpNounVerbRoutesToVerbHelp() {
        #expect(HelpRouting.route(["help", "pane", "split"]) == paneSplitHelp)
    }

    @Test func quotedSingleArgumentRoutesToVerbHelp() {
        #expect(HelpRouting.route(["help", "pane split"]) == paneSplitHelp)
    }

    @Test func helpTypoIsUnknownCommand() {
        #expect(HelpRouting.route(["help", "pane", "splt"]) == .unknownCommand("pane splt"))
        let message = HelpRouting.unknownCommandMessage("pane splt")
        #expect(message.contains("unknown command 'pane splt'"))
        #expect(message.contains("batty capabilities"))
    }

    @Test func helpBogusIsUnknownCommand() {
        #expect(HelpRouting.route(["help", "bogus"]) == .unknownCommand("bogus"))
    }

    @Test func bareHelpIsRootHelp() {
        #expect(HelpRouting.route(["help"]) == .help(["--help"]))
    }

    @Test func rootHelpFlagBeforeVerbRoutesToVerbNotNew() {
        #expect(HelpRouting.route(["--help", "pane", "split"]) == paneSplitHelp)
        #expect(HelpRouting.route(["-h", "pane", "split"]) == paneSplitHelp)
    }

    @Test func nounHelpFlagBeforeVerbRoutesToVerb() {
        #expect(HelpRouting.route(["pane", "--help", "split"]) == paneSplitHelp)
    }

    @Test func nounHelpSubcommandRoutesToVerb() {
        #expect(HelpRouting.route(["pane", "help", "split"]) == paneSplitHelp)
        #expect(HelpRouting.route(["pane", "help"]) == .help(["pane", "--help"]))
        #expect(HelpRouting.route(["pane", "help", "nope"]) == .unknownCommand("pane nope"))
    }

    @Test func aliasesResolve() {
        #expect(HelpRouting.route(["help", "whoami"]) == .help(["whoami", "--help"]))
    }

    @Test(arguments: [
        ["pane", "split", "-h"], ["pane", "split", "--help"], ["pane", "close", "--help"],
        ["tab", "new", "--command", "x --help"], ["~/src", "--help"], ["--version"],
        ["-h"], ["--help"], ["pane", "--help"], [],
    ])
    func leafTokensPassThrough(arguments: [String]) {
        #expect(HelpRouting.route(arguments) == .passThrough)
    }

    @Test(arguments: [
        (["help", "pane", "split"], "USAGE: batty pane split"),
        (["help", "pane split"], "USAGE: batty pane split"),
        (["--help", "pane", "split"], "USAGE: batty pane split"),
        (["pane", "--help", "split"], "USAGE: batty pane split"),
        (["pane", "help", "split"], "USAGE: batty pane split"),
        (["pane", "help"], "USAGE: batty pane"),
        (["help"], "OVERVIEW: Control Batty"),
    ])
    func everyRoutedHelpRendersThatCommandsHelp(arguments: [String], expected: String) throws {
        guard case .help(let argv) = HelpRouting.route(arguments) else {
            Issue.record("expected a help route for \(arguments)")
            return
        }
        let message = helpMessage(argv)
        #expect(message?.contains(expected) == true)
        #expect(message?.contains("USAGE: batty new") == false)
    }

    @Test func shortHelpWorksOnEveryVerbExceptPaneSplit() {
        let leaves = BattyCLI.configuration.subcommands.flatMap { leafPaths($0, prefix: []) }
        #expect(leaves.count > 20)
        for path in leaves where path != ["pane", "split"] {
            let message = helpMessage(path + ["-h"])
            #expect(message?.contains("USAGE: batty \(path.joined(separator: " "))") == true, "\(path)")
        }
    }

    @Test func paneSplitShortHStillMeansHorizontal() throws {
        #expect(try PaneSplitCommand.parse(["-v"]).direction == .vertical)
        #expect(try PaneSplitCommand.parse(["-h"]).direction == .horizontal)
        #expect(throws: (any Error).self) { try PaneSplitCommand.parse(["-v", "-h"]) }
        let parsed = try BattyCLI.parseAsRoot(["pane", "split", "-h"])
        #expect(parsed is PaneSplitCommand)
    }

    @Test func optionAfterHelpIsReportedAsUnknownOption() {
        #expect(HelpRouting.route(["pane", "--help", "--json"]) == .unknownOption("--json"))
        #expect(HelpRouting.route(["help", "pane", "--json"]) == .unknownOption("--json"))
        #expect(HelpRouting.unknownOptionMessage("--json").contains("unknown option '--json'"))
    }

    @Test func terminalShowIsUnavailableUntilItsFlagIsOn() {
        let unavailable = HelpRouting.Route.unavailable("batty: `terminal show` isn't available in this build")
        for arguments in [["terminal", "show", "t-1"], ["help", "terminal", "show"], ["terminal", "show", "--help"]] {
            #expect(HelpRouting.route(arguments) == unavailable, "\(arguments)")
            #expect(HelpRouting.route(arguments, flags: MCPToolGroupsTests.showOn) != unavailable, "\(arguments)")
        }
        // A folder of that name still opens.
        #expect(HelpRouting.route(["terminal"]) == .passThrough)
        #expect(HelpRouting.route(["new", "terminal", "show"]) == .passThrough)
        #expect(!BattyCLI.helpMessage().contains("other terminals on its server"))
    }

    @Test func unknownCommandExitCodeIs64() {
        #expect(ExitCode.validationFailure.rawValue == 64)
    }

    private func helpMessage(_ argv: [String]) -> String? {
        do {
            // For some argv AP returns its internal `HelpCommand` instead of
            // throwing; running it throws the same help request `main` prints.
            var command = try BattyCLI.parseAsRoot(argv)
            guard String(describing: type(of: command)) == "HelpCommand" else { return nil }
            try command.run()
            return nil
        } catch {
            guard BattyCLI.exitCode(for: error) == .success else { return nil }
            return BattyCLI.fullMessage(for: error)
        }
    }

    private func leafPaths(_ type: ParsableCommand.Type, prefix: [String]) -> [[String]] {
        let config = type.configuration
        let path = prefix + [config.commandName ?? String(describing: type)]
        if config.subcommands.isEmpty { return [path] }
        return config.subcommands.flatMap { leafPaths($0, prefix: path) }
    }
}
