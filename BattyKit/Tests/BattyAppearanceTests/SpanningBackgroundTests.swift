// SpanningBackgroundTests.swift

import Foundation
import GhosttyTerminal
import SwiftUI
import Testing
@testable import BattyKit

nonisolated struct SpanningBackgroundTests {
    /// Premultiplied, one color channel and the alpha.
    private struct Pixel {
        var value: Double
        var alpha: Double

        func over(_ below: Pixel) -> Pixel {
            Pixel(value: value + below.value * (1 - alpha), alpha: alpha + below.alpha * (1 - alpha))
        }

        func times(_ opacity: Double) -> Pixel { Pixel(value: value * opacity, alpha: alpha * opacity) }
    }

    private static let color = 0.2
    private static let picture = 0.9

    private static func settings(t: Double, i: Double, cells: Bool = false) -> TerminalBackgroundSettings {
        TerminalBackgroundSettings(imagePath: "/tmp/a.png", imageOpacity: i, terminalOpacity: t, opacityAffectsCells: cells)
    }

    /// `bg_image_fragment` in Ghostty's `shaders.metal`, with the vertex
    /// shader's limit on the image's opacity. `coverage` is the image pixel's
    /// own alpha, 0 beside the image.
    private static func ghostty(t: Double, i: Double, coverage: Double) -> Pixel {
        let opacity = t > 0 ? min(i, 1 / t) : i
        let image = Pixel(value: picture * coverage, alpha: coverage).times(opacity)
        let fill = max(0, 1 - image.alpha)
        return Pixel(value: image.value + color * fill, alpha: image.alpha + fill).times(t)
    }

    private static func ours(_ spanning: SpanningBackground, coverage: Double, terminalColor: Double = color, terminalOpacity: Double? = nil) -> Pixel {
        let image = Pixel(value: picture * coverage, alpha: coverage).times(spanning.pictureOpacity)
        let layer = image.over(Pixel(value: color, alpha: 1).times(spanning.colorOpacity)).times(spanning.layerOpacity)
        return Pixel(value: terminalColor, alpha: 1).times(terminalOpacity ?? spanning.terminalOpacity).over(layer)
    }

    @Test(arguments: [0, 0.3, 0.5, 0.85, 1], [0.05, 0.15, 0.5, 0.75, 1, 1.5, 4])
    func looksAsLibghosttyDrawsIt(t: Double, i: Double) throws {
        for cells in [false, true] {
            let spanning = try #require(SpanningBackground(Self.settings(t: t, i: i, cells: cells)))
            // Above 1, a half-transparent pixel of the image differs a little.
            for coverage in i <= 1 ? [0, 0.4, 1] : [0, 1] {
                let expected = Self.ghostty(t: t, i: i, coverage: coverage)
                let actual = Self.ours(spanning, coverage: coverage)
                #expect(abs(actual.value - expected.value) < 1e-9, "t \(t) i \(i) cells \(cells) coverage \(coverage)")
                #expect(abs(actual.alpha - expected.alpha) < 1e-9 || (i > 1 && t * i > 1), "t \(t) i \(i) cells \(cells) coverage \(coverage)")
            }
        }
    }

    /// A terminal has no frame for a moment after it is shown, so the look
    /// must not depend on it.
    @Test(arguments: [0.3, 1], [0.15, 1, 2])
    func aTerminalWithoutAFrameLooksTheSame(t: Double, i: Double) throws {
        let spanning = try #require(SpanningBackground(Self.settings(t: t, i: i)))
        #expect(spanning.terminalOpacity == 0)
    }

    @Test func aProgramsBackgroundColorShowsAsStronglyAsTheThemes() throws {
        let spanning = try #require(SpanningBackground(Self.settings(t: 1, i: 0.15)))
        #expect(abs(spanning.programColorOpacity - 0.85) < 1e-9)
        let red = Self.ours(spanning, coverage: 1, terminalColor: 1, terminalOpacity: spanning.programColorOpacity)
        #expect(red.value > 0.85)
    }

    @Test func thereIsNoLayerWithoutAPictureToSee() {
        #expect(SpanningBackground(.off) == nil)
        #expect(SpanningBackground(Self.settings(t: 1, i: 0)) == nil)
        #expect(SpanningBackground(Self.settings(t: 0.5, i: 0)) == nil)
    }

    @Test func opacitiesStayInRangeAtTheEdges() throws {
        for t in [0, 0.0001, 0.5, 1] {
            for i in [0.0001, 1, 1.0001, 1000] {
                for cells in [false, true] {
                    let spanning = try #require(SpanningBackground(Self.settings(t: t, i: i, cells: cells)))
                    for value in [spanning.layerOpacity, spanning.colorOpacity, spanning.pictureOpacity, spanning.terminalOpacity, spanning.programColorOpacity] {
                        #expect(value.isFinite && (0...1).contains(value), "t \(t) i \(i) cells \(cells): \(spanning)")
                    }
                }
            }
        }
    }

    /// Cells that a program painted fade with the terminal's own share of the
    /// color, and would vanish at a high Image Opacity.
    @Test func cellsFadeOnlyWhileTheyStayVisible() throws {
        #expect(try #require(SpanningBackground(Self.settings(t: 0.6, i: 0.3, cells: true))).terminalFadesCells)
        #expect(try !#require(SpanningBackground(Self.settings(t: 0.6, i: 0.51, cells: true))).terminalFadesCells)
        #expect(try !#require(SpanningBackground(Self.settings(t: 0.6, i: 0.3, cells: false))).terminalFadesCells)
        #expect(try !#require(SpanningBackground(Self.settings(t: 1, i: 0.3, cells: true))).terminalFadesCells)
    }

    // MARK: - Which background a terminal gets

    private static let own = TerminalBackgroundSettings(imagePath: "/tmp/own.png", imageOpacity: 0.4, terminalOpacity: 0.7)
    private static let appWide = TerminalBackgroundSettings(imagePath: "/tmp/wide.png", imageOpacity: 0.6, terminalOpacity: 0.9)

    private static func forTerminal(tab: TerminalBackgroundSettings? = nil, pane: TerminalBackgroundSettings? = nil, session: TerminalBackgroundSettings?, shown: Bool = true, program: Bool = false) -> TerminalBackgroundSettings {
        .forTerminal(tab: tab, pane: pane, session: session, appWide: appWide, isPictureShown: shown, programSetsColor: program)
    }

    @Test(arguments: [true, false])
    func aTabsOrPanesOwnBackgroundIsDrawnInItsTerminal(shown: Bool) {
        let session = Self.settings(t: 1, i: 0.15)
        #expect(Self.forTerminal(tab: Self.own, session: session, shown: shown) == Self.own)
        #expect(Self.forTerminal(pane: Self.own, session: session, shown: shown) == Self.own)
        #expect(Self.forTerminal(tab: .off, pane: Self.own, session: session, shown: shown) == .off)
        #expect(Self.forTerminal(session: nil, shown: shown) == Self.appWide)
    }

    @Test func aSessionWithoutAnImageIsPassedOnUnchanged() {
        let session = TerminalBackgroundSettings(imagePath: nil, fit: .stretch, terminalOpacity: 0.4, opacityAffectsCells: true)
        #expect(Self.forTerminal(session: session) == session)
    }

    @Test func aTerminalOverTheSessionsPictureIsClear() {
        let result = Self.forTerminal(session: Self.settings(t: 1, i: 0.15))
        #expect(result.imagePath == nil)
        #expect(result.terminalOpacity == 0)
        #expect(!result.opacityAffectsCells)
    }

    @Test func aTerminalIsSolidUntilThePictureIsThere() {
        let result = Self.forTerminal(session: Self.settings(t: 1, i: 0.15), shown: false)
        #expect(result.imagePath == nil)
        #expect(result.terminalOpacity == 1)
        #expect(Self.forTerminal(session: Self.settings(t: 0.6, i: 0.15), shown: false).terminalOpacity == 0.6)
        #expect(Self.forTerminal(session: Self.settings(t: 1, i: 0)).terminalOpacity == 1)
    }

    // MARK: - Size and Position

    private static let area = CGSize(width: 400, height: 200)
    private static let square = CGSize(width: 100, height: 100)

    private static func rect(_ fit: BackgroundImageFit, _ position: BackgroundImagePosition = .center, scale: CGFloat = 2) -> CGRect {
        SpanningBackground.pictureRect(pixelSize: square, in: area, fit: fit, position: position, scale: scale)
    }

    @Test func eachImageSizeFillsTheAreaByItsOwnRule() {
        #expect(Self.rect(.contain) == CGRect(x: 100, y: 0, width: 200, height: 200))
        #expect(Self.rect(.cover) == CGRect(x: 0, y: -100, width: 400, height: 400))
        #expect(Self.rect(.stretch) == CGRect(x: 0, y: 0, width: 400, height: 200))
        #expect(Self.rect(.none) == CGRect(x: 175, y: 75, width: 50, height: 50))
        #expect(Self.rect(.none, scale: 1) == CGRect(x: 150, y: 50, width: 100, height: 100))
    }

    @Test(arguments: [
        (BackgroundImagePosition.topLeft, CGPoint(x: 0, y: 0)),
        (.topCenter, CGPoint(x: 175, y: 0)),
        (.topRight, CGPoint(x: 350, y: 0)),
        (.centerLeft, CGPoint(x: 0, y: 75)),
        (.center, CGPoint(x: 175, y: 75)),
        (.centerRight, CGPoint(x: 350, y: 75)),
        (.bottomLeft, CGPoint(x: 0, y: 150)),
        (.bottomCenter, CGPoint(x: 175, y: 150)),
        (.bottomRight, CGPoint(x: 350, y: 150)),
    ])
    func positionPlacesThePictureInTheArea(position: BackgroundImagePosition, origin: CGPoint) {
        #expect(Self.rect(.none, position).origin == origin)
    }

    @Test func anEmptyAreaOrPictureIsHarmless() {
        #expect(SpanningBackground.pictureRect(pixelSize: .zero, in: Self.area, fit: .cover, position: .center, scale: 2) == .zero)
        #expect(SpanningBackground.pictureRect(pixelSize: Self.square, in: .zero, fit: .cover, position: .center, scale: 2).size == .zero)
    }

    // MARK: - Views

    @Test(arguments: [0, 0.3, 0.7, 1], [0.05, 0.15, 0.3, 0.6, 1, 2])
    func aViewKeepsItsMinimumOfColorOverAnythingBehindIt(t: Double, i: Double) throws {
        for cells in [false, true] {
            let spanning = try #require(SpanningBackground(Self.settings(t: t, i: i, cells: cells)))
            let fill = spanning.viewFillOpacity
            #expect((0...1).contains(fill))
            let covered = spanning.layerOpacity * spanning.colorOpacity * (1 - spanning.pictureOpacity)
            #expect(fill + (1 - fill) * covered >= SpanningBackground.minimumViewCover - 1e-9, "t \(t) i \(i) cells \(cells)")
        }
    }

    @Test func aViewShowsAsMuchOfAFaintPictureAsATerminal() throws {
        #expect(try #require(SpanningBackground(Self.settings(t: 1, i: 0.15))).viewFillOpacity == 0)
        #expect(abs(try #require(SpanningBackground(Self.settings(t: 1, i: 1))).viewFillOpacity - 0.8) < 1e-9)
        let faded = try #require(SpanningBackground(Self.settings(t: 0.95, i: 0.1, cells: true)))
        #expect(abs(faded.viewFillOpacity - faded.terminalOpacity) < 1e-9)
    }

    /// The system's primary and secondary text (85%, and 55% on dark or 50% on
    /// light) over the worst possible pictures.
    @MainActor @Test func theMinimumKeepsTextReadable() throws {
        func rgb(_ hex: String) throws -> BattyKit.RGBColor {
            let color = BattyKit.RGBColor(hex: hex)
            return try #require(color)
        }
        let black = try rgb("#000000")
        let white = try rgb("#FFFFFF")
        let themes = try [ThemePreference.defaultDarkThemeName, ThemePreference.defaultLightThemeName].map { try rgb(#require(BattyThemeCatalog.theme(named: $0)).background) }
        let backgrounds = [(themes[0], white, 0.55), (themes[1], black, 0.5), (try rgb("#1E1E1E"), white, 0.55), (try rgb("#323232"), white, 0.55), (try rgb("#ECECEC"), black, 0.5)]
        for (background, text, secondary) in backgrounds {
            for picture in [black, white] {
                let behind = background.blended(with: picture, ratio: 1 - SpanningBackground.minimumViewCover)
                #expect(behind.blended(with: text, ratio: 0.85).contrast(against: behind) >= 4.5, "\(background) over \(picture)")
                #expect(behind.blended(with: text, ratio: secondary).contrast(against: behind) >= 3, "\(background) over \(picture)")
            }
        }
    }

    @Test func aViewIsSolidWithoutAPictureAndWithReduceTransparency() throws {
        let spanning = try #require(SpanningBackground(Self.settings(t: 1, i: 0.5)))
        #expect(ViewPaneFill(spanning: nil, reduceTransparency: false).opacity == 1)
        #expect(!ViewPaneFill(spanning: nil, reduceTransparency: false).showsPicture)
        #expect(ViewPaneFill(spanning: spanning, reduceTransparency: true).opacity == 1)
        #expect(!ViewPaneFill(spanning: spanning, reduceTransparency: true).showsPicture)
        #expect(ViewPaneFill(spanning: spanning, reduceTransparency: false).opacity == spanning.viewFillOpacity)
        #expect(ViewPaneFill(spanning: spanning, reduceTransparency: false).showsPicture)
    }

    @MainActor @Test func logsRowsKeepTheSystemBackgroundOverAThemeOfTheOtherAppearance() throws {
        for (name, isDark) in [(ThemePreference.defaultDarkThemeName, true), (ThemePreference.defaultLightThemeName, false)] {
            let background = try #require(ChromePalette(theme: BattyThemeCatalog.theme(named: name)).chromeBackground)
            #expect(LogsPaneView.textFits(background, isDark: isDark))
            #expect(!LogsPaneView.textFits(background, isDark: !isDark))
        }
        #expect(LogsPaneView.textFits(nil, isDark: true))
        #expect(LogsPaneView.textFits(nil, isDark: false))
    }

    // MARK: - Colors

    @MainActor @Test func theColorWithoutAThemeIsTheTerminalsOwn() throws {
        for (isDark, configuration) in [(true, TerminalTheme.default.dark), (false, TerminalTheme.default.light)] {
            let line = try #require(configuration.rendered.split(separator: "\n").first { $0.hasPrefix("background = ") })
            let hex = line.dropFirst("background = ".count).filter(\.isHexDigit)
            let color = try #require(NSColor(SessionBackdrop.unthemedColor(isDark: isDark)).usingColorSpace(.sRGB))
            let rendered = [color.redComponent, color.greenComponent, color.blueComponent].map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
            #expect(rendered == hex.uppercased())
        }
    }
}
