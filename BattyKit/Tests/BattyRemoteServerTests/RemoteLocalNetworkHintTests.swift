// RemoteLocalNetworkHintTests.swift

@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import GatewayProtocol
import Testing

nonisolated struct RemoteLocalNetworkHintTests {
    static let reason = "Its address, brennan-mac-mini-m4.local, works only on the same local network."
    static let suggestion = "If both Macs use Tailscale, pair again using its Tailscale name in Settings \u{203A} Remote Terminals."

    @Test func allLocalHostsGiveAHintNamingTheFirst() {
        let hint = RemoteLocalNetworkHint.make(hosts: ["brennan-mac-mini-m4.local", "cameron.local."], tailscaleInstalled: false)
        #expect(hint == RemoteLocalNetworkHint(host: "brennan-mac-mini-m4.local", suggestsTailscale: false))
    }

    @Test func caseAndATrailingDotAreIgnored() {
        #expect(RemoteLocalNetworkHint.make(hosts: ["Cameron.LOCAL."], tailscaleInstalled: false)?.host == "Cameron.LOCAL")
    }

    @Test func aMixedSetGivesNoHint() {
        #expect(RemoteLocalNetworkHint.make(hosts: ["cameron.local", "cameron.tail1234.ts.net"], tailscaleInstalled: true) == nil)
        #expect(RemoteLocalNetworkHint.make(hosts: ["cameron.local", "10.0.1.5"], tailscaleInstalled: true) == nil)
    }

    @Test func noLocalHostGivesNoHint() {
        for hosts in [["10.0.1.5"], ["localhost"], ["mylocal"], []] {
            #expect(RemoteLocalNetworkHint.make(hosts: hosts, tailscaleInstalled: true) == nil)
        }
    }

    @Test func suggestsTailscaleOnlyWhenInstalled() {
        let with = RemoteLocalNetworkHint.make(hosts: ["brennan-mac-mini-m4.local"], tailscaleInstalled: true)
        #expect(with?.text == "\(Self.reason) \(Self.suggestion)")
        let without = RemoteLocalNetworkHint.make(hosts: ["brennan-mac-mini-m4.local"], tailscaleInstalled: false)
        #expect(without?.text == Self.reason)
    }

    @Test @MainActor func forServerDoesNotCheckTailscaleWithoutALocalOnlyServer() {
        let defaults = TestDefaults()
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x",
                                              defaults: defaults.defaults)
        directory.replace(with: [RemoteServersModelTests.gordon])
        var checks = 0
        let hint = RemoteLocalNetworkHint.forServer(pin: "aa11", directory: directory, tailscaleInstalled: { checks += 1; return true })
        #expect(hint == nil)
        #expect(checks == 0)
    }
}
