// RemoteFilePathTests.swift

@testable import BattyKit
import Foundation
import Testing

/// The path a remote Tab gets for a file of this Mac (#1055).
nonisolated struct RemoteFilePathTests {
    private let temporaryFolders = RemoteFilePath.Context().temporaryFolders

    private func text(_ paths: [String], serverHome: String? = "/Users/other", project: (local: String, remote: String)? = nil) -> RemoteFilePath.Result {
        RemoteFilePath.text(for: paths, in: RemoteFilePath.Context(
            serverHome: serverHome, project: project, localHome: "/Users/me",
            temporaryFolders: temporaryFolders))
    }

    @Test(arguments: [
        ("/Users/other", "'/Users/other/Desktop/a.png' "),
        ("/home/other", "'/home/other/Desktop/a.png' "),
        ("/home/other/", "'/home/other/Desktop/a.png' "),
        ("/", "'/Desktop/a.png' "),
    ])
    func aHomeFileGoesToTheServersHome(home: String, expected: String) {
        #expect(text(["/Users/me/Desktop/a.png"], serverHome: home) == .insert(expected))
    }

    @Test func theHomeFolderItselfIsTheServersHome() {
        #expect(text(["/Users/me/"]) == .insert("'/Users/other' "))
        #expect(text(["/Users/me"], serverHome: nil) == .insert("~ "))
    }

    @Test func aFileInTheProjectGoesToItsRemoteFolder() {
        #expect(text(["/Volumes/Work/app/src/a.swift"], project: ("/Volumes/Work/app", "/srv/app")) == .insert("'/srv/app/src/a.swift' "))
        #expect(text(["/Volumes/Work/app"], project: ("/Volumes/Work/app/", "/srv/app/")) == .insert("'/srv/app' "))
    }

    @Test func theProjectWinsInsideTheHomeFolder() {
        #expect(text(["/Users/me/Dev/app/a.swift", "/Users/me/Dev/b"], project: ("/Users/me/Dev/app", "/srv/app"))
            == .insert("'/srv/app/a.swift' '/Users/other/Dev/b' "))
    }

    @Test func aProjectFolderTypedWithAnotherCaseCounts() {
        #expect(text(["/Users/me/Dev/App/Src/a"], project: ("/users/me/dev/app", "/srv/app")) == .insert("'/srv/app/Src/a' "))
        #expect(text(["/Users/me/Dev/App2/a"], project: ("/users/me/dev/app", "/srv/app")) == .insert("'/Users/other/Dev/App2/a' "))
    }

    /// Nothing in a name may leave the quotes, also behind the `~/` outside them.
    @Test(arguments: ["a\nrm -rf x", "-rf", "a'; ls; '", "'\u{301}\nls", "a\u{1B}[201~b", "$(ls)"])
    func anOddNameStaysOneQuotedArgument(name: String) {
        let quoted = ShellQuote.posix("Desktop/" + name)
        #expect(text(["/Users/me/Desktop/" + name], serverHome: nil) == .insert("~/" + quoted + " "))
        #expect(text(["/Users/me/Desktop/" + name], serverHome: "/home/other") == .insert(ShellQuote.posix("/home/other/Desktop/" + name) + " "))
    }

    @Test func iCloudAndRootsHome() {
        #expect(text(["/Users/me/Library/Mobile Documents/com~apple~CloudDocs/a"], serverHome: "/root")
            == .insert("'/root/Library/Mobile Documents/com~apple~CloudDocs/a' "))
        #expect(text(["/Users/you/a", "/Users/Shared/b"]) == .insert("'/Users/you/a' '/Users/Shared/b' "))
    }

    @Test func aFolderThatOnlyStartsTheSameIsNotInside() {
        #expect(text(["/Users/me2/a", "/Volumes/app-old/a"], project: ("/Volumes/app", "/srv/app")) == .insert("'/Users/me2/a' '/Volumes/app-old/a' "))
        #expect(text(["/tmpfiles/a", "/var/folders2/a"]) == .insert("'/tmpfiles/a' '/var/folders2/a' "))
    }

    @Test func anyOtherFileKeepsItsPath() {
        #expect(text(["/Applications/Batty.app", "/Volumes/Disk/x y"]) == .insert("'/Applications/Batty.app' '/Volumes/Disk/x y' "))
    }

    @Test func dotsAreResolvedBeforeComparing() {
        #expect(text(["/Users/me/../you/a"]) == .insert("'/Users/me/../you/a' "))
        #expect(text(["/Users/me/Dev/./../a"]) == .insert("'/Users/other/a' "))
    }

    @Test func anUnknownHomeGivesTilde() {
        #expect(text(["/Users/me/Desktop/it's a.png"], serverHome: nil) == .insert("~/'Desktop/it'\\''s a.png' "))
    }

    @Test func aProjectFolderWithTildeIsExpandedOrLeftOutsideTheQuotes() {
        let project = (local: "/Users/me/app", remote: "~/My Apps/app/")
        #expect(text(["/Users/me/app/a b"], project: project) == .insert("'/Users/other/My Apps/app/a b' "))
        #expect(text(["/Users/me/app/a b"], serverHome: nil, project: project) == .insert("~/'My Apps/app/a b' "))
        #expect(text(["/Users/me/app/a"], serverHome: nil, project: ("/Users/me/app", "~")) == .insert("~/'a' "))
    }

    @Test func spacesAndQuotesStayOneArgument() {
        #expect(text(["/Users/me/it's $HOME `x`.png"]) == .insert("'/Users/other/it'\\''s $HOME `x`.png' "))
    }

    @Test func severalFilesKeepTheirOrder() {
        #expect(text(["/Users/me/z", "/opt/a", "/Users/me/b"]) == .insert("'/Users/other/z' '/opt/a' '/Users/other/b' "))
        #expect(text([]) == .insert(""))
    }

    @Test(arguments: ["/tmp/a.png", "/private/tmp/a.png", "/var/folders/ab/cd/T/TemporaryItems/shot.png", "/private/var/folders/ab/x", "/private/var/tmp/a"])
    func aTemporaryFileIsOnlyHere(path: String) {
        #expect(text([path]) == .onlyOnThisMac)
    }

    @Test func oneTemporaryFileStopsAll() {
        #expect(text(["/Users/me/a", "/tmp/b", "/opt/c"]) == .onlyOnThisMac)
    }

    @Test func aProjectInATemporaryFolderIsOnlyHereToo() {
        #expect(text(["/tmp/app/a"], project: ("/tmp/app", "/srv/app")) == .onlyOnThisMac)
    }
}
