// RemoteHomeTests.swift

@testable import BattyKit
import Foundation
import Testing

nonisolated struct RemoteHomeTests {
    @Test(arguments: [nil, "", "~"] as [String?])
    func deriveFromNilRequestIsTheReplyFolder(request: String?) {
        #expect(RemoteHome.derive(requested: request, resolved: "/home/pi") == "/home/pi")
    }

    @Test func deriveFromTildeRelativeRequestStripsTheSuffix() {
        #expect(RemoteHome.derive(requested: "~/src/belfry", resolved: "/home/pi/src/belfry") == "/home/pi")
    }

    @Test func deriveIsNilForAbsoluteOrMismatchedRequests() {
        #expect(RemoteHome.derive(requested: "/srv", resolved: "/srv") == nil)
        #expect(RemoteHome.derive(requested: "~/link", resolved: "/data/real") == nil)
        #expect(RemoteHome.derive(requested: nil, resolved: nil) == nil)
        #expect(RemoteHome.derive(requested: "~/src", resolved: nil) == nil)
    }

    @Test func displayNameShowsTildeOnlyForTheKnownHome() {
        #expect(RemoteHome.displayName(for: "/home/pi", home: "/home/pi") == "~")
        #expect(RemoteHome.displayName(for: "/home/pi", home: nil) == "pi")
        #expect(RemoteHome.displayName(for: "~", home: nil) == "~")
        #expect(RemoteHome.displayName(for: "/", home: nil) == "/")
        #expect(RemoteHome.displayName(for: "/home/pi/src/belfry/", home: "/home/pi") == "belfry")
    }

    @Test func displayNameNeverUsesTheMacHome() {
        let macHome = NSHomeDirectory()
        #expect(RemoteHome.displayName(for: macHome, home: nil) == (macHome as NSString).lastPathComponent)
        #expect(RemoteHome.displayName(for: macHome, home: nil) != "~")
    }
}
