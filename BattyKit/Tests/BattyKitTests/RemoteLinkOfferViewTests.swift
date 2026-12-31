// RemoteLinkOfferViewTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Sends key equivalents straight to the hosted view, in a window that is
/// never ordered in or made key. Covers keyboard shortcuts only: what a
/// focused button does with Space or Return needs a key window.
@MainActor
struct RemoteLinkOfferViewTests {
    @Test func returnDoesNotOpenTheLink() throws {
        let harness = try Harness()
        try harness.press("\r", keyCode: 36)
        #expect(!harness.answers.contains(true))
    }

    @Test func escapeDeclines() throws {
        let harness = try Harness()
        try harness.press("\u{1b}", keyCode: 53)
        #expect(harness.answers == [false])
    }

    @MainActor
    private final class Harness {
        private(set) var answers: [Bool] = []
        private let window: OffscreenTestWindow

        init() throws {
            window = OffscreenTestWindow(
                contentRect: CGRect(x: 0, y: 0, width: 340, height: 200),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let url = try #require(URL(string: "https://example.com/"))
            let host = NSHostingView(rootView: RemoteLinkOfferView(
                offer: RemoteLinkOffer(id: "request", url: url, serverName: "photon"),
                paneID: UUID(),
                onResolve: { [weak self] in self?.answers.append($0) }
            ))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
        }

        func press(_ characters: String, keyCode: UInt16) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            ))
            _ = window.contentView?.performKeyEquivalent(with: event)
        }
    }
}
