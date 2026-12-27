// PaneNoticeView.swift

import SwiftUI

/// What a notice over the terminal says. The command is apart, because cut short it can still be
/// a valid command that does something else.
nonisolated struct PaneNotice: Equatable {
    let message: String
    var command: String?
    /// Nil for the usual limit.
    var lineLimit: Int?

    var text: String { command.map { "\(message) \($0)" } ?? message }
}

/// A short text over the terminal. It takes no input, and its background
/// is a plain fill: a material can add an AppKit view above the terminal.
struct PaneNoticeView: View {
    let notice: PaneNotice
    let paneID: UUID

    @Environment(\.themeChrome) private var themeChrome

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(notice.message)
                .lineLimit(notice.lineLimit ?? (notice.command == nil ? 2 : 5))
                .truncationMode(.tail)
            if let command = notice.command {
                // The joiners keep a line from ending between a dash and its option's name.
                Text(command.replacingOccurrences(of: "-", with: "-\u{2060}"))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(themeChrome?.chromeForeground ?? Color.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(themeChrome?.chromeBackground ?? Color(nsColor: .windowBackgroundColor), in: shape)
        .overlay { shape.strokeBorder(themeChrome?.divider ?? Color(nsColor: .separatorColor)) }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(notice.text)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("pane-notice.\(paneID)")
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 5) }
}
