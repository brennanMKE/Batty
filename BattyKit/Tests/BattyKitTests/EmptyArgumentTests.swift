// EmptyArgumentTests.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation
import Testing
@testable import batty

nonisolated struct EmptyArgumentTests {
    struct Case: CustomTestStringConvertible, Sendable {
        /// `nil` marks where the empty value goes.
        let line: [String?]
        let names: String
        var testDescription: String { line.map { $0 ?? "<empty>" }.joined(separator: " ") }

        init(_ names: String, _ line: [String?]) {
            self.names = names
            self.line = line
        }

        func arguments(_ value: String) -> [String] { line.map { $0 ?? value } }
    }

    static let cases: [Case] = [
        Case("the folder for the new Session", ["new", nil]),
        Case("the folder for the new Session", [nil]),
        Case("--cwd", ["tab", "new", "--cwd", nil]),
        Case("--command", ["tab", "new", "--command", nil]),
        Case("--command", ["tab", "new", "--wait", "--command", nil]),
        Case("--cwd", ["pane", "split", "--cwd", nil]),
        Case("--command", ["pane", "split", "--command", nil]),
        Case("--command", ["pane", "split", "--wait", "--command", nil]),
        Case("--path", ["pane", "split", "--view", "git-status", "--path", nil]),
        Case("--cwd", ["server", "start", "--port", "8083", "--cwd", nil, "--", "make"]),
        Case("the command after --", ["server", "start", "--port", "8083", "--", nil]),
        Case("the command after --", ["server", "start", "--port", "8083", "--", nil, nil]),
        Case("the folder to serve", ["server", "serve", nil]),
        Case("--path", ["project", "create", "--name", "A", "--path", nil]),
        Case("--layout", ["project", "create", "--name", "A", "--path", "/a", "--layout", nil]),
        Case("--background-file", ["project", "create", "--name", "A", "--path", "/a", "--background-file", nil]),
        Case("--path", ["project", "edit", "A", "--path", nil]),
        Case("--layout", ["project", "edit", "A", "--layout", nil]),
        Case("--background-file", ["project", "edit", "A", "--background-file", nil]),
        Case("--background-file", ["background", "apply", "--background-file", nil]),
        Case("--project", ["agent", "install", "--project", nil]),
        Case("--cwd", ["remote", "open", "--cwd", nil]),
        Case("the command after --", ["remote", "open", "--", nil]),
    ]

    private func refusal(_ arguments: [String]) -> (exitCode: ExitCode, message: String)? {
        do {
            _ = try BattyCLI.parseAsRoot(arguments)
            return nil
        } catch {
            return (BattyCLI.exitCode(for: error), BattyCLI.message(for: error))
        }
    }

    @Test(arguments: cases)
    func everyPathAndCommandOptionRefusesAnEmptyValue(_ item: Case) throws {
        let refused = try #require(refusal(item.arguments("")))
        #expect(refused.exitCode == .validationFailure)
        #expect(refused.message.hasPrefix("\(item.names) is empty"), "\(refused.message)")
    }

    @Test(arguments: cases)
    func blankCountsAsEmpty(_ item: Case) throws {
        let refused = try #require(refusal(item.arguments(" \t")))
        #expect(refused.exitCode == .validationFailure)
        #expect(refused.message.hasPrefix("\(item.names) is empty"), "\(refused.message)")
    }

    @Test(arguments: [
        ["new"], [], ["."], ["tab", "new"], ["pane", "split"], ["pane", "split", "--view", "git-status"],
        ["server", "start", "--port", "8083", "--", "make"], ["server", "serve"],
        ["project", "create", "--name", "A", "--path", "/a"], ["project", "edit", "A", "--name", "B"],
        ["background", "apply", "--none"], ["agent", "install"], ["remote", "open"],
    ])
    func leavingAnOptionOutStillWorks(arguments: [String]) {
        #expect(refusal(arguments) == nil)
    }
}
