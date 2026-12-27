// RemoteRequestQuestionView.swift

import SwiftUI

/// Asks whether a program on a remote server may do what it asked. Shown in a popover on the
/// requesting Tab's chip, only after the user went to it.
///
/// Batty's words and the request's never share a sentence, so a name can't pass for Batty's text.
/// No button has a keyboard shortcut, and **Don't Allow** comes first, so that it gets the initial
/// focus if a button does.
struct RemoteRequestQuestionView: View {
    let offer: RemoteRequestOffer
    let paneID: UUID
    let onResolve: (Bool) -> Void

    static let width: CGFloat = 340
    static let maxRowsHeight: CGFloat = 320
    /// With a block for each of several terminals.
    static let groupsWidth: CGFloat = 420
    static let maxGroupsHeight: CGFloat = 400

    static let labelWidth: CGFloat = 72

    static let requesterLabel = String(localized: "The program says it is")
    static let reviewNote = String(localized: "Nothing is saved until you click Save in the Project Editor.")

    static let tabLabel = String(localized: "Tab")

    static let emptyValue = String(localized: "None")

    static let automaticValue = String(localized: "Automatic")

    static func shownValue(_ value: String, isAutomatic: Bool = false) -> String {
        if isAutomatic { return automaticValue }
        return value.isEmpty ? emptyValue : value
    }

    /// `title`: the terminal that the row is about, when the question is about several.
    static func spokenRow(_ row: RemoteRequestQuestion.Row, of title: String?) -> String {
        title.map { "\($0), \(spokenRow(row))" } ?? spokenRow(row)
    }

    static func spokenRow(_ row: RemoteRequestQuestion.Row) -> String {
        let after = shownValue(row.after, isAutomatic: row.isAutomatic)
        guard let before = row.before else { return "\(row.label): \(after)" }
        return String(localized: "\(row.label): \(shownValue(before)) changes to \(after)")
    }

    /// Shown only when the rows don't fit. macOS hides scroll bars by default, and the program
    /// picks the length of its values, so without this line it could hide a change.
    static func moreNote(count: Int, kind: RemoteRequestQuestion.Kind = .change) -> String {
        switch (kind, count) {
        case (.change, 1): String(localized: "1 change. Scroll to see all of it.")
        case (.change, _): String(localized: "\(count) changes. Scroll to see all of them.")
        case (.show, _): String(localized: "\(count) lines. Scroll to see all of them.")
        }
    }

    /// As `moreNote(count:kind:)`, for blocks.
    static func moreTerminalsNote(count: Int) -> String {
        String(localized: "\(count) terminals. Scroll to see all of them.")
    }

    private var hasGroups: Bool { !offer.question.groups.isEmpty }

    private var moreNote: String {
        hasGroups ? Self.moreTerminalsNote(count: offer.question.groups.count)
            : Self.moreNote(count: offer.question.rows.count, kind: offer.question.kind)
    }

    static func settingsNote(server: String) -> String {
        String(localized: "Change this for \(server) in Settings \u{2192} Remote Terminals.")
    }

    static func allowTitle(_ action: RemoteRequestQuestion.Action) -> String {
        switch action {
        case .allow: String(localized: "Allow")
        case .review: String(localized: "Review\u{2026}")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: offer.question.title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            if let tabTitle = offer.question.tabTitle {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    label(Self.tabLabel)
                        .frame(width: Self.labelWidth, alignment: .leading)
                    value(tabTitle)
                }
                .accessibilityElement(children: .combine)
                .clipped()
            }
            HeightCap(maxHeight: hasGroups ? Self.maxGroupsHeight : Self.maxRowsHeight) {
                // Which one fits is decided in layout, so no state is written from geometry.
                ViewThatFits(in: .vertical) {
                    details
                    VStack(alignment: .leading, spacing: 8) {
                        ScrollView { details }
                        Label {
                            drawn(moreNote)
                        } icon: {
                            Image(systemName: "arrow.up.arrow.down")
                        }
                        .font(.callout.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            // Stacked combining marks draw outside their line; keep them off Batty's own words.
            .clipped()
            if hasGroups {
                Divider()
                rows(offer.question.rows)
                    .clipped()
            }
            if let note = offer.question.note {
                drawn(note)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let requester = offer.requester {
                VStack(alignment: .leading, spacing: 2) {
                    label(Self.requesterLabel)
                    value(requester)
                }
                .accessibilityElement(children: .combine)
                .clipped()
            }
            if offer.question.action == .review {
                Text(verbatim: Self.reviewNote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Don't Allow") { onResolve(false) }
                    .reportsText("Don't Allow")
                    .accessibilityIdentifier("remote-request.\(paneID).decline")
                Button(Self.allowTitle(offer.question.action)) { onResolve(true) }
                    .reportsText(Self.allowTitle(offer.question.action))
                    .accessibilityIdentifier("remote-request.\(paneID).allow")
            }
            Text(verbatim: Self.settingsNote(server: offer.serverName))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: hasGroups ? Self.groupsWidth : Self.width)
        // Without a container the identifier replaces those of the controls inside.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-request.\(paneID)")
    }

    /// What can be too long to fit.
    @ViewBuilder
    private var details: some View {
        if hasGroups { groups } else { rows(offer.question.rows) }
    }

    private var groups: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(offer.question.groups.enumerated()), id: \.offset) { index, group in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    drawn("\(index + 1)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 6) {
                        value(group.title)
                            .fontWeight(.semibold)
                            .accessibilityAddTraits(.isHeader)
                        rows(group.rows, of: group.title)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rows(_ rows: [RemoteRequestQuestion.Row], of title: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: title == nil ? 8 : 4) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    label(row.label)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: Self.labelWidth, alignment: .leading)
                    ChangeLayout {
                        if let before = row.before {
                            value(before).foregroundStyle(.secondary)
                            Image(systemName: "arrow.right")
                                .font(.caption)
                        }
                        value(row.after, isAutomatic: row.isAutomatic)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.spokenRow(row, of: title))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func label(_ text: String) -> some View {
        drawn(text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func drawn(_ text: String, isItalic: Bool = false) -> some View {
        Text(verbatim: text)
            .italic(isItalic)
            .reportsText(text)
    }

    /// Batty's words for an empty and an automatic value are in italics, so a value that spells
    /// one looks different.
    private func value(_ text: String, isAutomatic: Bool = false) -> some View {
        drawn(Self.shownValue(text, isAutomatic: isAutomatic), isItalic: isAutomatic || text.isEmpty)
            .fixedSize(horizontal: false, vertical: true)
            .clipped()
    }
}

/// The texts the question draws and where, for tests: SwiftUI builds no accessibility tree in a
/// window that is never shown. Nothing in the app reads it, and nothing is written.
struct RemoteRequestQuestionTexts: PreferenceKey {
    struct Entry {
        let text: String
        let bounds: Anchor<CGRect>
    }

    static let defaultValue: [Entry] = []

    static func reduce(value: inout [Entry], nextValue: () -> [Entry]) {
        value += nextValue()
    }
}

private extension View {
    func reportsText(_ text: String) -> some View {
        anchorPreference(key: RemoteRequestQuestionTexts.self, value: .bounds) { [.init(text: text, bounds: $0)] }
    }
}

/// An old value, an arrow and a new value on one line when they fit, otherwise the old value above
/// the arrow and the new one. Just the new value when there is no old one.
///
/// Its height depends only on the width it is given. An `HStack` or `Grid` divides the width
/// differently when it is measured and when it is placed, and `ViewThatFits` then takes rows that
/// are too tall for rows that fit.
private struct ChangeLayout: Layout {
    private static let spacing: CGFloat = 6

    private func frames(width: CGFloat?, subviews: Subviews) -> [CGRect] {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
        let width = width ?? .infinity
        guard subviews.count == 3 else {
            return subviews.map { CGRect(origin: .zero, size: $0.sizeThatFits(ProposedViewSize(width: width, height: nil))) }
        }
        let afterX = ideal[1].width + Self.spacing
        let isOneLine = ideal[0].width + Self.spacing + afterX + ideal[2].width <= width
        let before = isOneLine ? ideal[0] : subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
        let after = isOneLine ? ideal[2] : subviews[2].sizeThatFits(ProposedViewSize(width: max(0, width - afterX), height: nil))
        let x = isOneLine ? before.width + Self.spacing : 0
        let y = isOneLine ? 0 : before.height + 2
        func baseline(_ index: Int, _ size: CGSize) -> CGFloat {
            subviews[index].dimensions(in: ProposedViewSize(size))[.firstTextBaseline]
        }
        let arrowY = y + baseline(2, after) - baseline(1, ideal[1])
        return [CGRect(origin: .zero, size: before),
                CGRect(origin: CGPoint(x: x, y: arrowY), size: ideal[1]),
                CGRect(origin: CGPoint(x: x + afterX, y: y), size: after)]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        frames(width: proposal.width, subviews: subviews).reduce(CGRect.zero) { $0.union($1) }.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(width: proposal.width, subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
                           cache: inout ()) -> CGFloat? {
        guard guide == .firstTextBaseline, let first = subviews.first,
              let frame = frames(width: proposal.width, subviews: subviews).first else { return nil }
        return first.dimensions(in: ProposedViewSize(frame.size))[.firstTextBaseline]
    }
}

/// Offers its content `maxHeight` and is as tall as the content then is. A plain
/// `.frame(maxHeight:)` always takes the maximum.
private struct HeightCap: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let size = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: maxHeight))
        return CGSize(width: size.width, height: min(size.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: maxHeight))
    }
}

#if DEBUG
private func previewOffer(
    _ title: String, _ rows: [RemoteRequestQuestion.Row], _ action: RemoteRequestQuestion.Action = .allow, note: String? = nil
) -> RemoteRequestOffer {
    RemoteRequestOffer(id: UUID(), serverName: "cameron", requester: "claude",
                       question: RemoteRequestQuestion(sessionID: UUID(), title: title, rows: rows, note: note, action: action))
}

#Preview("Rename") {
    RemoteRequestQuestionView(
        offer: previewOffer("A program on cameron wants to change this Session",
                            [.init(label: "Name", before: "Client work", after: "Help Desk")]),
        paneID: UUID()) { _ in }
}

#Preview("Color, symbol and two Themes") {
    RemoteRequestQuestionView(
        offer: previewOffer("A program on cameron wants to change this Session",
                            [.init(label: "Color", before: "Teal", after: "", isAutomatic: true),
                             .init(label: "Symbol", before: "", after: "Server Rack"),
                             .init(label: "Dark Theme", before: "Nord", after: "TokyoNight"),
                             .init(label: "Light Theme", before: "", after: "TokyoNight Day")]),
        paneID: UUID()) { _ in }
}

#Preview("Picture over the one from Settings") {
    RemoteRequestQuestionView(
        offer: previewOffer("A program on cameron wants to change this Session",
                            [.init(label: "Background", before: "Holiday (automatic)", after: "Blue Waves (Abstract)"),
                             .init(label: "Image Opacity", before: "55% (automatic)", after: "30%"),
                             .init(label: "Image Size", before: "Fit (automatic)", after: "Fill"),
                             .init(label: "Image Position", before: "Top Right (automatic)", after: "Center"),
                             .init(label: "Terminal Opacity", before: "60% (automatic)", after: "50%"),
                             .init(label: "Fade Programs\u{2019} Backgrounds", before: "On (automatic)", after: "Off")]),
        paneID: UUID()) { _ in }
}

#Preview("Picture that isn't on this Mac") {
    RemoteRequestQuestionView(
        offer: previewOffer("A program on cameron wants to change this Session",
                            [.init(label: "Background", before: "", after: "Blue Waves (Abstract)"),
                             .init(label: "Image Opacity", before: "", after: "30%")],
                            note: "Batty doesn't have this background image on this Mac yet. If you click Allow, it downloads the image from batty.sstools.co and then sets it."),
        paneID: UUID()) { _ in }
}

#Preview("Review") {
    RemoteRequestQuestionView(
        offer: previewOffer("A program on cameron wants to save this Session as a Project",
                            [.init(label: "Name", before: nil, after: "FamilyHelpDesk"), .init(label: "Color", before: nil, after: "teal")],
                            .review),
        paneID: UUID()) { _ in }
}

#Preview("Changes that don't fit") {
    RemoteRequestQuestionView(
        offer: previewOffer("A program on cameron wants to change this Session",
                            ["Name", "Picture set", "Picture"].map {
                                .init(label: $0, before: String(repeating: "M", count: 128), after: String(repeating: "W", count: 128))
                            } + [.init(label: "Theme", before: "Nord", after: "")]),
        paneID: UUID()) { _ in }
}

#Preview("Replacing the longest Reminder") {
    RemoteRequestQuestionView(
        offer: previewOffer("A program on cameron wants to replace this Session's Reminder",
                            [.init(label: "Reminder", before: String(repeating: "Call the client back. ", count: 22), after: String(repeating: "Check the build. ", count: 29)),
                             .init(label: "When", before: "Thu, Oct 15 at 9:00 AM", after: "30 min after you click Allow")],
                            note: "It notifies you even if this Session is muted."),
        paneID: UUID()) { _ in }
}

#Preview("Mute") {
    RemoteRequestQuestionView(
        offer: previewOffer("A program on cameron wants to mute this Session", [.init(label: "Notifications", before: "On", after: "Muted")],
                            note: "Bells and notifications from every Tab in this Session will stop, including agents that need you. Batty doesn't show that a Session is muted. To undo this, right-click the Session and choose Unmute Notifications."),
        paneID: UUID()) { _ in }
}

#Preview("Longest names") {
    RemoteRequestQuestionView(
        offer: previewOffer("A program on cameron wants to change this Session",
                            [.init(label: "Name", before: String(repeating: "Client work ", count: 8), after: String(repeating: "W", count: 100))]),
        paneID: UUID()) { _ in }
}

private func previewShow(_ access: String, command: String = "/bin/zsh -lic claude", reason: String?) -> RemoteRequestQuestionView {
    let rows: [(String, String)] = [
        ("Terminal", "Claude: website"), ("Says it runs", command), ("Folder", "~/Developer/website"), ("Started", "Dec 23 at 2:02 PM, from this terminal"),
        ("Opens", "In a new Tab beside this one"), ("You can", access),
    ] + (reason.map { [("The program says", $0)] } ?? [])
    return RemoteRequestQuestionView(
        offer: RemoteRequestOffer(id: UUID(), serverName: "cameron", requester: "claude", question: RemoteRequestQuestion(
            sessionID: UUID(), title: "A program on cameron wants to show another terminal",
            rows: rows.map { .init(label: $0.0, before: nil, after: $0.1) },
            note: "Closing the new Tab doesn't end the terminal. Check what it shows before you type a password or approve anything.",
            action: .allow, kind: .show(terminalIDs: ["t1"]))),
        paneID: UUID()) { _ in }
}

#Preview("Show a terminal to type in") { previewShow("Type in it", reason: "wants to edit files outside its folder") }

#Preview("Show a terminal to watch") { previewShow("Only watch it: another device controls it", reason: nil) }

private func previewShowSeveral(_ count: Int) -> RemoteRequestQuestionView {
    let names = ["Claude: website", "Claude: api", "Codex: docs", "Claude: tests", "Claude: release", "zsh", "Claude: help", "t-6a7b8c9d"]
    let access = ["Type in it", "Type in it. Control moves here from another Tab on this Mac.", "Only watch it: another device controls it"]
    let groups = names.prefix(count).enumerated().map { index, name -> RemoteRequestQuestion.Group in
        if index == 7 { return .init(title: name, rows: [.init(label: "Not shown", before: nil, after: "It has ended")]) }
        return .init(title: name, rows: [
            ("You can", access[index % access.count]), ("Says it runs", "/bin/zsh -lic claude"), ("Folder", "~/Developer/website"),
            ("Started", "Dec 27 at 2:02 PM, from this terminal"),
        ].map { .init(label: $0.0, before: nil, after: $0.1) })
    }
    let opened = min(count, 7)
    return RemoteRequestQuestionView(
        offer: RemoteRequestOffer(id: UUID(), serverName: "cameron", requester: "claude", question: RemoteRequestQuestion(
            sessionID: UUID(), title: "A program on cameron wants to show \(opened) terminals",
            rows: [.init(label: "Opens", before: nil, after: "In \(opened) new Panes to the right, one below the other"),
                   .init(label: "The program says", before: nil, after: "\(opened) agents wait for your approval")],
            groups: groups,
            note: "Closing a Pane doesn't end its terminal. Check what each one shows before you type a password or approve anything.",
            action: .allow, kind: .show(terminalIDs: Array(names.prefix(count))))),
        paneID: UUID()) { _ in }
}

#Preview("Show two terminals") { previewShowSeveral(2) }

#Preview("Show five terminals") { previewShowSeveral(5) }

#Preview("Show seven of eight terminals") { previewShowSeveral(8) }

#Preview("Show, longest command and reason") {
    previewShow("Type in it", command: String(repeating: "W", count: 99) + "\u{2026}" + String(repeating: "W", count: 99), reason: String(repeating: "please ", count: 28))
}
#endif
