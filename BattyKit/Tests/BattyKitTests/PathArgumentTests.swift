// PathArgumentTests.swift

import BattyCLICore
import Foundation
import Testing

nonisolated struct PathArgumentTests {
    @Test func aTildeIsTheHomeFolder() {
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        #expect(PathArgument.absolute("~", currentDirectory: "/work") == home)
        #expect(PathArgument.absolute("~/x", currentDirectory: "/work") == home + "/x")
        #expect(PathArgument.absolute("~root", currentDirectory: "/work") == ("~root" as NSString).expandingTildeInPath)
        #expect(PathArgument.absolute("~root/x", currentDirectory: "/work")?.hasPrefix("/work") == false)
    }

    @Test func aTildeInTheMiddleIsKept() {
        #expect(PathArgument.absolute("a/~/b", currentDirectory: "/work") == "/work/a/~/b")
        #expect(PathArgument.absolute("./~", currentDirectory: "/work") == "/work/~")
    }

    @Test func relativePathsUseTheGivenFolder() {
        #expect(PathArgument.absolute(".", currentDirectory: "/work") == "/work")
        #expect(PathArgument.absolute("site/../app", currentDirectory: "/work") == "/work/app")
        #expect(PathArgument.absolute("/abs/", currentDirectory: "/work") == "/abs")
    }

    @Test(arguments: ["", " ", "\t\n"])
    func anEmptyPathIsNoPath(path: String) {
        #expect(PathArgument.absolute(path, currentDirectory: "/work") == nil)
    }
}
