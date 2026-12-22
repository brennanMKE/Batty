// PaneNoticeView.swift

import SwiftUI

/// One short line over the terminal. It takes no input, and its background
/// is a plain fill: a material can add an AppKit view above the terminal.
struct PaneNoticeView: View {
    let text: String
    let paneID: UUID

    @Environment(\.themeChrome) private var themeChrome

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .lineLimit(1)
            .truncationMode(.middle)
            .foregroundStyle(themeChrome?.chromeForeground ?? Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(themeChrome?.chromeBackground ?? Color(nsColor: .windowBackgroundColor), in: shape)
            .overlay { shape.strokeBorder(themeChrome?.divider ?? Color(nsColor: .separatorColor)) }
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier("pane-notice.\(paneID)")
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 5) }
}
