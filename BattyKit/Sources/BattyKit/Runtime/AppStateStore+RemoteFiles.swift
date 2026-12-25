// AppStateStore+RemoteFiles.swift

import Foundation

/// Files of this Mac dropped or pasted into a Tab. Event-origin only.
extension AppStateStore {
    /// The text for `files`. `withPromises` says that something without a file
    /// is among them. Never waits for the server.
    func insertion(of files: [URL], withPromises: Bool = false, into tab: TabRuntime) -> RemoteFilePath.Result {
        guard let server = serverElsewhere(of: tab) else { return .insert(FilePathInsertion.dropped(files)) }
        guard !withPromises else { return .onlyOnThisMac }
        let session = window(holdingTab: tab.id)?.locate(tabID: tab.id)?.session
        var context = RemoteFilePath.Context()
        context.serverHome = remoteServerHomes.home(pin: server.pin)
            ?? SessionTerminalHome.serverHome(of: session.map { SessionTerminalHome.terminalTabs(of: $0.tree) }?.filter { $0.remote?.server.pin == server.pin } ?? [tab])
        if let home = session?.remoteHome, home.server.pin == server.pin, let local = home.localRoot {
            context.project = (local, home.folder)
        }
        return RemoteFilePath.text(for: FilePathInsertion.paths(of: files), in: context)
    }

    /// So that the home is known by the time of the drop.
    func prepareServerHome(for tab: TabRuntime) {
        guard remoteTerminalsEnabled, let server = serverElsewhere(of: tab) else { return }
        remoteServerHomes.prepare(server: server)
    }

    /// Something that isn't a file yet is taken only to say why it can't be used.
    func takesFilePromises(_ tab: TabRuntime) -> Bool { serverElsewhere(of: tab) != nil }

    /// Nothing was inserted. A Tab that only watches says that it is read-only.
    func noteFileOnlyOnThisMac(in tab: TabRuntime) {
        guard let model = tab.remote else { return }
        if case .live(.observer) = model.connection { return noteRemoteInput(tabID: tab.id) }
        model.fileIsOnlyOnThisMac()
    }

    /// Nil for a local Tab, and for one whose server is this Mac.
    private func serverElsewhere(of tab: TabRuntime) -> RemoteServerRef? {
        guard let server = tab.remote?.server, !remoteServerDirectory.localServerKeyHashes.contains(server.pin) else { return nil }
        return server
    }
}
