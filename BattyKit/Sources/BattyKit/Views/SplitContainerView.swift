// SplitContainerView.swift

import SwiftUI

private struct EnvironmentPaneAllottedSizeKey: EnvironmentKey {
    static let defaultValue: CGSize? = nil
}

extension EnvironmentValues {
    /// The exact width/height `SplitLayout.placeSubviews` allotted to this
    /// branch of the split tree. Set by `DraggableSplitView` from a
    /// `GeometryReader`-measured size (never from a child's own reported
    /// frame), and read by `PaneView` to clamp its own frame before
    /// `.overlay` and `.clipped()` run.
    ///
    /// Why this exists (#0261): when a pane is narrower than its content's
    /// minimum width (a view Pane's body; before `PaneTabStrip`, also the
    /// Tab bar), `PaneView`'s outer `VStack` reports an ideal size *wider*
    /// than what `SplitLayout` proposed, because SwiftUI containers
    /// propagate a refusing child's ideal size upward rather than clamping
    /// to the proposal. `SplitLayout`'s divider and
    /// the next pane are still placed at the originally-computed position,
    /// unaware of the overflow, so the two disagree. `PaneView`'s focus
    /// highlight (and the bell-flash / drag-hover / swap-target overlays
    /// that share its shape) are plain `.overlay`s, which track whatever
    /// frame `PaneView` actually renders at — so they inherited the
    /// oversized frame and drew past the true divider position. Reading
    /// the allotted size here and applying it as a hard `.frame(width:
    /// height:)` before `.clipped()`/`.overlay()` forces `PaneView` back
    /// to the size `SplitLayout` actually gave it; any content
    /// that still doesn't fit is clipped instead of bleeding into the
    /// neighboring pane.
    var paneAllottedSize: CGSize? {
        get { self[EnvironmentPaneAllottedSizeKey.self] }
        set { self[EnvironmentPaneAllottedSizeKey.self] = newValue }
    }
}

/// A frame and the `SplitTree.arrangement` its view was made with: what a
/// Pane's views give `onGeometryChange` to watch. That calls its action only
/// when the value of its own view instance changes, and SwiftUI can take an
/// animated change back by reviving the instance it had replaced. Its frame is
/// then the one it reported last, although another instance has reported since;
/// the number makes it report again (#1319).
nonisolated struct ArrangedFrame: Equatable, Sendable {
    var frame: CGRect
    var arrangement: Int
}

public struct SplitContainerView: View {
    @Bindable public var tree: SplitTree
    @Environment(\.paneWindowCorners) private var windowCorners

    public init(tree: SplitTree) {
        self.tree = tree
    }

    public var body: some View {
        SplitNodeView(tree: tree, node: tree.root, arrangement: tree.arrangement, windowCorners: windowCorners)
    }
}

private struct SplitNodeView: View {
    @Bindable var tree: SplitTree
    let node: SplitTreeNode
    /// Handed down, not read from `tree` here or below: a view that is leaving
    /// must keep the number it was made with.
    let arrangement: Int
    let windowCorners: WindowCorners

    var body: AnyView {
        switch node {
        case .leaf(let pane):
            // Hidden leaf: zero-size placeholder. The surface stays alive in
            // TerminalHostStore: hidePane marked its Tabs not shown, so the
            // AppTerminalView stays in the host with isHidden = true (#0256).
            if pane.isHidden {
                return AnyView(Color.clear.frame(width: 0, height: 0))
            }
            return AnyView(PaneView(pane: pane, tree: tree, arrangement: arrangement).environment(\.paneWindowCorners, windowCorners))

        case let .split(id, direction, ratio, left, right):
            // If one arm is entirely hidden, give the visible arm 100% with
            // no divider. The stored `ratio` isn't read: it holds the size
            // the hidden arm gets when it is shown again.
            if left.isEntirelyHidden {
                return AnyView(SplitNodeView(tree: tree, node: right, arrangement: arrangement, windowCorners: windowCorners))
            }
            if right.isEntirelyHidden {
                return AnyView(SplitNodeView(tree: tree, node: left, arrangement: arrangement, windowCorners: windowCorners))
            }
            return AnyView(
                DraggableSplitView(
                    direction: direction,
                    ratio: ratio,
                    onRatioChange: { newRatio in
                        tree.updateRatio(forSplitID: id, to: newRatio)
                    },
                    leftContent: { SplitNodeView(tree: tree, node: left, arrangement: arrangement, windowCorners: windowCorners.firstChild(of: direction)) },
                    rightContent: { SplitNodeView(tree: tree, node: right, arrangement: arrangement, windowCorners: windowCorners.secondChild(of: direction)) }
                )
            )
        }
    }
}

/// Pure math for turning a divider drag into a new split ratio. Factored out
/// of `DraggableSplitView` so it can be unit tested without constructing a
/// `DragGesture.Value` (SwiftUI gives that type no public initializer).
///
/// #0338: the drag must be measured in a coordinate space that does not move
/// as a consequence of the drag itself. `startLocation`/`currentLocation` are
/// expected to already be expressed in such a space (a `.named` space rooted
/// at the container `GeometryReader`, not the divider's own `.local` space —
/// the divider moves every time `onRatioChange` repositions it, which made
/// `.local`-measured translation collapse back toward zero each frame and
/// produced the reported jitter/snap-back).
enum SplitDividerMath {
    static func ratio(
        direction: SplitDirection,
        startRatio: Double,
        startLocation: CGPoint,
        currentLocation: CGPoint,
        containerLength: CGFloat
    ) -> Double {
        guard containerLength > 0 else { return startRatio }
        let delta = direction == .horizontal
            ? currentLocation.x - startLocation.x
            : currentLocation.y - startLocation.y
        return startRatio + Double(delta) / Double(containerLength)
    }
}

private struct DraggableSplitView<Left: View, Right: View>: View {
    let direction: SplitDirection
    let ratio: SplitRatio
    let onRatioChange: (Double) -> Void
    @ViewBuilder let leftContent: () -> Left
    @ViewBuilder let rightContent: () -> Right

    @Environment(\.themeChrome) private var themeChrome
    @Environment(\.windowIsSeeThrough) private var windowIsSeeThrough
    @Environment(\.spanningBackground) private var spanningBackground
    @Environment(\.colorScheme) private var colorScheme
    @State private var dragStartRatio: Double?
    @State private var containerLength: CGFloat = 0
    // Identifies this instance's stable coordinate space (rooted at the
    // GeometryReader below, whose frame is fixed by the *parent* split's
    // layout and does not move as this divider's own ratio changes). One
    // per `DraggableSplitView` identity so nested/sibling splits never
    // collide on the same name — see `SplitDividerMath` doc comment.
    @State private var dividerCoordinateSpaceID = UUID()

    private static var dividerThickness: CGFloat { 4 }

    /// The size `SplitLayout.placeSubviews` will allot to a child, given
    /// this container's own current size. Computed synchronously from a
    /// `GeometryReader` (not from a child's self-reported frame) so it
    /// can't be corrupted by a child that refuses to shrink — see
    /// ``EnvironmentValues/paneAllottedSize`` for why this exists (#0261).
    private func allottedSize(containerSize: CGSize, main: CGFloat) -> CGSize? {
        let crossLength = direction == .horizontal ? containerSize.height : containerSize.width
        guard main > 0, crossLength > 0 else { return nil }
        return direction == .horizontal
            ? CGSize(width: main, height: crossLength)
            : CGSize(width: crossLength, height: main)
    }

    /// A single visible themed divider painted uniformly along its full
    /// length — this is the pre-#0135 design (intentionally-visible
    /// macOS-style split separator), with the system separator color
    /// swapped for a themed one when a theme is active. Rounds 3-7 of
    /// #0135 tried to make this divider invisible by splitting it into
    /// chrome and body regions, but the SwiftUI↔libghostty rendering
    /// boundary meant the divider could never truly blend. Going back
    /// to a visible divider eliminates the seam by making it intentional.
    private var dividerColor: Color {
        themeChrome?.divider ?? Color(nsColor: .separatorColor)
    }

    var body: some View {
        GeometryReader { proxy in
            let totalLength = direction == .horizontal ? proxy.size.width : proxy.size.height
            let currentRatio = ratio.value
            let usable = max(0, totalLength - Self.dividerThickness)
            let leftLength = max(0, usable * currentRatio)
            let rightLength = max(0, usable - leftLength)

            SplitLayout(direction: direction, ratio: currentRatio, dividerThickness: Self.dividerThickness) {
                leftContent()
                    .environment(\.paneAllottedSize, allottedSize(containerSize: proxy.size, main: leftLength))
                divider
                rightContent()
                    .environment(\.paneAllottedSize, allottedSize(containerSize: proxy.size, main: rightLength))
            }
        }
        // Roots the `.named` coordinate space the divider's drag gesture
        // measures in (#0338). This `GeometryReader`'s own frame is set by
        // the *parent* split's layout, not by `ratio` above, so it stays
        // fixed for the whole drag — unlike the divider `Rectangle`, which
        // `SplitLayout` repositions on every `onRatioChange`.
        .coordinateSpace(.named(dividerCoordinateSpaceID))
        // `onGeometryChange(for:of:action:)`'s `of:` transform is
        // `@escaping @Sendable` — SwiftUI documents it as a pure,
        // possibly-off-main-actor computation of a value from the proxy.
        // Referencing `direction` via an implicit `self.direction` here
        // would capture `self` (this view's generic `Left`/`Right` type
        // parameters aren't `Sendable`), which is what the warning flags.
        // `direction` itself is a plain `Sendable` enum, so binding it to
        // a local before the closure captures only that value, matching
        // what the API actually needs and requires.
        .onGeometryChange(for: CGFloat.self, of: { [direction] in
            direction == .horizontal ? $0.size.width : $0.size.height
        }) {
            containerLength = $0
        }
    }

    @ViewBuilder
    private var divider: some View {
        Rectangle()
            .fill(dividerColor)
            // Divider colors are translucent, and would show the desktop.
            .background(WindowSeeThrough.dividerBacking(
                isSeeThrough: windowIsSeeThrough,
                spanning: spanningBackground,
                windowBackground: themeChrome?.windowBackground,
                isDark: colorScheme == .dark
            ))
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering {
                    if direction == .horizontal {
                        NSCursor.resizeLeftRight.push()
                    } else {
                        NSCursor.resizeUpDown.push()
                    }
                } else {
                    NSCursor.pop()
                }
            }
            .gesture(
                // #0338: measured in the container's stable `.named` space,
                // not `.local` (the divider's own space, which moves every
                // time `onRatioChange` repositions the divider — see
                // `SplitDividerMath`'s doc comment for the mechanism).
                DragGesture(minimumDistance: 0, coordinateSpace: .named(dividerCoordinateSpaceID))
                    .onChanged { value in
                        guard containerLength > 0 else { return }
                        let startRatio = dragStartRatio ?? ratio.value
                        if dragStartRatio == nil { dragStartRatio = startRatio }
                        let newRatio = SplitDividerMath.ratio(
                            direction: direction,
                            startRatio: startRatio,
                            startLocation: value.startLocation,
                            currentLocation: value.location,
                            containerLength: containerLength
                        )
                        onRatioChange(newRatio)
                    }
                    .onEnded { _ in
                        dragStartRatio = nil
                    }
            )
    }
}

private struct SplitLayout: Layout {
    let direction: SplitDirection
    let ratio: Double
    let dividerThickness: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let totalLength = direction == .horizontal ? bounds.width : bounds.height
        let crossLength = direction == .horizontal ? bounds.height : bounds.width
        let usable = max(0, totalLength - dividerThickness)
        let leftLength = max(0, usable * ratio)
        let rightLength = max(0, usable - leftLength)

        switch direction {
        case .horizontal:
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                proposal: ProposedViewSize(width: leftLength, height: crossLength)
            )
            subviews[1].place(
                at: CGPoint(x: bounds.minX + leftLength, y: bounds.minY),
                proposal: ProposedViewSize(width: dividerThickness, height: crossLength)
            )
            subviews[2].place(
                at: CGPoint(x: bounds.minX + leftLength + dividerThickness, y: bounds.minY),
                proposal: ProposedViewSize(width: rightLength, height: crossLength)
            )
        case .vertical:
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                proposal: ProposedViewSize(width: crossLength, height: leftLength)
            )
            subviews[1].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + leftLength),
                proposal: ProposedViewSize(width: crossLength, height: dividerThickness)
            )
            subviews[2].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + leftLength + dividerThickness),
                proposal: ProposedViewSize(width: crossLength, height: rightLength)
            )
        }
    }
}
