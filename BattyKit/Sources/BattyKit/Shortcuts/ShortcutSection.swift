// ShortcutSection.swift

import Foundation

/// Groups `ShortcutAction`s for Settings ▸ Shortcuts and the Help table.
/// Declared in display order.
public enum ShortcutSection: String, CaseIterable, Identifiable, Sendable {
    case sessions
    case tabs
    case panes
    case paneViews
    case windowAndSidebar
    case bellFeedAndReminders
    case palettes

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sessions:             return String(localized: "Sessions")
        case .tabs:                 return String(localized: "Tabs")
        case .panes:                return String(localized: "Panes and Splits")
        case .paneViews:            return String(localized: "Pane Views")
        case .windowAndSidebar:     return String(localized: "Window and Sidebar")
        case .bellFeedAndReminders: return String(localized: "Bell Feed and Reminders")
        case .palettes:             return String(localized: "Palettes and Pickers")
        }
    }

    /// Row order within the section. `ShortcutAction` declaration order is the
    /// append-only persistence order, so it can't double as display order.
    public var actions: [ShortcutAction] {
        switch self {
        case .sessions:
            return [.newSession, .switchSession]
        case .tabs:
            return [.newTab, .newRemoteTerminal, .createRemoteTerminal, .newLocalTab, .closeTab, .previousTab, .nextTab, .exitShell, .takeControl, .observeOnly, .retryRemoteTab, .forgetRemoteTerminal, .disconnectRemoteTab, .endRemoteTerminal, .reconnectLastRemoteTerminal]
        case .panes:
            return [
                .splitHorizontal, .splitVertical, .splitFullHeightColumn, .splitFullWidthRow,
                .focusPaneLeft, .focusPaneRight, .focusPaneUp, .focusPaneDown,
                .resizeSplitLeft, .resizeSplitRight, .resizeSplitUp, .resizeSplitDown,
            ]
        case .paneViews:
            return [
                .splitHorizontalGitStatus, .splitVerticalGitStatus,
                .splitHorizontalProcessStatus, .splitVerticalProcessStatus,
                .splitHorizontalLMStudioDashboard, .splitVerticalLMStudioDashboard,
                .splitHorizontalSystemMetrics, .splitVerticalSystemMetrics,
            ]
        case .windowAndSidebar:
            return [.newWindow, .toggleSidebar, .toggleSidebarStyle]
        case .bellFeedAndReminders:
            return [.toggleBellFeed, .jumpToLatestBell, .remindMe, .toggleReminders, .toggleRemoteTerminals]
        case .palettes:
            return [.commandPalette, .openQuickly, .layoutPicker, .themeSelector]
        }
    }
}

extension ShortcutAction {
    // Exhaustive with no default so a new case can't compile without a section.
    public var section: ShortcutSection {
        switch self {
        case .newSession, .switchSession:
            return .sessions
        case .newTab, .newRemoteTerminal, .createRemoteTerminal, .newLocalTab, .closeTab, .previousTab, .nextTab, .exitShell, .takeControl, .observeOnly, .retryRemoteTab, .forgetRemoteTerminal,
             .disconnectRemoteTab, .endRemoteTerminal, .reconnectLastRemoteTerminal:
            return .tabs
        case .splitHorizontal, .splitVertical, .splitFullHeightColumn, .splitFullWidthRow,
             .focusPaneLeft, .focusPaneRight, .focusPaneUp, .focusPaneDown,
             .resizeSplitLeft, .resizeSplitRight, .resizeSplitUp, .resizeSplitDown:
            return .panes
        case .splitHorizontalGitStatus, .splitVerticalGitStatus,
             .splitHorizontalProcessStatus, .splitVerticalProcessStatus,
             .splitHorizontalLMStudioDashboard, .splitVerticalLMStudioDashboard,
             .splitHorizontalSystemMetrics, .splitVerticalSystemMetrics:
            return .paneViews
        case .newWindow, .toggleSidebar, .toggleSidebarStyle:
            return .windowAndSidebar
        case .toggleBellFeed, .jumpToLatestBell, .remindMe, .toggleReminders, .toggleRemoteTerminals:
            return .bellFeedAndReminders
        case .commandPalette, .openQuickly, .layoutPicker, .themeSelector:
            return .palettes
        }
    }
}
