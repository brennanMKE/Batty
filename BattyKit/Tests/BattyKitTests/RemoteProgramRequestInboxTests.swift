// RemoteProgramRequestInboxTests.swift

import BattyChannelCore
@testable import BattyKit
import Foundation
import Testing

nonisolated struct RemoteProgramRequestInboxTests {
    /// `#expect` can't call a mutating method on a property.
    private final class Box {
        private var inbox = RemoteProgramRequestInbox()
        func add(id: String, body: String, requester: String?, uptime: Duration) -> Bool { inbox.add(id: id, body: body, requester: requester, uptime: uptime) }
        func proceed(id: String) -> (key: UUID, body: String, requester: String?)? { inbox.proceed(id: id) }
        func claim(_ key: UUID) -> Bool { inbox.claim(key) }
        func cancel(id: String) -> UUID? { inbox.cancel(id: id) }
        func answer(_ key: UUID) -> String? { inbox.answer(key) }
        func loseControl() -> Bool { inbox.loseControl() }
        func endStream() -> Bool { inbox.endStream() }
    }

    private let inbox = Box()

    private func add(_ id: String, body: String = "{}", at seconds: Int = 0) -> Bool {
        inbox.add(id: id, body: body, requester: "claude", uptime: .seconds(seconds))
    }

    /// Received, told to proceed and claimed.
    private func claimed(_ id: String) throws -> UUID {
        #expect(add(id))
        let key = try #require(inbox.proceed(id: id)).key
        #expect(inbox.claim(key))
        return key
    }

    @Test func nothingIsReadyBeforeProceed() throws {
        #expect(add("a", body: "first"))
        #expect(inbox.cancel(id: "other") == nil)
        #expect(!inbox.claim(UUID()))
        let ready = try #require(inbox.proceed(id: "a"))
        #expect(ready.body == "first")
        #expect(ready.requester == "claude")
        #expect(inbox.answer(ready.key) == nil)
        #expect(inbox.claim(ready.key))
    }

    @Test func proceedCountsOnce() {
        #expect(add("a"))
        #expect(inbox.proceed(id: "a") != nil)
        #expect(inbox.proceed(id: "a") == nil)
        #expect(inbox.proceed(id: "unknown") == nil)
    }

    @Test func aCancelBeforeProceedWins() {
        #expect(add("a"))
        #expect(inbox.cancel(id: "a") == nil)
        #expect(inbox.proceed(id: "a") == nil)
    }

    @Test func aCancelBeforeTheClaimWins() throws {
        #expect(add("a"))
        let key = try #require(inbox.proceed(id: "a")).key
        #expect(inbox.cancel(id: "a") == nil)
        #expect(!inbox.claim(key))
    }

    @Test func proceedAfterCancelDoesNothing() throws {
        let key = try claimed("a")
        #expect(inbox.cancel(id: "a") == key)
        #expect(inbox.cancel(id: "a") == nil)
        #expect(inbox.proceed(id: "a") == nil)
        #expect(!inbox.claim(key))
        #expect(inbox.answer(key) == nil)
    }

    @Test func claimedOnce() throws {
        let key = try claimed("a")
        #expect(!inbox.claim(key))
    }

    @Test func anAnswerIsSentOnce() throws {
        let key = try claimed("a")
        #expect(inbox.answer(key) == "a")
        #expect(inbox.answer(key) == nil)
        #expect(inbox.cancel(id: "a") == nil)
    }

    @Test func aReusedIDIsIgnored() throws {
        let key = try claimed("a")
        #expect(!add("a"))
        #expect(inbox.answer(key) == "a")
        #expect(!add("a"))
        #expect(inbox.endStream())
        #expect(add("a"))
    }

    @Test func moreThanFiveAreIgnored() throws {
        for id in ["a", "b", "c", "d"] { #expect(add(id)) }
        let key = try claimed("e")
        #expect(!add("f"))
        #expect(inbox.answer(key) == "e")
        #expect(add("f"))
    }

    @Test func anOversizedBodyIsIgnored() {
        #expect(!add("a", body: String(repeating: "x", count: ChannelLimits.maxBytes + 1)))
        #expect(!add("b", body: String(repeating: "é", count: ChannelLimits.maxBytes / 2 + 1)))
        #expect(add("c", body: String(repeating: "x", count: ChannelLimits.maxBytes)))
        #expect(!add(""))
        #expect(!add(String(repeating: "i", count: RemoteProgramRequestInbox.maxIDBytes + 1)))
    }

    @Test func theRateLimitOutlivesTheStream() {
        for index in 0..<RemoteProgramRequestInbox.rateLimit {
            #expect(add("\(index)", at: 1))
            #expect(inbox.cancel(id: "\(index)") == nil)
        }
        #expect(!add("next", at: 60))
        #expect(!inbox.endStream())
        #expect(!add("next", at: 60))
        #expect(add("next", at: 61))
    }

    @Test func mainHearsOfALostStreamOnlyIfItGotSomething() throws {
        #expect(add("a"))
        _ = inbox.proceed(id: "a")
        #expect(!inbox.endStream())
        // Answered `waiting`: the question is still open there.
        let key = try claimed("b")
        #expect(inbox.answer(key) == "b")
        #expect(inbox.loseControl())
        #expect(!inbox.endStream())
    }

    @Test func aDemotionKeepsTheEndedIDs() {
        #expect(add("a"))
        #expect(!inbox.loseControl())
        #expect(inbox.proceed(id: "a") == nil)
        #expect(!add("a"))
    }
}
