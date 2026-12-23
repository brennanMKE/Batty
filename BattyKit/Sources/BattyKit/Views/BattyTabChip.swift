// BattyTabChip.swift

import SwiftUI

/// Tab chip used inside `SlidingTabBar`. Mirrors `DefaultTabChip`'s
/// look (unseen dot, active highlight, hover-or-active close button)
/// but **does not** use `.fixedSize(horizontal: true)` on the title
/// text, so the chip respects an outer `.frame(maxWidth:)` constraint.
/// Middle-truncation kicks in inside the chip when the parent's
/// allocated width is narrower than the natural text width.
///
/// The chip is one accessibility element. `SlidingTabBar` combines each
/// chip's descendants into one element, which joins their identifiers and
/// values: a chip with a menu and a close button would become
/// `tab-chip.X-tab-chip.X-tab-chip.X`. So what the glyph, dot, menu and
/// buttons show goes into the chip's label, value and actions instead.
public struct BattyTabChip: View {
    /// A remote Tab's state glyph; the server is named only in `help`.
    public struct RemoteIndicator: Equatable, Sendable {
        public enum Tint: Equatable, Sendable {
            case secondary
            /// The startup-command warning's orange: can't connect.
            case warning
        }

        public var systemImage: String
        public var dimmed: Bool
        /// The glyph turns slowly (static with Reduce Motion).
        public var rotates: Bool
        public var titleDimmed: Bool
        public var tint: Tint
        /// Tooltip and accessibility label, naming the server at every width.
        public var help: String
        /// The close button's tooltip while the terminal keeps running.
        public var closeHelp: String?

        public init(systemImage: String, dimmed: Bool, rotates: Bool = false, titleDimmed: Bool = false,
                    tint: Tint = .secondary, help: String = "", closeHelp: String? = nil) {
            self.systemImage = systemImage
            self.dimmed = dimmed
            self.rotates = rotates
            self.titleDimmed = titleDimmed
            self.tint = tint
            self.help = help
            self.closeHelp = closeHelp
        }
    }

    private let title: String
    private let isActive: Bool
    private let isPaneFocused: Bool
    private let hasUnseen: Bool
    private let onClose: (() -> Void)?
    private let startupWaiting: StartupCommandWaiting?
    private let onRunStartupCommand: (() -> Void)?
    private let onDismissStartupCommand: (() -> Void)?
    private let startupNotRun: StartupCommandNotRun?
    private let onCopyStartupNotRun: (() -> Void)?
    private let onDismissStartupNotRun: (() -> Void)?
    private let remoteIndicator: RemoteIndicator?
    /// Each change pulses the remote glyph once.
    private let glyphPulse: Int
    /// Shows the one-time read-only callout under the chip.
    private let readOnlyHint: Bool
    /// Says that a program is asking; the bubble's tooltip.
    private let requestHelp: String?
    /// Set while a request waits: the glyph gives its place to a bubble that opens the question.
    private let onReviewRequest: (() -> Void)?

    static let readOnlyHintText = "Read-only. Control-click the Tab to take control."

    @Environment(\.themeChrome) private var themeChrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    private var showsUnseenDot: Bool { hasUnseen && !isActive }

    private var showsActiveAccent: Bool { isActive && isPaneFocused }

    public init(
        title: String,
        isActive: Bool,
        isPaneFocused: Bool = true,
        hasUnseen: Bool = false,
        onClose: (() -> Void)? = nil,
        startupWaiting: StartupCommandWaiting? = nil,
        onRunStartupCommand: (() -> Void)? = nil,
        onDismissStartupCommand: (() -> Void)? = nil,
        startupNotRun: StartupCommandNotRun? = nil,
        onCopyStartupNotRun: (() -> Void)? = nil,
        onDismissStartupNotRun: (() -> Void)? = nil,
        remoteIndicator: RemoteIndicator? = nil,
        glyphPulse: Int = 0,
        readOnlyHint: Bool = false,
        requestHelp: String? = nil,
        onReviewRequest: (() -> Void)? = nil
    ) {
        self.requestHelp = requestHelp
        self.onReviewRequest = onReviewRequest
        self.remoteIndicator = remoteIndicator
        self.glyphPulse = glyphPulse
        self.readOnlyHint = readOnlyHint
        self.title = title
        self.isActive = isActive
        self.isPaneFocused = isPaneFocused
        self.hasUnseen = hasUnseen
        self.onClose = onClose
        self.startupWaiting = startupWaiting
        self.onRunStartupCommand = onRunStartupCommand
        self.onDismissStartupCommand = onDismissStartupCommand
        self.startupNotRun = startupNotRun
        self.onCopyStartupNotRun = onCopyStartupNotRun
        self.onDismissStartupNotRun = onDismissStartupNotRun
    }

    /// What the glyph's pulse animates; at rest it changes nothing.
    struct GlyphPulse {
        var scale: Double = 1
        var tint: Double = 0
    }

    /// Hangs below the chip without taking part in layout, clicks or focus.
    @ViewBuilder
    private var readOnlyHintCallout: some View {
        if readOnlyHint {
            Text(Self.readOnlyHintText)
                .font(.system(size: 11))
                .foregroundStyle(primaryColor)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                .alignmentGuide(.bottom) { dimensions in dimensions[.top] - 4 }
                .allowsHitTesting(false)
        }
    }

    static let startupWaitingFolderNote = "Batty doesn\u{2019}t know which folder the shell is in"
    static let startupWaitingHelp = "Startup command not run \u{2014} the shell didn\u{2019}t report it was ready"

    /// A menu rather than a popover or sheet: it shows the pending command
    /// without opening a window or moving first responder off the terminal.
    @ViewBuilder
    private func startupWaitingIndicator(_ waiting: StartupCommandWaiting) -> some View {
        startupIndicator(help: Self.startupWaitingHelp) {
            Text(waiting.command)
            Text(Self.startupWaitingFolderNote)
            Divider()
            Button("Run Now") { onRunStartupCommand?() }
            Button("Dismiss") { onDismissStartupCommand?() }
        }
    }

    /// Offers no Run Now: the shell isn't in the command's folder.
    private func startupNotRunIndicator(_ notRun: StartupCommandNotRun) -> some View {
        startupIndicator(help: notRun.help) {
            Text(notRun.help)
            Text(notRun.command)
            Divider()
            Button("Copy Startup Command") { onCopyStartupNotRun?() }
            Button("Dismiss") { onDismissStartupNotRun?() }
        }
    }

    private func startupIndicator(help: String, @ViewBuilder items: () -> some View) -> some View {
        Menu {
            items()
        } label: {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.orange)
                .frame(width: 14, height: 14)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(help)
    }

    static func accessibilityLabel(title: String, remoteHelp: String?, requestHelp: String? = nil, isStartupWaiting: Bool, startupNotRunHelp: String? = nil, showsReadOnlyHint: Bool) -> String {
        var parts = [remoteHelp.flatMap { $0.isEmpty ? nil : $0 } ?? title]
        if let requestHelp { parts.append(requestHelp) }
        if isStartupWaiting { parts.append(startupWaitingHelp) }
        if let startupNotRunHelp { parts.append(startupNotRunHelp) }
        if showsReadOnlyHint { parts.append(readOnlyHintText) }
        return parts.joined(separator: ", ")
    }

    static func accessibilityValue(isActive: Bool, showsUnseenDot: Bool) -> String {
        (isActive ? "active" : "inactive") + (showsUnseenDot ? ", unseen bells" : "")
    }

    @ViewBuilder
    private var chipAccessibilityActions: some View {
        if let onReviewRequest {
            Button("Review Request\u{2026}", action: onReviewRequest)
        }
        if let onClose {
            Button("Close Tab", action: onClose)
        }
        if startupWaiting != nil {
            Button("Run Startup Command Now") { onRunStartupCommand?() }
            Button("Dismiss Startup Command") { onDismissStartupCommand?() }
        }
        if startupNotRun != nil {
            Button("Copy Startup Command") { onCopyStartupNotRun?() }
            Button("Dismiss Startup Command Warning") { onDismissStartupNotRun?() }
        }
    }

    /// In the remote glyph's place, because a narrow chip has no room for one more icon. Only a
    /// Tab that controls its terminal can have a request, so the glyph it hides says nothing.
    private func requestMark(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "questionmark.bubble.fill")
                .font(.system(size: 12))
                .foregroundStyle(accentColor)
                .frame(width: 14, height: 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(OptionalHelp(text: requestHelp))
    }

    private var accentColor: Color { themeChrome?.accent ?? Color.accentColor }
    private var primaryColor: Color { themeChrome?.chromeForeground ?? Color.primary }
    private var secondaryColor: Color { themeChrome?.chromeMutedForeground ?? Color.secondary }

    private var chipFill: Color {
        if showsActiveAccent {
            return accentColor.opacity(0.18)
        }
        if isActive {
            return themeChrome?.tabActiveFill ?? Color.gray.opacity(0.22)
        }
        return themeChrome?.tabInactiveFill ?? Color.gray.opacity(0.12)
    }

    private var chipStroke: Color {
        if showsActiveAccent {
            return accentColor
        }
        if isActive {
            return themeChrome?.tabActiveStroke ?? Color.gray.opacity(0.45)
        }
        return themeChrome?.tabInactiveStroke ?? Color.gray.opacity(0.25)
    }

    private var titleText: some View {
        Text(title)
            .font(.system(size: 12, weight: isActive ? .semibold : .regular))
            .foregroundStyle(primaryColor)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    public var body: some View {
        HStack(spacing: 6) {
            ZStack {
                if showsUnseenDot {
                    Circle()
                        .fill(accentColor)
                        .frame(width: 6, height: 6)
                } else {
                    Color.clear.frame(width: 6, height: 6)
                }
            }

            if let remoteIndicator {
                if let onReviewRequest {
                    requestMark(onReviewRequest)
                } else {
                    Image(systemName: remoteIndicator.systemImage)
                        .font(.system(size: 12))
                        .foregroundStyle(remoteIndicator.tint == .warning ? Color.orange : secondaryColor)
                        .opacity(remoteIndicator.dimmed ? 0.5 : 1)
                        .symbolEffect(.rotate, options: .repeat(.continuous).speed(0.5), isActive: remoteIndicator.rotates && !reduceMotion)
                        .keyframeAnimator(initialValue: GlyphPulse(), trigger: glyphPulse) { content, pulse in
                            content
                                .scaleEffect(reduceMotion ? 1 : pulse.scale)
                                .shadow(color: accentColor.opacity(pulse.tint), radius: 3)
                        } keyframes: { _ in
                            KeyframeTrack(\.scale) {
                                CubicKeyframe(1.15, duration: 0.2)
                                CubicKeyframe(1, duration: 0.4)
                            }
                            KeyframeTrack(\.tint) {
                                CubicKeyframe(1, duration: 0.2)
                                CubicKeyframe(0, duration: 0.4)
                            }
                        }
                }
                titleText
                    .opacity(remoteIndicator.titleDimmed ? 0.55 : 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                titleText
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let startupWaiting {
                startupWaitingIndicator(startupWaiting)
            } else if let startupNotRun {
                startupNotRunIndicator(startupNotRun)
            }

            if let onClose {
                ZStack {
                    if isHovered || isActive {
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(secondaryColor)
                                .frame(width: 14, height: 14)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .modifier(OptionalHelp(text: remoteIndicator?.closeHelp))
                    } else {
                        Color.clear.frame(width: 14, height: 14)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(chipFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(chipStroke, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .overlay(alignment: .bottomLeading) { readOnlyHintCallout }
        .modifier(OptionalHelp(text: remoteIndicator?.help))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(
            title: title,
            remoteHelp: remoteIndicator?.help,
            requestHelp: onReviewRequest == nil ? nil : requestHelp,
            isStartupWaiting: startupWaiting != nil,
            startupNotRunHelp: startupNotRun?.help,
            showsReadOnlyHint: readOnlyHint
        ))
        .accessibilityValue(Self.accessibilityValue(isActive: isActive, showsUnseenDot: showsUnseenDot))
        .accessibilityActions { chipAccessibilityActions }
    }
}

private struct OptionalHelp: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        if let text, !text.isEmpty { content.help(text) } else { content }
    }
}
