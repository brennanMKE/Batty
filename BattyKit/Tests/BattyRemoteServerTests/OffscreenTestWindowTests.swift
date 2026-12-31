// OffscreenTestWindowTests.swift

@testable import BattyKitTestSupport
import AppKit
import Testing

@MainActor
struct OffscreenTestWindowTests {
    @Test func beginSheetIsInterceptedAndEndSheetRunsTheHandler() {
        let window = OffscreenTestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        let sheet = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 100, height: 50),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        sheet.isReleasedWhenClosed = false
        var responses: [NSApplication.ModalResponse] = []

        window.beginSheet(sheet) { responses.append($0) }
        #expect(window.interceptedSheets.count == 1)
        #expect(window.attachedSheet == nil)
        #expect(!sheet.isVisible)

        window.endSheet(sheet, returnCode: .OK)
        #expect(window.interceptedSheets.isEmpty)
        #expect(responses == [.OK])
    }
}
