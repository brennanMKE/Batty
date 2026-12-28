// RemoteTerminalSectionHeader.swift

import SwiftUI

/// The title of a section of the Remote Terminals list. A click collapses or
/// opens the section; during a search every section is open and it is no button.
struct RemoteTerminalSectionHeader: View {
    let section: RemoteTerminalSection
    let count: Int
    /// How many of its terminals need the user.
    let waiting: Int
    let isCollapsed: Bool
    let isSelected: Bool
    /// Nil during a search.
    let toggle: (() -> Void)?

    var body: some View {
        if let toggle {
            Button(action: toggle) { content }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
                .modifier(Spoken(header: self))
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isHeader)
                .modifier(Spoken(header: self))
        }
    }

    private var content: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                .opacity(toggle == nil ? 0 : 1)
                .frame(width: 10)
            Text(section.title).font(.subheadline).fontWeight(.semibold)
            Text("\(count)").font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            if isCollapsed, waiting > 0 {
                RemoteTerminalNeedsYouMark()
                Text(RemoteTerminalListStrings.waitingForYou(waiting)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
        .background(isSelected ? Color.accentColor.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }

    private struct Spoken: ViewModifier {
        let header: RemoteTerminalSectionHeader

        func body(content: Content) -> some View {
            content
                .accessibilityLabel(RemoteTerminalListStrings.sectionAccessibilityLabel(title: header.section.title, count: header.count))
                .accessibilityValue(header.accessibilityValue)
                .accessibilityIdentifier("remote-terminals.section.\(header.section.accessibilityID)")
        }
    }

    var accessibilityValue: String {
        guard toggle != nil else { return "" }
        guard isCollapsed else { return String(localized: "expanded", comment: "Remote Terminals popover: spoken state of a section that shows its terminals") }
        let collapsed = String(localized: "collapsed", comment: "Remote Terminals popover: spoken state of a section that hides its terminals")
        return waiting > 0 ? "\(collapsed), \(RemoteTerminalListStrings.waitingForYou(waiting))" : collapsed
    }
}
