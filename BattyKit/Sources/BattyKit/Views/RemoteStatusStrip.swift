// RemoteStatusStrip.swift

import SwiftUI

/// One quiet line above a remote Tab's terminal while it isn't live. Text
/// only: actions live in the Tab chip's context menu. With `showsAll` it takes
/// as many lines as it needs, which resizes the terminal, so never in a live Tab.
struct RemoteStatusStrip: View {
    let text: String
    let paneID: UUID
    var showsAll = false
    /// The tooltip.
    var detail: String?

    @Environment(\.themeChrome) private var themeChrome
    @Environment(\.spanningBackground) private var spanningBackground

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "network")
                .font(.system(size: 11))
            Text(text)
                .font(.system(size: 11))
                .lineLimit(showsAll ? nil : 1)
                .fixedSize(horizontal: false, vertical: showsAll)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .foregroundStyle(themeChrome?.chromeMutedForeground ?? Color.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, showsAll ? 4 : 0)
        .frame(minHeight: 22, maxHeight: showsAll ? nil : 22)
        .background(themeChrome?.chromeBackground ?? WindowSeeThrough.chromeBacking(isSeeThrough: spanningBackground != nil, windowBackground: nil))
        .help(detail ?? "")
        .allowsHitTesting(detail != nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityHint(detail ?? "")
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("pane-status-strip.\(paneID)")
    }
}
