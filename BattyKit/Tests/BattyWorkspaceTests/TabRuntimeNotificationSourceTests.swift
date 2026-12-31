// TabRuntimeNotificationSourceTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattyKitTestSupport
import Foundation
import Testing

/// Each notification has one source: the bridge that a Tab's output passes, or
/// the surface of a Tab without one (#1174).
@MainActor
struct TabRuntimeNotificationSourceTests {
    private func messages(_ tab: TabRuntime, _ body: () -> Void) -> [String?] {
        var heard: [String?] = []
        tab.setBellIntake { _, event in
            if case .desktopNotification(let message, _) = event { heard.append(message) } else { heard.append("bell") }
        }
        body()
        return heard
    }

    private func bridgedTab() -> TabRuntime {
        TabRuntime(hostBridgeFactory: HostBridgeFactory { id, inputs in HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: FakeTransport()) })
    }

    private func remoteTab() -> TabRuntime {
        TabRuntime(remote: RemoteTabSpec(server: RemoteServerRef(pin: "aa11bb22cc33dd44", name: "gordon"), request: .attach(terminalID: "t1", role: .observer), channel: FakeRemoteChannel(), clock: TestClock()))
    }

    @Test func theSurfacesNotificationIsIgnoredForABridgedTab() {
        for tab in [bridgedTab(), remoteTab()] {
            #expect(tab.notificationsComeFromBytes)
            let heard = messages(tab) {
                tab.terminalDelegate.terminalDidRequestDesktopNotification(title: "", body: "Done")
                tab.terminalDelegate.terminalDidRingBell()
            }
            #expect(heard == ["bell"])
        }
    }

    @Test func aTabRunByLibghosttyKeepsItsSurface() {
        let tab = TabRuntime(hostBridgeFactory: .disabled)
        #expect(!tab.notificationsComeFromBytes)
        #expect(messages(tab) { tab.terminalDelegate.terminalDidRequestDesktopNotification(title: "", body: "Done") } == ["Done"])
    }

    /// The form that an older Batty's `--command` still sends. The bridge leaves it out.
    @Test func anOldExitReportStillEndsItsRun() throws {
        let tab = TabRuntime(command: "true", hostBridgeFactory: HostBridgeFactory { id, inputs in HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: FakeTransport()) })
        let token = try #require(tab.commandExitReport?.token)
        let heard = messages(tab) {
            tab.terminalDelegate.terminalDidRequestDesktopNotification(title: "\(CommandExitNotice.reportPrefix)\(token.uuidString)", body: "3")
        }
        #expect(heard.isEmpty)
        guard case .exited(let code, _, _) = tab.commandRun.phase else {
            Issue.record("the report didn't end the run")
            return
        }
        #expect(code == 3)
    }
}
