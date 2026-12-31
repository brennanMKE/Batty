// RunningProcessPickerRequestTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattySystemSupport

/// Guards the shape that makes #0626 impossible: one `RunningProcessPickerRequest`
/// per open, carrying that open's list, presented through `.popover(item:)`.
/// It does not exercise SwiftUI's first-presentation behaviour itself, which
/// needs a real popover; a `.popover` in a unit test puts `_NSPopoverWindow`
/// on the host's screen (#0762), so that is covered only by the VM UI test
/// `ProcessStatusPickerTests.testFirstOpenListsRunningProcesses`.
@MainActor
struct RunningProcessPickerRequestTests {
    private func fixtures(_ pids: [pid_t]) -> [ProcessInspector.RunningProcess] {
        pids.map { ProcessInspector.RunningProcess(id: $0, name: "fixture-\($0)", startSeconds: UInt64($0), startMicroseconds: 0) }
    }

    @Test func anOpenCarriesExactlyTheListItsSourceReturned() {
        let listed = fixtures([3003, 1001, 2002])
        var calls = 0
        let request = RunningProcessPickerRequest.open(listing: {
            calls += 1
            return listed
        })
        #expect(calls == 1)
        #expect(request.processes.map(\.id) == listed.sorted(by: ProcessInspector.RunningProcess.listOrder).map(\.id))
    }

    @Test func eachOpenIsANewRequestWithItsOwnList() {
        let firstList = fixtures([10, 11, 12])
        let secondList = fixtures([20, 21, 22, 23, 24])
        let first = RunningProcessPickerRequest.open(listing: { firstList })
        let second = RunningProcessPickerRequest.open(listing: { secondList })
        #expect(first.id != second.id, "a reopen must be a new identity (#0626)")
        #expect(Set(first.processes.map(\.id)) == Set(firstList.map(\.id)))
        #expect(Set(second.processes.map(\.id)) == Set(secondList.map(\.id)))
    }

    @Test func processStatusPanePresentsThePickerOnlyThroughItsRequest() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/BattyKit/Views/ProcessStatusPaneView.swift")
        let lines = try String(contentsOf: url, encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        let code = lines.joined(separator: "\n")

        #expect(code.components(separatedBy: ".popover(item: $pickerRequest)").count - 1 == 1,
                "the picker must be presented exactly once through .popover(item: $pickerRequest) (#0626)")
        #expect(!code.contains(".popover(isPresented:"),
                "an isPresented popover reads a separate list at its previous value on first open (#0626)")
        #expect(!lines.contains { $0.contains("@State") && $0.contains("RunningProcess]") },
                "a separate @State list cache beside the request reintroduces #0626")
        #expect(!code.contains("allSameUserProcesses("),
                "the list must be fetched only inside RunningProcessPickerRequest.open (#0626)")
        #expect(code.contains("pickerRequest = .open("),
                "the open action must build its request through RunningProcessPickerRequest.open (#0626)")
    }

    @Test func processStatusPaneFetchesThePickerListThroughItsContent() throws {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/BattyKit/Views")
        func code(_ file: String) throws -> String {
            try String(contentsOf: views.appending(path: file), encoding: .utf8)
                .components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
        }
        #expect(try code("ProcessStatusPaneView.swift").contains("await content.runningProcesses()"),
                "the picker's list must be read through the pane's source (#0892)")
        #expect(try !code("RunningProcessPickerView.swift").contains("allSameUserProcesses("),
                "the request must not fall back to reading this Mac directly (#0892)")
    }
}
