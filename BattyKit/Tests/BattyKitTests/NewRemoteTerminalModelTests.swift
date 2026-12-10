// NewRemoteTerminalModelTests.swift

@testable import BattyKit
import Foundation
import Testing

@MainActor
struct NewRemoteTerminalModelTests {
    private let testDefaults = TestDefaults()
    private var defaults: UserDefaults { testDefaults.defaults }
    static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    static let joe = RemoteServerRef(pin: "bb22", name: "joe")

    private func model(preselected: String? = nil, focused: String? = nil) -> NewRemoteTerminalModel {
        NewRemoteTerminalModel(servers: [Self.gordon, Self.joe], preselectedPin: preselected, focusedTabPin: focused, defaults: defaults)
    }

    @Test func preselectsTheFocusedRemoteTabsServer() {
        defaults.set("aa11", forKey: NewRemoteTerminalModel.lastServerPinKey)
        #expect(model(focused: "bb22").selectedPin == "bb22")
    }

    @Test func preselectsTheLastUsedServer() {
        defaults.set("bb22", forKey: NewRemoteTerminalModel.lastServerPinKey)
        #expect(model().selectedPin == "bb22")
    }

    @Test func preselectsDefaultOverLastUsed() {
        defaults.set("aa11", forKey: NewRemoteTerminalModel.lastServerPinKey)
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: defaults)
        #expect(model().selectedPin == "bb22")
    }

    @Test func focusedTabServerBeatsDefault() {
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: defaults)
        #expect(model(focused: "aa11").selectedPin == "aa11")
    }

    @Test func preselectedServerBeatsDefault() {
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: defaults)
        #expect(model(preselected: "aa11").selectedPin == "aa11")
    }

    @Test func fallsBackToTheFirstServer() {
        defaults.set("gone", forKey: NewRemoteTerminalModel.lastServerPinKey)
        #expect(model(focused: "unknown").selectedPin == "aa11")
    }

    @Test func prefilledFolderSeedsTheField() {
        let model = NewRemoteTerminalModel(servers: [Self.gordon], preselectedPin: nil, focusedTabPin: nil, folder: "~/x", defaults: defaults)
        #expect(model.folder == "~/x")
        #expect(model.request()?.1 == .create(workingDirectory: "~/x", command: nil, labels: [:]))
    }

    @Test func emptyFolderMeansHome() {
        let model = model()
        model.folder = "   "
        #expect(model.request()?.1 == .create(workingDirectory: nil, command: nil, labels: [:]))
    }

    @Test func folderIsTrimmedAndNotExpanded() {
        let model = model()
        model.folder = "  ~/src \n"
        #expect(model.request()?.1 == .create(workingDirectory: "~/src", command: nil, labels: [:]))
    }

    @Test func requestIsCreateWithNoCommandAndNoLabels() {
        let model = model(preselected: "bb22")
        model.folder = "/tmp"
        let request = model.request()
        #expect(request?.0 == Self.joe)
        #expect(request?.1 == .create(workingDirectory: "/tmp", command: nil, labels: [:]))
    }

    @Test func openRecordsTheLastUsedServer() {
        let model = model(preselected: "bb22")
        let paneID = UUID()
        var seenPane: UUID?
        let opened = model.open(using: { _, _, pane in seenPane = pane; return TabRuntime() }, paneID: paneID)
        #expect(opened)
        #expect(seenPane == paneID)
        #expect(defaults.string(forKey: NewRemoteTerminalModel.lastServerPinKey) == "bb22")
    }

    @Test func openRecordsTheFolderForTheServer() {
        let model = model(preselected: "bb22")
        model.folder = " ~/src "
        #expect(model.open(using: { _, _, _ in TabRuntime() }, paneID: nil))
        #expect(RemoteCreateMemory.lastFolder(forPin: "bb22", defaults: defaults) == "~/src")
        #expect(RemoteCreateMemory.lastFolder(forPin: "aa11", defaults: defaults) == nil)
    }

    @Test func openWithEmptyFolderClearsTheServersFolder() {
        RemoteCreateMemory.record(pin: "bb22", folder: "/srv/old", defaults: defaults)
        let model = model(preselected: "bb22")
        model.folder = ""
        #expect(model.open(using: { _, _, _ in TabRuntime() }, paneID: nil))
        #expect(RemoteCreateMemory.lastFolder(forPin: "bb22", defaults: defaults) == nil)
    }

    @Test func failedOpenDoesNotRecordTheServer() {
        let model = model(preselected: "bb22")
        #expect(!model.open(using: { _, _, _ in nil }, paneID: nil))
        #expect(defaults.string(forKey: NewRemoteTerminalModel.lastServerPinKey) == nil)
    }
}
