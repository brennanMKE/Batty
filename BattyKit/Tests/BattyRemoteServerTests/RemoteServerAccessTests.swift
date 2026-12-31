// RemoteServerAccessTests.swift

@testable import BattyKit
import BelfryIdentity
import BelfryProtocol
import Foundation
import Testing

nonisolated struct RemoteServerAccessTests {
    static let me = "cc33"
    static let server = ServerInfo(name: "gordon", serverVersion: "1", keyHash: "aa11")
    static let boundServer = ServerInfo(name: "gordon", serverVersion: "1", keyHash: "aa11",
                                        account: AccountRequirements(issuer: "https://id", audience: "belfry", recentSignInSeconds: 600))

    private func access(_ names: [String], server: ServerInfo = server) -> RemoteServerAccess {
        RemoteServerAccess(server: server, device: DeviceInfo(deviceName: "Batty", keyHash: Self.me, permissions: names), clientName: "batty")
    }

    private func terminal(_ creator: TerminalCreator?, client: String? = nil) -> TerminalInfo {
        TerminalInfo(id: "t", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, creator: creator, client: client)
    }

    @Test func controlNeedsOwnClient() {
        let a = access(["controlOwn", "observeOthers"])
        let agora = terminal(.device(name: "Batty", keyHash: Self.me), client: "agora")
        #expect(!a.offers(.control, on: agora))
        #expect(a.offers(.observe, on: agora))
        #expect(a.offers(.end, on: agora))
        #expect(a.offers(.forget, on: agora))
        #expect(a.offers(.control, on: terminal(.device(name: "Batty", keyHash: Self.me), client: "batty")))
        #expect(!a.offers(.control, on: terminal(.device(name: "Other", keyHash: "dd44"), client: "batty")))
    }

    @Test func controlOffersOwnNilClient() {
        #expect(access(["controlOwn"]).offers(.control, on: terminal(.device(name: "Batty", keyHash: Self.me), client: nil)))
    }

    @Test func permissionNamesMapToOfferedActions() {
        #expect(access([]).offeredActions == [.observe])
        #expect(access([]).settingsLines == ["Observe only"])
        #expect(access(["controlOwn"]).offeredActions == [.observe, .create, .control, .end, .forget])
        #expect(access(["controlOwn"]).settingsLines == ["Can create terminals"])
        #expect(access(["observeOthers"]).offeredActions == [.observe])
        #expect(access(["observeOthers"]).settingsLines == ["Can observe other Macs' terminals"])
        let all = access(["controlOwn", "observeOthers", "observeLocal", "mcp"])
        #expect(all.offeredActions == Set(RemoteTerminalAction.allCases))
        #expect(all.settingsLines == ["Can create terminals", "Can observe other Macs' terminals", "Can observe terminals opened on the server"])
    }

    @Test func unknownPermissionNamesAreIgnored() {
        #expect(RemoteDevicePermissions(names: ["controlOwn", "teleport"]) == RemoteDevicePermissions(names: ["controlOwn"]))
        #expect(access(["controlOwn", "teleport"]) == access(["controlOwn"]))
    }

    @Test func permissionNamesMatchBelfry() {
        #expect(RemoteDevicePermissions.named.map(\.name) == DevicePermissions.named.map(\.name))
        for (ours, theirs) in zip(RemoteDevicePermissions.named, DevicePermissions.named) {
            #expect(ours.permission.rawValue == theirs.permission.rawValue, "\(ours.name)")
        }
    }

    @Test func logsNeedsControlOwnAndTheLogsBit() {
        #expect(RemoteDevicePermissions(names: ["logs"]) == .logs)
        #expect(RemoteDevicePermissions.logs.names == ["logs"])
        #expect(access(["controlOwn", "logs"]).readsLogs)
        #expect(!access(["controlOwn"]).readsLogs)
        #expect(!access(["logs"]).readsLogs)
        #expect(!RemoteServerAccess(server: Self.server, device: nil).readsLogs)
        #expect(access(["controlOwn", "logs"]).settingsLines == ["Can create terminals"])
        #expect(access(["controlOwn", "logs"]).offeredActions == access(["controlOwn"]).offeredActions)
    }

    /// Read, not used yet: what this Mac offers stays as it was before Batty knew the name.
    @Test func controlOthersIsReadAndOffersNothingMore() {
        #expect(RemoteDevicePermissions(names: ["controlOthers"]) == .controlOthers)
        #expect(access(["controlOthers"]).offeredActions == access([]).offeredActions)
        let (with, without) = (access(["controlOwn", "controlOthers"]), access(["controlOwn"]))
        #expect(with.settingsLines == without.settingsLines)
        let other = terminal(.device(name: "Other", keyHash: "dd44"))
        for action in RemoteTerminalAction.allCases { #expect(with.offers(action, on: other) == without.offers(action, on: other)) }
    }

    @Test func perTerminalActionsFollowBelfrysTable() {
        let own = terminal(.device(name: "Batty", keyHash: Self.me))
        let other = terminal(.device(name: "Other", keyHash: "dd44"))
        let local = terminal(.local(client: "kolo"))
        let unknown = terminal(nil)
        let rest: [RemoteTerminalAction] = [.control, .end, .forget]
        for names in [[], ["controlOwn"], ["observeOthers"], ["observeLocal"], ["controlOwn", "observeOthers", "observeLocal"]] {
            let a = access(names)
            let control = names.contains("controlOwn")
            for t in [own, other, local, unknown] { #expect(!a.offers(.create, on: t)) }
            #expect(a.offers(.observe, on: own))
            for action in rest { #expect(a.offers(action, on: own) == control, "\(names) \(action)") }
            #expect(a.offers(.observe, on: other) == names.contains("observeOthers"))
            #expect(a.offers(.observe, on: local) == names.contains("observeLocal"))
            #expect(a.offers(.observe, on: unknown) == names.contains("observeLocal"))
            for action in rest {
                #expect(!a.offers(action, on: other))
                #expect(!a.offers(action, on: local))
                #expect(!a.offers(action, on: unknown))
            }
        }
    }

    @Test func boundServerRequiresSignIn() {
        let bound = access(["controlOwn"], server: Self.boundServer)
        #expect(bound.signInRequired)
        #expect(bound.settingsLines.last == "Sign-in required")
        let open = access(["controlOwn"])
        #expect(!open.signInRequired)
        #expect(!open.settingsLines.contains("Sign-in required"))
    }

    @Test func noDeviceInfoOffersNothing() {
        let a = RemoteServerAccess(server: Self.boundServer, device: nil)
        #expect(a.offeredActions.isEmpty)
        #expect(!a.offers(.observe, on: terminal(nil)))
        #expect(a.signInRequired)
    }
}
