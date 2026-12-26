// SessionBackdrop.swift

import AppKit
import SwiftUI

extension EnvironmentValues {
    /// The picture this Session draws behind its Panes, `nil` without one. Set
    /// once per Session, so a Pane reads one value.
    @Entry var spanningBackground: SpanningBackground?
    /// Whether this view Pane lets the Session's picture through, so its content
    /// leaves out solid backgrounds of its own.
    @Entry var viewShowsPicture = false
}

/// What a view Pane paints behind its content. Without a picture, or with the
/// Mac's Reduce Transparency on, it is solid as it always was: a clear one looks
/// as if it didn't fill its region (#0334).
nonisolated struct ViewPaneFill: Equatable {
    let opacity: Double
    let showsPicture: Bool

    init(spanning: SpanningBackground?, reduceTransparency: Bool) {
        showsPicture = spanning != nil && !reduceTransparency
        opacity = showsPicture ? spanning?.viewFillOpacity ?? 1 : 1
    }
}

/// Hands a Session's picture to its Panes. The only view above them that reads
/// it, so a change doesn't re-evaluate `SessionDetailView`.
struct SpanningBackgroundScope: ViewModifier {
    let session: SessionRuntime

    func body(content: Content) -> some View {
        content.environment(\.spanningBackground, session.spanningBackground)
    }
}

/// The selected Session's background image, once, behind the terminal host.
struct SessionBackdrop: View {
    let windowRuntime: WindowRuntime
    @Environment(\.themeChrome) private var themeChrome
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let session = windowRuntime.selectedSession, let picture = session.spanningPicture, let spanning = session.spanningBackground {
            SpanningPictureLayer(
                picture: picture,
                spanning: spanning,
                color: themeChrome?.windowBackground ?? Self.unthemedColor(isDark: colorScheme == .dark)
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.identity)
        }
    }

    /// The background of `TerminalTheme.default`, which a terminal without a
    /// Theme gets.
    static func unthemedColor(isDark: Bool) -> Color {
        isDark ? Color(.sRGB, red: 0x21 / 255, green: 0x21 / 255, blue: 0x21 / 255) : Color(.sRGB, red: 0xF7 / 255, green: 0xF7 / 255, blue: 0xF7 / 255)
    }
}

private struct SpanningPictureLayer: NSViewRepresentable {
    let picture: SpanningPicture
    let spanning: SpanningBackground
    let color: Color

    func makeNSView(context: Context) -> SpanningPictureView { SpanningPictureView() }

    func updateNSView(_ view: SpanningPictureView, context: Context) {
        view.show(picture, spanning: spanning, color: NSColor(color))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SpanningPictureView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
}

/// A resize only moves the picture's layer, so it costs no drawing. Takes no
/// clicks, drops or focus: they belong to the terminals in front of it (#0143).
final class SpanningPictureView: NSView {
    private let group = CALayer()
    private let pictureLayer = CALayer()
    private var picture: SpanningPicture?
    private var spanning: SpanningBackground?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        group.allowsGroupOpacity = true
        group.addSublayer(pictureLayer)
        layer?.addSublayer(group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ picture: SpanningPicture, spanning: SpanningBackground, color: NSColor) {
        withoutAnimation {
            if self.picture !== picture { pictureLayer.contents = picture.surface }
            self.picture = picture
            self.spanning = spanning
            group.opacity = Float(spanning.layerOpacity)
            group.backgroundColor = color.withAlphaComponent(spanning.colorOpacity).cgColor
            pictureLayer.opacity = Float(spanning.pictureOpacity)
            place()
        }
    }

    override func layout() {
        super.layout()
        withoutAnimation { place() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        withoutAnimation { place() }
    }

    private func place() {
        group.frame = bounds
        guard let picture, let spanning else { return }
        let rect = SpanningBackground.pictureRect(
            pixelSize: picture.pixelSize, in: bounds.size, fit: spanning.fit, position: spanning.position,
            scale: window?.backingScaleFactor ?? 1
        )
        pictureLayer.frame = CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width, height: rect.height)
    }

    private func withoutAnimation(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}
