// CaptureTextTests.swift

import Foundation
import Testing
@testable import BattyKit

/// Every sentence a captured Session's reset folders and moved Tabs can get (#1076).
@MainActor
struct CaptureTextTests {
    private typealias Place = CaptureOrigins.Place
    private static let gordon = Place.server(pin: "aa11", name: "gordon")
    private static let rimu = Place.server(pin: "bb22", name: "rimu")
    private static let cedar = Place.server(pin: "cc33", name: "cedar")

    static let tabHere = "This Tab was working outside the root folder, so it is set to the root. Choose a folder inside the root to change it."
    static let tabUnsure = "This Tab was on this Mac, outside the Project's folder, so it is set to the Project's folder. Choose a folder inside the Project's folder to change it."
    static let tabMeasured = "This Tab was working on another server or outside the Project's folder there, so it is set to that folder."
    static let tabServer = "This Tab was on a server. It is set to the Project's folder, and opens on this Mac when the Project does. Choose a folder inside the Project's folder to change it."
    static let viewHere = "This view was showing a repository outside the root folder, so it is set to the root. Choose a folder inside the root to change it."
    static let viewUnsure = "This view was showing a repository on this Mac, outside the Project's folder, so it is set to the Project's folder. Choose a folder inside the Project's folder to change it."
    static let viewMeasured = "This view was showing a repository outside the Project's folder on the server, so it is set to that folder."
    static let viewMeasuredElsewhere = "This view was showing a repository on another server or outside the Project's folder there, so it is set to that folder."
    static let viewServer = "This view was showing a repository on a server. It is set to the Project's folder, and reads this Mac when the Project opens on this Mac. Choose a folder inside the Project's folder to change it."

    static func tabTo(_ server: String) -> String {
        "This Tab was on this Mac, outside the Project's folder, so it will open in the Remote folder on \(server). To change it, enter a folder inside the Remote folder."
    }

    static func viewTo(_ server: String) -> String {
        "This view was showing a repository on this Mac, outside the Project's folder, so it will read the Remote folder on \(server). To change it, enter a folder inside the Remote folder."
    }

    @Test func everyResetSentence() {
        let rows: [(from: Place, to: Place?, isMeasured: Bool, tab: String, view: String)] = [
            (.thisMac, .thisMac, false, Self.tabHere, Self.viewHere),
            (.thisMac, .thisMac, true, Self.tabHere, Self.viewHere),
            (.thisMac, Self.gordon, false, Self.tabTo("gordon"), Self.viewTo("gordon")),
            (.thisMac, Self.gordon, true, Self.tabTo("gordon"), Self.viewTo("gordon")),
            (.thisMac, nil, false, Self.tabUnsure, Self.viewUnsure),
            (.thisMac, nil, true, Self.tabUnsure, Self.viewUnsure),
            (Self.gordon, Self.gordon, true, Self.tabMeasured, Self.viewMeasured),
            (Self.gordon, nil, true, Self.tabMeasured, Self.viewMeasured),
            (Self.rimu, Self.gordon, true, Self.tabMeasured, Self.viewMeasuredElsewhere),
            (Self.rimu, nil, true, Self.tabMeasured, Self.viewMeasuredElsewhere),
            (Self.gordon, .thisMac, true, Self.tabServer, Self.viewServer),
            (Self.gordon, .thisMac, false, Self.tabServer, Self.viewServer),
            (Self.gordon, Self.gordon, false, Self.tabServer, Self.viewServer),
            (Self.rimu, Self.gordon, false, Self.tabServer, Self.viewServer),
            (Self.gordon, nil, false, Self.tabServer, Self.viewServer),
        ]
        for row in rows {
            #expect(CaptureText.resetTab(from: row.from, to: row.to, isMeasured: row.isMeasured) == row.tab, "\(row)")
            #expect(CaptureText.resetView(from: row.from, to: row.to, isMeasured: row.isMeasured, projectPin: "aa11") == row.view, "\(row)")
        }
    }

    private static let moved: [(tabs: [Place], tabsOpen: Place?, views: [Place], viewsOpen: Place?, line: String?)] = [
        ([.thisMac, .thisMac], gordon, [.thisMac], gordon, "2 Tabs and 1 view from this Mac will open on gordon."),
        ([.thisMac], gordon, [], gordon, "1 Tab from this Mac will open on gordon."),
        ([], gordon, [.thisMac], gordon, "1 view from this Mac will open on gordon."),
        ([], gordon, [.thisMac, .thisMac], gordon, "2 views from this Mac will open on gordon."),
        ([rimu, rimu, gordon], gordon, [rimu], gordon, "2 Tabs and 1 view from rimu will open on gordon."),
        ([.thisMac, rimu, cedar, gordon], gordon, [], gordon, "3 Tabs from other computers will open on gordon."),
        ([.thisMac], gordon, [rimu], gordon, "1 Tab and 1 view from other computers will open on gordon."),
        ([gordon, .thisMac], .thisMac, [], .thisMac, "1 Tab from gordon will open on this Mac."),
        ([gordon, rimu], .thisMac, [.thisMac], .thisMac, "2 Tabs from other computers will open on this Mac."),
        ([gordon, .server(pin: "aa11", name: "gordon.local")], .thisMac, [], .thisMac, "2 Tabs from gordon will open on this Mac."),
        ([gordon, .server(pin: "dd44", name: "gordon")], .thisMac, [], .thisMac, "2 Tabs from other computers will open on this Mac."),
        ([gordon], .server(pin: "aa11", name: "renamed"), [gordon], .server(pin: "aa11", name: "renamed"), nil),
        ([.thisMac], .thisMac, [.thisMac], .thisMac, nil),
        ([], gordon, [], gordon, nil),
        ([.thisMac, gordon, rimu], nil, [.thisMac, gordon], nil, nil),
        ([.thisMac, .thisMac], gordon, [gordon], .thisMac, "2 Tabs from this Mac will open on gordon. 1 view from gordon will open on this Mac."),
        ([gordon], gordon, [gordon, rimu], .thisMac, "2 views from other computers will open on this Mac."),
        ([rimu], gordon, [.thisMac], .thisMac, "1 Tab from rimu will open on gordon."),
        ([.thisMac], .server(pin: "0123456789", name: ""), [], .thisMac, "1 Tab from this Mac will open on 01234567."),
    ]

    @Test func everyMovedLine() {
        for row in Self.moved {
            #expect(CaptureText.movedLine(tabs: row.tabs, tabsOpen: row.tabsOpen, views: row.views, viewsOpen: row.viewsOpen) == row.line)
        }
    }

    @Test func noTextHasAFolder() {
        var texts = Self.moved.compactMap(\.line)
        for from in [Place.thisMac, Self.gordon, Self.rimu] {
            for to in [Place.thisMac, Self.gordon, nil] {
                for isMeasured in [false, true] {
                    texts.append(CaptureText.resetTab(from: from, to: to, isMeasured: isMeasured))
                    texts.append(CaptureText.resetView(from: from, to: to, isMeasured: isMeasured, projectPin: "aa11"))
                }
            }
        }
        #expect(!texts.contains { $0.contains("/") || $0.contains("~") })
    }
}
