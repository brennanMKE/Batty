// RemoteLinkOfferView.swift

import SwiftUI

/// Asks whether to open a link a program on a remote server wants opened
/// on this Mac. Shown in a popover on the requesting Tab's chip.
struct RemoteLinkOfferView: View {
    let offer: RemoteLinkOffer
    let paneID: UUID
    let onResolve: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("A program on \(offer.serverName) wants to open this link on this Mac:")
                .fixedSize(horizontal: false, vertical: true)
            Text(offer.displayString)
                .font(.body.monospaced())
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(offer.url.absoluteString)
                .accessibilityValue(offer.url.absoluteString)
            HStack {
                Spacer()
                Button("Don't Open") { onResolve(false) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("remote-link-offer.\(paneID).decline")
                // The question opens by itself, often while the user is typing
                // in the terminal, so no key may open the link: no shortcut,
                // and no focus for Space to press.
                Button("Open") { onResolve(true) }
                    .focusable(false)
                    .accessibilityIdentifier("remote-link-offer.\(paneID).open")
            }
            Text("Change this for \(offer.serverName) in Settings \u{2192} Remote Terminals.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 340)
        // Without a container the identifier replaces those of the controls inside.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-link-offer.\(paneID)")
    }
}
