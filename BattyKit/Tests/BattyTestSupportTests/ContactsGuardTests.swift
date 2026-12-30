// ContactsGuardTests.swift

import BattyTestBootstrap
import Foundation
import Testing

/// XCTest sets up every class in the process, which opens the user's address book unless
/// `BattyTestBootstrap` prevents it. The app must never get such a trigger of its own.
@Suite nonisolated struct ContactsGuardTests {
    @Test func theContactStoreIsNotSetUpInTests() {
        let problem = BattyContactsGuardProblem().map { String(cString: $0) }
        #expect(problem == nil)
    }

    @Test func noSourceAsksForAllClasses() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = package.deletingLastPathComponent().appendingPathComponent("Batty")
        #expect(try Self.filesReachingContacts(under: package.appendingPathComponent("Sources")) == [])
        #expect(try Self.filesReachingContacts(under: app) == [])
    }

    // The arguments don't name the old framework: they end up in the log, which is searched for it.
    @Test(arguments: [
        "objc_copyClassList(&count)",
        "objc_getClassList(nil, 0)",
        "objc_enumerateClasses()",
        "import Contacts",
        "@preconcurrency import ContactsUI",
        "import class Contacts.CNContactStore",
        "#import <Contacts/Contacts.h>",
        "@import Contacts;",
    ])
    func theSearchFindsIt(line: String) {
        #expect(Self.reachesContacts("import Foundation\n\(line)\n"))
    }

    @Test(arguments: ["let store = Contacts()", "import ContactsList", "// import nothing from Contacts"])
    func theSearchIgnoresOtherNames(line: String) {
        #expect(!Self.reachesContacts("import Foundation\n\(line)\n"))
    }

    /// `(?!\w)`, not `\b`: Swift's word boundary doesn't split `Contacts.CNContactStore`.
    private static func reachesContacts(_ source: String) -> Bool {
        source.contains(/objc_(copyClassList|getClassList|enumerateClasses)/)
            || source.contains(/(?m)^[ \t]*[@#\w \t]*\bimport[ \t]+(\w+[ \t]+)?<?(Contacts|ContactsUI|AddressBook)(?!\w)/)
    }

    private static func filesReachingContacts(under root: URL) throws -> Set<String> {
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        let names = ["objc_", "Contacts", "AddressBook"].map { Data($0.utf8) }
        var scanned = 0
        var found: Set<String> = []
        for case let url as URL in enumerator where ["swift", "m", "h", "c"].contains(url.pathExtension) {
            scanned += 1
            // The plain search first: the patterns alone take seconds for all sources.
            let source = try Data(contentsOf: url)
            guard names.contains(where: { source.range(of: $0) != nil }) else { continue }
            if reachesContacts(String(decoding: source, as: UTF8.self)) {
                found.insert(url.lastPathComponent)
            }
        }
        #expect(scanned > 0, "no sources under \(root.path)")
        return found
    }
}
