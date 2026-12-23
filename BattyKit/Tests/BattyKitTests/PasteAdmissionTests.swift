// PasteAdmissionTests.swift

import AppKit
@testable import BattyKit
import Foundation
import Testing

@MainActor
struct PasteAdmissionTests {
    private let tooLarge = String(repeating: "a", count: PasteAdmission.limit + 1)

    /// The refusals posted for `tabID` while `body` runs.
    private func refusals(for tabID: UUID, during body: () -> Void) -> [PasteRefusal] {
        let recorder = RefusalRecorder(tabID: tabID)
        body()
        return recorder.refusals
    }

    @Test func refusesOverTheLimit() {
        let tabID = UUID()
        #expect(PasteAdmission.refusal(of: String(tooLarge.dropLast()), tabID: tabID, keepsAllInput: true) == nil)
        let refusal = PasteAdmission.refusal(of: tooLarge, tabID: tabID, keepsAllInput: true)
        #expect(refusal?.reason == .tooLarge(bytes: PasteAdmission.limit + 1, limit: PasteAdmission.limit))
        #expect(refusal?.message == "It is 17 MB. Batty can paste up to 16 MB at once. Nothing was pasted.")
        // UTF-8 bytes count, not characters.
        #expect(PasteAdmission.refusal(of: String(repeating: "é", count: PasteAdmission.limit / 2 + 1), tabID: tabID, keepsAllInput: true) != nil)
    }

    @Test func usesTheSmallerLimitForAnOlderHelper() {
        let transport = FakeTransport(keepsRunningAfterQuit: true, keepsAllInput: false)
        let tab = TabRuntime(hostBridgeFactory: HostBridgeFactory { tabID, inputs in
            HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs, transport: transport)
        })
        let text = String(repeating: "a", count: PasteAdmission.olderHelperLimit)
        let posted = refusals(for: tab.id) {
            #expect(PasteAdmission.admits(text, to: tab))
            #expect(!PasteAdmission.admits(text + "a", to: tab))
        }
        #expect(posted.map(\.message) == ["It is 961 KB. Batty can paste up to 960 KB at once. Nothing was pasted."])
    }

    @Test func aRefusedPasteSendsNothing() throws {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let store = AppStateStore(preferences: testDefaults.defaults)
        let tab = try #require(store.focusedTerminalTab)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString(tooLarge, forType: .string)
        let savedPasteboard = PasteDispatcher.pasteboard
        let savedSend = PasteDispatcher.sendText
        defer {
            PasteDispatcher.pasteboard = savedPasteboard
            PasteDispatcher.sendText = savedSend
        }
        PasteDispatcher.pasteboard = pasteboard
        var sent = 0
        PasteDispatcher.sendText = { _, _ in sent += 1 }
        let posted = refusals(for: tab.id) { PasteDispatcher.handlePasteRequest(store: store) }
        #expect(posted.count == 1)
        #expect(sent == 0)
    }

    @Test func aConfirmedPasteIsCheckedToo() throws {
        let store = AppStateStore()
        let tab = try #require(AppStateStore.focusedTerminalTab(in: store.windows[0]))
        let savedSend = PasteDispatcher.sendText
        defer { PasteDispatcher.sendText = savedSend }
        var sent: [String] = []
        PasteDispatcher.sendText = { _, text in sent.append(text) }
        let posted = refusals(for: tab.id) {
            PasteDispatcher.confirm(PendingPaste(text: tooLarge), in: store.windows[0], store: store)
            PasteDispatcher.confirm(PendingPaste(text: "a\nb"), in: store.windows[0], store: store)
        }
        #expect(posted.count == 1)
        #expect(sent == ["a\nb"])
    }
}

nonisolated final class RefusalRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [PasteRefusal] = []
    private var observer: (any NSObjectProtocol)?

    init(tabID: UUID) {
        observer = NotificationCenter.default.addObserver(forName: .battyPasteRefused, object: nil, queue: nil) { [weak self] note in
            guard let self, let refusal = note.userInfo?["refusal"] as? PasteRefusal, refusal.tabID == tabID else { return }
            lock.withLock { self.recorded.append(refusal) }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    var refusals: [PasteRefusal] { lock.withLock { recorded } }
}
