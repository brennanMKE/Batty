// StoragePaneView.swift

import SwiftUI

/// The Storage Pane (`docs/design/storage-view.md`): this Mac's volumes with
/// their used and free space. It shows `content.snapshot` and has no state,
/// timer or read of its own.
struct StoragePaneView: View {
    @Environment(\.themeChrome) private var themeChrome

    let content: StoragePaneContent

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                if content.snapshot.sampledAt == nil {
                    reading
                } else {
                    let volumes = content.snapshot.volumes
                    let internalVolumes = volumes.filter { $0.kind == .internal }
                    let externalVolumes = volumes.filter { $0.kind != .internal }
                    if !internalVolumes.isEmpty {
                        group(String(localized: "Internal", comment: "Storage view: group of volumes"), internalVolumes, all: volumes)
                    }
                    group(String(localized: "External", comment: "Storage view: group of volumes"), externalVolumes, all: volumes)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("storage-pane")
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            header(showsInterval: true)
            header(showsInterval: false)
        }
    }

    private func header(showsInterval: Bool) -> some View {
        HStack(spacing: 8) {
            Text("This Mac", comment: "Storage view: whose volumes these are")
                .font(.callout.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 8)
            if showsInterval {
                Text("Refreshing every 10s", comment: "Storage view: header")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Button {
                Task { await content.refreshNow() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Refresh now", comment: "Storage view: refresh button help"))
            .accessibilityLabel(String(localized: "Refresh now", comment: "Storage view: refresh button help"))
            .accessibilityIdentifier("storage-refresh-button")
        }
    }

    private var reading: some View {
        VStack(spacing: 8) {
            ProgressView()
            Text("Reading volumes\u{2026}", comment: "Storage view: before the first read")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 160)
        .accessibilityIdentifier("storage-waiting")
    }

    private func group(_ title: String, _ volumes: [StorageVolume], all: [StorageVolume]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.localizedUppercase)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityAddTraits(.isHeader)
            if volumes.isEmpty {
                Text("No external volumes", comment: "Storage view: empty group")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("storage-no-external")
            }
            ForEach(volumes) { volume in
                StorageVolumeRow(
                    volume: volume,
                    sharingWith: StorageVolumeMapping.sharingSpace(with: volume, in: all),
                    accent: themeChrome?.palette.accent ?? .accentColor
                )
            }
        }
    }
}

private struct StorageVolumeRow: View {
    let volume: StorageVolume
    let sharingWith: [String]
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                titleLine(showsBadges: true)
                VStack(alignment: .leading, spacing: 2) {
                    titleLine(showsBadges: false)
                    badges
                }
            }
            switch volume.state {
            case .ok:
                bar
                caption(StorageFormatting.free(volume))
                if let purgeable = StorageFormatting.purgeable(volume) { caption(purgeable) }
            case .checking:
                caption(StorageFormatting.checking)
            case .notResponding:
                caption(StorageFormatting.notResponding)
            }
            if let shared = StorageFormatting.sharedSpace(sharingWith) { caption(shared) }
        }
        .contentShape(Rectangle())
        .help(volume.mountPath)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(StorageFormatting.accessibilityText(volume, sharingWith: sharingWith))
        .accessibilityIdentifier("storage-volume.\(volume.id)")
    }

    private func titleLine(showsBadges: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: glyph)
                .foregroundStyle(.secondary)
            Text(volume.name)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            if showsBadges { badges }
            Spacer(minLength: 4)
            if volume.state == .ok {
                mark
                Text(StorageFormatting.percentUsed(volume))
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    private var badges: some View {
        Text(StorageFormatting.badges(volume).joined(separator: " \u{00B7} "))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var glyph: String {
        switch volume.kind {
        case .internal: "internaldrive"
        case .external: "externaldrive"
        case .diskImage: "opticaldiscdrive"
        case .network: "externaldrive.connected.to.line.below"
        }
    }

    @ViewBuilder
    private var mark: some View {
        if let text = StorageFormatting.level(volume.level) {
            Image(systemName: volume.level == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(fill)
                .help(text)
        }
    }

    private var fill: Color {
        switch volume.level {
        case .normal: accent
        case .nearlyFull: .orange
        case .critical: .red
        }
    }

    /// Purgeable space is used, but lighter, at the end of the used part.
    private var bar: some View {
        GeometryReader { proxy in
            let total = Double(max(volume.totalBytes, 1))
            let purgeable = Double(volume.purgeableBytes ?? 0) / total
            HStack(spacing: 0) {
                Rectangle().fill(fill)
                    .frame(width: proxy.size.width * max(0, volume.usedFraction - purgeable))
                Rectangle().fill(fill.opacity(0.4))
                    .frame(width: proxy.size.width * purgeable)
            }
        }
        .frame(height: 8)
        .background(Color.primary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}
