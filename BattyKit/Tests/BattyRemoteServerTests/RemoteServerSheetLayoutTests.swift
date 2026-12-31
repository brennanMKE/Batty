// RemoteServerSheetLayoutTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import GatewayProtocol
import SwiftUI
import Testing

@MainActor
struct RemoteServerSheetLayoutTests {
    static let host = "brennan-mac-mini-m4.sawfish-byzantine.ts.net"
    static let error = "Can't reach \(host):7632. Check the address, and that Belfry is running there."
    static let width = RemoteServerSheetLayout<EmptyView, EmptyView>.width

    let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "Brennan's MacBook Air", defaults: TestDefaults().defaults)

    private func servers() -> RemoteServersModel {
        RemoteServersModel(calls: FakeGatewayCalls(), pairing: FakePairing(), variant: .beta, localHostName: "Brennan's MacBook Air", directory: directory)
    }

    private func pairing() -> RemoteServerPairingModel {
        RemoteServerPairingModel(calls: FakeGatewayCalls(), clock: TestClock())
    }

    private func size<V: View>(_ view: V, proposing proposal: CGFloat = 2000) -> CGSize {
        NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: proposal, height: 2000))
    }

    private func addSheet(error: String? = nil) -> RemoteServerAddSheet {
        RemoteServerAddSheet(servers: servers(), pairing: pairing(), error: error)
    }

    private func offer(alreadyPaired: Bool) -> GatewayPairingOffer {
        GatewayPairingOffer(handle: "h1", serverName: "Brennan's Mac mini M4 in the upstairs office", serverPin: "aa11",
                            expiresAt: Date(timeIntervalSince1970: 4_000_000_000), alreadyPaired: alreadyPaired, triesLeft: 3)
    }

    @Test func addFormStaysAtTheSheetWidthWithALongHostAndError() {
        #expect(abs(size(addSheet(error: Self.error)).width - Self.width) <= 1)
        #expect(abs(size(addSheet(error: Self.error), proposing: 1).width - Self.width) <= 1)
    }

    @Test func addFormErrorWrapsIntoHeightNotWidth() {
        let without = size(addSheet())
        let with = size(addSheet(error: Self.error))
        let captionLine = NSFont.preferredFont(forTextStyle: .caption1).boundingRectForFont.height
        #expect(abs(with.width - without.width) <= 1)
        #expect(with.height - without.height >= captionLine * 2 - 1)
    }

    @Test func addFormFieldsSitInsideTheSheetRightOfTheLongestLabel() throws {
        let host = NSHostingView(rootView: addSheet(error: Self.error))
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        var fields: [NSTextField] = []
        func collect(_ view: NSView) {
            if let field = view as? NSTextField, field.isEditable { fields.append(field) }
            view.subviews.forEach(collect)
        }
        collect(host)
        try #require(fields.count == 4)
        let label = NSHostingView(rootView: Text("This Mac's name").fixedSize()).fittingSize.width
        let frames = fields.map { $0.convert($0.bounds, to: host) }
        for frame in frames {
            #expect(frame.minX >= 0)
            #expect(frame.maxX <= host.bounds.width + 1)
        }
        let minX = try #require(frames.map(\.minX).min())
        #expect(minX >= label + 20)
    }

    @Test func pairingPINStepStaysAtTheSheetWidthWithTheAlreadyPairedCaption() {
        let model = pairing()
        let paired = size(RemoteServerPairingPINView(pairing: model, offer: offer(alreadyPaired: true)))
        let fresh = size(RemoteServerPairingPINView(pairing: model, offer: offer(alreadyPaired: false)))
        #expect(abs(paired.width - Self.width) <= 1)
        #expect(paired.height > fresh.height)
    }

    @Test func renameSheetStaysAtTheSheetWidthWithAnError() {
        let row = RemoteServersModel.Row(pin: "aa11", shortName: "gordon", hostLine: nil, lastConnectedAt: nil, advertisedName: "Gordon")
        let with = size(RemoteServerRenameSheet(servers: servers(), row: row, error: Self.error))
        let without = size(RemoteServerRenameSheet(servers: servers(), row: row))
        #expect(abs(with.width - Self.width) <= 1)
        #expect(with.height > without.height)
    }
}
