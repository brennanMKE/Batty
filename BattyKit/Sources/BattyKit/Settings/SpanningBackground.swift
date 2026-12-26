// SpanningBackground.swift

import CoreGraphics
import Foundation

/// A Session's background image drawn once behind all of its Panes, split into
/// what Batty draws and what each terminal still paints.
///
/// libghostty would mix the picture into the background color at Image Opacity
/// (`i`) and apply Terminal Opacity (`t`) to the result: `t × (i × picture +
/// (1 − i) × color)` (`bg_image_fragment`). Batty draws all of that behind the
/// terminal host and the terminals paint no background, because a terminal has
/// no frame for a moment after it is shown, and whatever it had to add would
/// be missing until then.
nonisolated struct SpanningBackground: Equatable, Sendable {
    let fit: BackgroundImageFit
    let position: BackgroundImagePosition
    /// Of the color and the picture together, over what is behind the Window.
    let layerOpacity: Double
    /// Of the color, inside the layer.
    let colorOpacity: Double
    /// Of the picture over the color, inside the layer.
    let pictureOpacity: Double
    /// `background-opacity` of a terminal that follows the picture.
    let terminalOpacity: Double
    /// `background-opacity` while a program has set the terminal's background
    /// color (OSC 11), so that color shows as strongly as the Theme's.
    let programColorOpacity: Double
    let terminalFadesCells: Bool

    /// Above this Image Opacity a terminal's own share of the color is too thin
    /// for a program's cells, so they stay solid.
    static let maximumImageOpacityForFadedCells = 0.5

    /// The least of a view's own color over the picture and the desktop. With
    /// the default Themes and without one, primary text keeps 4.5:1 and secondary
    /// text 3:1 over an all-black and an all-white picture (`SpanningBackgroundTests`).
    static let minimumViewCover = 0.8

    /// Of a view Pane's fill over the layer. A view shows as much of the
    /// picture as a terminal does, up to what ``minimumViewCover`` leaves.
    var viewFillOpacity: Double {
        let covered = layerOpacity * colorOpacity * (1 - pictureOpacity)
        guard covered < 1 else { return terminalOpacity }
        return max(terminalOpacity, (Self.minimumViewCover - covered) / (1 - covered), 0)
    }

    /// `nil` when there is no picture to draw.
    init?(_ settings: TerminalBackgroundSettings) {
        guard settings.imagePath != nil, settings.imageOpacity > 0 else { return nil }
        fit = settings.fit
        position = settings.position
        let t = settings.terminalOpacity
        let i = settings.imageOpacity
        programColorOpacity = t * max(1 - i, 0)
        // libghostty has one opacity for a terminal's background and its
        // program-painted cells, so fading those needs the terminal to paint
        // its share of the color itself.
        terminalFadesCells = settings.opacityAffectsCells && t < 1 && i <= Self.maximumImageOpacityForFadedCells
        if terminalFadesCells {
            terminalOpacity = programColorOpacity
            layerOpacity = t * i / (1 - terminalOpacity)
            colorOpacity = 1
            pictureOpacity = 1
        } else if i <= 1 {
            terminalOpacity = 0
            layerOpacity = t
            colorOpacity = 1
            pictureOpacity = i
        } else {
            // Above 1, libghostty makes the picture stronger than the terminal
            // background, up to solid, and leaves the color beside it at `t`.
            terminalOpacity = 0
            layerOpacity = min(t * i, 1)
            colorOpacity = t > 0 ? t / layerOpacity : 0
            pictureOpacity = 1
        }
    }

    /// Where the picture goes in `area`, in points from its top left, by
    /// libghostty's rules. `scale` is the display's pixels per point: Actual
    /// Size draws one image pixel per display pixel.
    static func pictureRect(pixelSize: CGSize, in area: CGSize, fit: BackgroundImageFit, position: BackgroundImagePosition, scale: CGFloat) -> CGRect {
        guard pixelSize.width > 0, pixelSize.height > 0, scale > 0 else { return .zero }
        let ratios = (area.width / pixelSize.width, area.height / pixelSize.height)
        let size: CGSize = switch fit {
        case .contain: pixelSize.scaled(by: min(ratios.0, ratios.1))
        case .cover: pixelSize.scaled(by: max(ratios.0, ratios.1))
        case .stretch: area
        case .none: pixelSize.scaled(by: 1 / scale)
        }
        let x: CGFloat = switch position {
        case .topLeft, .centerLeft, .bottomLeft: 0
        case .topCenter, .center, .bottomCenter: (area.width - size.width) / 2
        case .topRight, .centerRight, .bottomRight: area.width - size.width
        }
        let y: CGFloat = switch position {
        case .topLeft, .topCenter, .topRight: 0
        case .centerLeft, .center, .centerRight: (area.height - size.height) / 2
        case .bottomLeft, .bottomCenter, .bottomRight: area.height - size.height
        }
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}

private nonisolated extension CGSize {
    func scaled(by factor: CGFloat) -> CGSize {
        CGSize(width: width * factor, height: height * factor)
    }
}

nonisolated extension TerminalBackgroundSettings {
    /// What a terminal's configuration gets. A Session's image never reaches
    /// libghostty: Batty draws it behind the terminals, and until it can
    /// (`isPictureShown`), or if the file is missing or broken, they are solid.
    static func forTerminal(tab: Self?, pane: Self?, session: Self?, appWide: Self, isPictureShown: Bool, programSetsColor: Bool) -> Self {
        guard tab == nil, pane == nil, let session, session.imagePath != nil else {
            return effective(tab: tab, pane: pane, session: session, appWide: appWide)
        }
        guard isPictureShown, let spanning = SpanningBackground(session) else { return session.withImagePath(nil) }
        return TerminalBackgroundSettings(
            imagePath: nil,
            terminalOpacity: programSetsColor ? spanning.programColorOpacity : spanning.terminalOpacity,
            opacityAffectsCells: spanning.terminalFadesCells
        )
    }
}
