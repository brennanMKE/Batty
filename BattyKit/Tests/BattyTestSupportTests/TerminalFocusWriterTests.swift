// TerminalFocusWriterTests.swift

import Foundation
import Testing

/// Model-initiated terminal focus has one writer: `WindowRuntime`. A view
/// that called `focusWhenReady` or `releaseKeyboard` from `onAppear`/`onChange` would infer focus
/// intent from an observed flip in every mounted Session.
struct TerminalFocusWriterTests {

    private static func sourcesURL() -> URL {
        // #filePath: .../BattyKit/Tests/BattyTestSupportTests/TerminalFocusWriterTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // -> BattyTestSupportTests/
            .deletingLastPathComponent() // -> Tests/
            .deletingLastPathComponent() // -> BattyKit/
    }

    @Test(arguments: ["focusWhenReady(", "releaseKeyboard("])
    func onlyWindowRuntimeRequestsTerminalFocus(call: String) throws {
        let packageRoot = Self.sourcesURL()
        let root = packageRoot.appending(path: "Sources", directoryHint: .isDirectory)
        var callers: Set<String> = []
        var scanned = 0
        for url in try TestSources.sourceSwiftFiles(packageRoot: packageRoot) {
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains(call) {
                callers.insert(String(url.path.dropFirst(root.path.count + 1)))
            }
        }
        #expect(scanned > 0)
        #expect(callers == ["BattyKit/Commands/TerminalSurfaceFocuser.swift", "BattyKit/Runtime/WindowRuntime.swift"])
    }
}
