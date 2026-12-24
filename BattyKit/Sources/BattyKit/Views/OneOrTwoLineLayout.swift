// OneOrTwoLineLayout.swift

import SwiftUI

/// One row of controls that becomes two when it is too narrow: the second
/// child goes beside the first when both fit at their ideal widths, else on a
/// line of its own. A field's text doesn't change its ideal width, so nothing
/// moves while the user types.
/// Not `ViewThatFits`, which holds a copy of the controls for each choice: a
/// field being edited would lose focus whenever the choice changes.
struct OneOrTwoLineLayout: Layout {
    let spacing: CGFloat
    let lineSpacing: CGFloat

    private struct Arrangement {
        var origins: [CGPoint] = []
        var proposals: [ProposedViewSize] = []
        var size = CGSize.zero
        var firstTextBaseline: CGFloat = 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(subviews, width: proposal.width)
        for (index, subview) in subviews.enumerated() {
            let origin = arrangement.origins[index]
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: arrangement.proposals[index])
        }
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? {
        guard guide == .firstTextBaseline, !subviews.isEmpty else { return nil }
        return bounds.minY + arrange(subviews, width: proposal.width).firstTextBaseline
    }

    private func arrange(_ subviews: Subviews, width: CGFloat?) -> Arrangement {
        guard let first = subviews.first else { return Arrangement() }
        let whole = ProposedViewSize(width: width, height: nil)
        guard subviews.count > 1 else {
            let size = first.dimensions(in: whole)
            return Arrangement(
                origins: [.zero], proposals: [whole], size: CGSize(width: size.width, height: size.height),
                firstTextBaseline: size[.firstTextBaseline])
        }
        let second = subviews[1]
        let trailing = second.dimensions(in: .unspecified)
        let isBeside = width.map { first.sizeThatFits(.unspecified).width + spacing + trailing.width <= $0 } ?? true
        let firstProposal = isBeside ? ProposedViewSize(width: width.map { $0 - spacing - trailing.width }, height: nil) : whole
        let leading = first.dimensions(in: firstProposal)
        let leadingBaseline = leading[.firstTextBaseline]
        guard isBeside else {
            return Arrangement(
                origins: [.zero, CGPoint(x: 0, y: leading.height + lineSpacing)],
                proposals: [firstProposal, .unspecified],
                size: CGSize(width: max(leading.width, trailing.width), height: leading.height + lineSpacing + trailing.height),
                firstTextBaseline: leadingBaseline)
        }
        let trailingBaseline = trailing[.firstTextBaseline]
        let baseline = max(leadingBaseline, trailingBaseline)
        return Arrangement(
            origins: [
                CGPoint(x: 0, y: baseline - leadingBaseline),
                CGPoint(x: leading.width + spacing, y: baseline - trailingBaseline),
            ],
            proposals: [firstProposal, .unspecified],
            size: CGSize(
                width: leading.width + spacing + trailing.width,
                height: baseline + max(leading.height - leadingBaseline, trailing.height - trailingBaseline)),
            firstTextBaseline: baseline)
    }
}
