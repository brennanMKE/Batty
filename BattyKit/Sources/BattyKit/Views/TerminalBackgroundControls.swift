// TerminalBackgroundControls.swift

import SwiftUI

/// The controls every background level shares. It owns no import: Choose… opens
/// the images in the library, and the caller copies the pick into its own folder
/// and says what to show while it does.
struct TerminalBackgroundControls: View {
    let current: TerminalBackgroundSettings
    /// The name of an image that is chosen here but isn't on this Mac; empty
    /// when only that is known.
    var missingImage: String?
    let isImporting: Bool
    let message: String?
    let identifierPrefix: String
    let update: ((TerminalBackgroundSettings) -> TerminalBackgroundSettings) -> Void
    let images: BackgroundImagesModel
    let onPickedLibraryImage: (String) -> Void
    let onRemoveImage: () -> Void

    @State private var isChoosingImage = false

    var body: some View {
        imageRow
        imageOptions
        opacityRow(
            "Terminal Opacity",
            fieldLabel: String(localized: "Terminal Opacity Percent"),
            value: current.terminalOpacity,
            identifier: "\(identifierPrefix).terminal-opacity"
        ) { value in update { $0.withTerminalOpacity(value) } }
        Toggle("Include programs that paint their own background", isOn: Binding(
            get: { current.opacityAffectsCells },
            set: { value in update { $0.withOpacityAffectsCells(value) } }
        ))
        .disabled(current.terminalOpacity >= 1)
        .accessibilityIdentifier("\(identifierPrefix).opacity-cells")
    }

    private var imageRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Image")
                Spacer()
                if isImporting {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityIdentifier("\(identifierPrefix).importing")
                }
                Text(Self.imageText(path: current.imagePath, missing: missingImage))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("\(identifierPrefix).image-name")
                Button("Choose…") { isChoosingImage = true }
                    .accessibilityIdentifier("\(identifierPrefix).choose-image")
                Button("None", action: onRemoveImage)
                    .disabled(!hasImage && !isImporting)
                    .accessibilityIdentifier("\(identifierPrefix).no-image")
            }
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        // On this one view: a modifier on a multi-view container can apply to
        // each member, which would attach one sheet per row.
        .sheet(isPresented: $isChoosingImage) {
            BackgroundImagesView(
                model: images,
                current: current.imagePath,
                onPick: onPickedLibraryImage,
                onClose: { isChoosingImage = false }
            )
        }
    }

    private var imageOptions: some View {
        Group {
            Picker("Image Size", selection: Binding(
                get: { current.fit },
                set: { value in update { $0.withFit(value) } }
            )) {
                ForEach(BackgroundImageFit.allCases, id: \.self) { fit in
                    Text(fit.displayName).tag(fit)
                }
            }
            Picker("Position", selection: Binding(
                get: { current.position },
                set: { value in update { $0.withPosition(value) } }
            )) {
                ForEach(BackgroundImagePosition.allCases, id: \.self) { position in
                    Text(verbatim: position.displayName).tag(position)
                }
            }
            opacityRow(
                "Image Opacity",
                fieldLabel: String(localized: "Image Opacity Percent"),
                value: current.imageOpacity,
                identifier: "\(identifierPrefix).image-opacity"
            ) { value in update { $0.withImageOpacity(value) } }
        }
        .disabled(!hasImage)
    }

    /// The `0.05` step caps a full drag at 20 config updates per Tab, each of
    /// which costs the renderer. A typed value keeps its whole percent: only a
    /// drag lands on the grid. A stored value above 1 shows at the end of the
    /// track and isn't rewritten until a control changes it.
    private func opacityRow(
        _ title: LocalizedStringKey,
        fieldLabel: String,
        value: Double,
        identifier: String,
        set: @escaping (Double) -> Void
    ) -> some View {
        HStack {
            Text(title)
            Slider(
                value: Binding(
                    get: { min(value, 1) },
                    set: { set(($0 * 20).rounded() / 20) }
                ),
                in: 0...1,
                step: 0.05
            )
            .accessibilityIdentifier(identifier)
            .accessibilityLabel(title)
            OpacityPercentField(
                value: value,
                label: fieldLabel,
                identifier: "\(identifier)-field",
                onCommit: set
            )
            Text(verbatim: "%")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    private var hasImage: Bool { current.imagePath != nil || missingImage != nil }

    static func imageText(path: String?, missing: String?) -> String {
        if let missing {
            return missing.isEmpty
                ? String(localized: "Not on this Mac", comment: "Background controls: an image is chosen, but its file isn't on this Mac and its name isn't known")
                : String(localized: "\(missing) (not on this Mac)", comment: "Background controls: the chosen image's file isn't on this Mac; the argument is the image's name")
        }
        return path.map(Self.displayName(forPath:)) ?? String(localized: "None")
    }

    static func displayName(forPath path: String) -> String {
        ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }
}
