// HelpCatalog.swift

import Foundation
import BattyXPCCore

enum HelpCatalog {
    static let keepTerminalsRunningSectionID = "13-keep-terminals-running"
    static let remoteTerminalsSectionID = "14-remote-terminals"

    static let sections: [HelpSection] = [
        .init(id: "01-overview",      title: String(localized: "Overview"),           resourceName: "01-overview"),
        .init(id: "02-sessions",      title: String(localized: "Sessions"),           resourceName: "02-sessions"),
        .init(id: "03-panes",         title: String(localized: "Panes and Splits"),   resourceName: "03-panes"),
        .init(id: "04-tabs",          title: String(localized: "Tabs"),               resourceName: "04-tabs"),
        .init(id: "05-shortcuts",     title: String(localized: "Keyboard Shortcuts"), resourceName: "05-shortcuts"),
        .init(id: "06-notifications", title: String(localized: "Notifications"),      resourceName: "06-notifications"),
        .init(id: "07-themes",        title: String(localized: "Themes"),             resourceName: "07-themes"),
        .init(id: "11-backgrounds",   title: String(localized: "Backgrounds and See-Through"), resourceName: "11-backgrounds"),
        .init(id: "08-drag-and-drop", title: String(localized: "Drag and Drop"),      resourceName: "08-drag-and-drop"),
        .init(id: "10-projects",      title: String(localized: "Projects"),          resourceName: "10-projects"),
        .init(id: "12-ai-agents",     title: String(localized: "AI Agents and Servers"), resourceName: "12-ai-agents"),
        .init(id: keepTerminalsRunningSectionID, title: String(localized: "Keep Terminals Running"), resourceName: "13-keep-terminals-running"),
        .init(id: remoteTerminalsSectionID, title: String(localized: "Remote Terminals (Preview)"), resourceName: "14-remote-terminals", requiredFlag: \.remoteTerminals),
        .init(id: "15-remote-views", title: String(localized: "Remote Views"), resourceName: "15-remote-views", requiredFlag: \.remoteTerminals),
        .init(id: "16-running-projects", title: String(localized: "Running Projects (Batty Beta)"), resourceName: "16-running-projects", requiredFlag: \.projectRuns),
        .init(id: "17-permission-prompts", title: String(localized: "Permission Prompts of Servers (Batty Beta)"), resourceName: "17-permission-prompts", requiredFlag: \.promptAlerts),
        .init(id: "09-third-party-licenses", title: String(localized: "Third-Party Licenses"), resourceName: "09-third-party-licenses"),
    ]

    static func sections(flags: FeatureFlags) -> [HelpSection] {
        sections.filter { section in
            guard let flag = section.requiredFlag else { return true }
            return flags[keyPath: flag]
        }
    }
}
