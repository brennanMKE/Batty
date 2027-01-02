// PromptLedgerTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import Testing

nonisolated struct PromptLedgerTests {
    private func prompt(_ id: String, _ kind: PromptKind = .privacy) -> PermissionPrompt {
        PermissionPrompt(id: id, kind: kind, firstSeenAt: Date(timeIntervalSince1970: 1_800_000_000), origin: .notKnown)
    }

    private func snapshot(_ prompts: [PermissionPrompt], omitted: Int? = nil, watcher: PromptWatcherState = .running, complete: Bool? = nil) -> PromptsSnapshot {
        PromptsSnapshot(prompts: prompts, omitted: omitted, asOf: Date(timeIntervalSince1970: 1_800_000_010), watcher: watcher, complete: complete)
    }

    private func ledger(_ ids: String...) -> PromptLedger {
        var ledger = PromptLedger()
        #expect(ledger.take(snapshot(ids.map { prompt($0) })).new.map(\.id) == ids, "precondition")
        return ledger
    }

    @Test func newChangedAndGone() {
        var ledger = ledger("a", "b")
        let change = ledger.take(snapshot([prompt("b", .camera), prompt("c")]))
        #expect(change == .init(new: [prompt("c")], changed: [prompt("b", .camera)], gone: ["a"]))
        #expect(ledger.prompts == ["b": prompt("b", .camera), "c": prompt("c")])
    }

    @Test func anIncompleteListRemovesNothing() {
        var ledger = ledger("a")
        #expect(ledger.take(snapshot([], complete: false)).isEmpty)
        #expect(ledger.take(snapshot([prompt("a")])).isEmpty, "still known, so not new")
    }

    @Test func omittedPromptsRemoveNothing() {
        var ledger = ledger("a")
        #expect(ledger.take(snapshot([prompt("b")], omitted: 1)) == .init(new: [prompt("b")]))
        // Nor do more than a list may have, whether the server says so or not.
        let many = (0...PromptsService.maxPrompts).map { prompt("m\($0)") }
        let change = ledger.take(snapshot(many))
        #expect(change.gone.isEmpty && change.new.count == PromptsService.maxPrompts)
    }

    @Test func aStoppedWatcherRemovesNothingButAddsNew() {
        for watcher in [PromptWatcherState.off, .notInstalled, .failed, .unknown("later")] {
            var ledger = ledger("a")
            #expect(ledger.take(snapshot([], watcher: watcher)).isEmpty)
            #expect(ledger.take(snapshot([prompt("b")], watcher: watcher)) == .init(new: [prompt("b")]))
            #expect(Set(ledger.prompts.keys) == ["a", "b"])
        }
    }

    @Test func theSameListAgainSaysNothing() {
        var ledger = ledger("a", "b")
        var again = snapshot([prompt("a"), prompt("b")])
        again.asOf = .distantFuture
        #expect(ledger.take(again).isEmpty)
    }

    @Test func invalidAndRepeatedIDsAreSkipped() {
        var ledger = PromptLedger()
        let bad = ["", "a b", "a,b", "é", String(repeating: "a", count: 65)].map { prompt($0) }
        let change = ledger.take(snapshot(bad + [prompt("a", .camera), prompt("a", .contacts)]))
        #expect(change == .init(new: [prompt("a", .camera)]))
        #expect(ledger.prompts.count == 1)
    }

    @Test func aServerThatClearsNothingCannotFillTheMemory() {
        var ledger = PromptLedger()
        for round in 0..<20 {
            _ = ledger.take(snapshot((0..<32).map { prompt("r\(round)-\($0)") }, complete: false))
        }
        #expect(ledger.prompts.count == PromptLedger.limit)
        #expect(ledger.take(snapshot([prompt("r0-0")], complete: false)).isEmpty, "the first ones stay known")
    }

    @Test func onlyUnreadOnesComeBackAfterAPause() {
        var ledger = ledger("a", "b", "c")
        ledger.leave(unread: ["a", "c", "never known"])
        let change = ledger.take(snapshot([prompt("a", .camera), prompt("b")]))
        #expect(change == .init(returned: [prompt("a", .camera)], gone: ["c"]))
        #expect(ledger.take(snapshot([prompt("a", .camera), prompt("b")])).isEmpty, "only once")
    }
}
