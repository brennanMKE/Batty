// RemoteReplayGhosttyParseTests.swift

import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import GhosttyTerminal
import Testing

/// What the real libghostty shows for a chunked kitty-graphics image that
/// reaches an in-memory surface in pieces: through the replay and the live
/// path, without its first chunk, or across a surface rebuild.
@MainActor
@Suite(.serialized)
struct RemoteReplayGhosttyParseTests {
    /// A chunked `f=32` image the way `kitten icat` and yoyo's logo send it:
    /// a header chunk, `m=1` continuations, a final `m=0` chunk whose
    /// payload ends in `/8=`, then a prompt.
    nonisolated static let chunks: [Data] = makeChunks(side: 20)

    /// About the size of yoyo's login logo: ~480 KB of base64 in ~690 chunks.
    nonisolated static let largeChunks: [Data] = makeChunks(side: 346)

    nonisolated static func makeChunks(side: Int) -> [Data] {
        let pixels = side * side
        var rgba = Data()
        for index in 0 ..< pixels - 1 {
            rgba.append(contentsOf: [0x40 + UInt8(index % 8), 0x10, 0x08, 0xFF])
        }
        rgba.append(contentsOf: [0xFF, 0xFF])
        let base64 = Array(rgba.base64EncodedString().utf8)
        let size = 700
        var out: [Data] = []
        var offset = 0
        while offset < base64.count {
            let end = min(offset + size, base64.count)
            let last = end == base64.count
            let control = offset == 0 ? "a=T,f=32,s=\(side),v=\(side),q=2,m=1" : (last ? "m=0" : "m=1")
            var chunk = Data("\u{1B}_G\(control);".utf8)
            chunk.append(contentsOf: base64[offset ..< end])
            chunk.append(contentsOf: [0x1B, 0x5C])
            out.append(chunk)
            offset = end
        }
        return out
    }

    nonisolated static let prompt = Data("\r\nprompt$ ".utf8)

    nonisolated static var image: Data { chunks.reduce(Data(), +) }

    /// A run of base64 long enough that only a printed payload makes it.
    static func showsBase64(_ text: String) -> Bool {
        text.range(of: "[A-Za-z0-9+/=]{40,}", options: .regularExpression) != nil
    }

    private final class Hosted {
        let window: NSWindow
        var view: AppTerminalView
        var state: TerminalViewState
        let session: InMemoryTerminalSession

        init(window: NSWindow, view: AppTerminalView, state: TerminalViewState, session: InMemoryTerminalSession) {
            self.window = window
            self.view = view
            self.state = state
            self.session = session
        }
    }

    private func makeView(session: InMemoryTerminalSession, in window: NSWindow) -> (AppTerminalView, TerminalViewState) {
        let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let state = TerminalViewState(controller: TerminalController())
        view.delegate = state
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
        view.controller = state.controller
        window.contentView?.addSubview(view)
        return (view, state)
    }

    private func host() async throws -> Hosted {
        let session = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = NSView(frame: window.contentLayoutRect)
        let (view, state) = makeView(session: session, in: window)
        await awaitTerminalStatePublish(maxTurns: 200) { state.surfaceSize != nil }
        try #require(state.surfaceSize != nil, "no surface in the unit host")
        return Hosted(window: window, view: view, state: state, session: session)
    }

    private func tearDown(_ hosted: Hosted) {
        hosted.view.controller = nil
        hosted.view.removeFromSuperview()
        hosted.window.contentView = nil
    }

    private func screen(_ hosted: Hosted) throws -> String {
        #expect(hosted.session.waitForPendingOutput())
        return try #require(hosted.session.readViewportText())
    }

    @Test func wholeImageThroughReplayDrawsNoText() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }
        hosted.session.receiveReplay(Self.image + Self.prompt)
        let text = try screen(hosted)
        #expect(text.contains("prompt$"))
        #expect(!Self.showsBase64(text), "\(text)")
    }

    @Test func wholeImageInSmallLiveWritesDrawsNoText() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }
        let bytes = Self.image + Self.prompt
        var offset = 0
        var size = 1
        while offset < bytes.count {
            let end = min(offset + size, bytes.count)
            hosted.session.receive(bytes.subdata(in: offset ..< end))
            offset = end
            size = size % 997 + 37
        }
        let text = try screen(hosted)
        #expect(text.contains("prompt$"))
        #expect(!Self.showsBase64(text), "\(text)")
    }

    @Test func largeImageThroughReplayDrawsNoText() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }
        hosted.session.receiveReplay(Self.largeChunks.reduce(Data(), +) + Self.prompt)
        let text = try screen(hosted)
        #expect(text.contains("prompt$"))
        #expect(!Self.showsBase64(text), "\(text)")
    }

    @Test func largeImageInPTYSizedLiveWritesDrawsNoText() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }
        let bytes = Self.largeChunks.reduce(Data(), +) + Self.prompt
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + 4095, bytes.count)
            hosted.session.receive(bytes.subdata(in: offset ..< end))
            offset = end
        }
        let text = try screen(hosted)
        #expect(text.contains("prompt$"))
        #expect(!Self.showsBase64(text), "\(text)")
    }

    @Test func apcSplitAcrossReplayAndLiveDoesNotPrint() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }
        let bytes = Self.image + Self.prompt
        let split = Self.chunks[0].count + Self.chunks[1].count + 300
        hosted.session.receiveReplay(bytes.prefix(split))
        hosted.session.receive(bytes.suffix(from: split))
        let text = try screen(hosted)
        #expect(text.contains("prompt$"))
        #expect(!Self.showsBase64(text), "\(text)")
    }

    @Test func orphanContinuationChunkIsDroppedSilently() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }
        hosted.session.receiveReplay(Self.chunks.dropFirst().reduce(Data(), +) + Self.prompt)
        let text = try screen(hosted)
        #expect(text.contains("prompt$"))
        #expect(!Self.showsBase64(text), "\(text)")
    }

    /// A fresh surface's parser starts in ground state; the session drops
    /// the rest of a payload the old surface stopped in, so it doesn't print.
    @Test func surfaceReplacedMidApcDoesNotPrintTheTail() async throws {
        let hosted = try await host()
        defer { tearDown(hosted) }
        let bytes = Self.image + Self.prompt
        let split = Self.chunks[0].count + 300
        hosted.session.receiveReplay(bytes.prefix(split))
        #expect(hosted.session.waitForPendingOutput())
        hosted.view.controller = nil
        hosted.view.removeFromSuperview()
        let (view, state) = makeView(session: hosted.session, in: hosted.window)
        hosted.view = view
        hosted.state = state
        await awaitTerminalStatePublish(maxTurns: 200) { state.surfaceSize != nil }
        hosted.session.receive(bytes.suffix(from: split))
        let text = try screen(hosted)
        #expect(text.contains("prompt$"))
        #expect(!Self.showsBase64(text), "\(text)")
    }
}
