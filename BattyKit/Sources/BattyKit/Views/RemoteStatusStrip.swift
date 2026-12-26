// RemoteStatusStrip.swift

import SwiftUI

/// One quiet line above a remote Tab's terminal while it isn't live. Text
/// only: actions live in the Tab chip's context menu.
struct RemoteStatusStrip: View {
    let text: String
    let paneID: UUID

    @Environment(\.themeChrome) private var themeChrome
    @Environment(\.spanningBackground) private var spanningBackground

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "network")
                .font(.system(size: 11))
            Text(text)
                .font(.system(size: 11))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .foregroundStyle(themeChrome?.chromeMutedForeground ?? Color.secondary)
        .padding(.horizontal, 10)
        .frame(height: 22)
        .background(themeChrome?.chromeBackground ?? WindowSeeThrough.chromeBacking(isSeeThrough: spanningBackground != nil, windowBackground: nil))
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("pane-status-strip.\(paneID)")
    }
}
