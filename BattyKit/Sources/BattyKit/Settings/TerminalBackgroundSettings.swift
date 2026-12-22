// TerminalBackgroundSettings.swift

import Foundation

nonisolated public enum BackgroundImageFit: String, CaseIterable, Sendable {
    case contain
    case cover
    case stretch
    case none

    /// The raw values are Ghostty's and are what gets stored and synced, so
    /// only this name may change.
    public var displayName: String {
        switch self {
        case .contain: String(localized: "Fit", comment: "Background image size that shows the whole image")
        case .cover: String(localized: "Fill", comment: "Background image size that covers the Pane and crops the overflow")
        case .stretch: String(localized: "Stretch", comment: "Background image size that distorts the image to the Pane's shape")
        case .none: String(localized: "Actual Size", comment: "Background image size that draws the image unscaled")
        }
    }
}

nonisolated public enum BackgroundImagePosition: String, CaseIterable, Sendable {
    case topLeft = "top-left"
    case topCenter = "top-center"
    case topRight = "top-right"
    case centerLeft = "center-left"
    case center
    case centerRight = "center-right"
    case bottomLeft = "bottom-left"
    case bottomCenter = "bottom-center"
    case bottomRight = "bottom-right"

    var displayName: String { rawValue.replacingOccurrences(of: "-", with: " ").capitalized }
}

/// Normalizes in `init` because libghostty's diagnostics fail the whole
/// generated config on one bad value, taking font size, every `keybind` and
/// every `env` with it, and a control character in a path would inject a
/// config line.
nonisolated public struct TerminalBackgroundSettings: Equatable, Sendable {
    public let imagePath: String?
    public let fit: BackgroundImageFit
    public let position: BackgroundImagePosition
    public let imageOpacity: Double
    public let terminalOpacity: Double
    /// Whether terminal opacity also fades cells a program painted its own
    /// background on (`background-opacity-cells`). Off by default, because at
    /// low opacity it breaks text that relies on its own background.
    public let opacityAffectsCells: Bool

    public static let off = TerminalBackgroundSettings(imagePath: nil)

    public init(
        imagePath: String?,
        fit: BackgroundImageFit = .cover,
        position: BackgroundImagePosition = .center,
        imageOpacity: Double = 1,
        terminalOpacity: Double = 1,
        opacityAffectsCells: Bool = false
    ) {
        self.imagePath = imagePath.flatMap(Self.normalizedPath)
        self.fit = fit
        self.position = position
        // No upper clamp: libghostty gives image opacity above 1 a meaning
        // when `background-opacity` is below 1. Zero is a legal value.
        self.imageOpacity = imageOpacity.isFinite ? max(imageOpacity, 0) : 1
        self.terminalOpacity = terminalOpacity.isFinite ? min(max(terminalOpacity, 0), 1) : 1
        self.opacityAffectsCells = opacityAffectsCells
    }

    /// A relative path would resolve against the temp directory holding the
    /// generated config, which is never what the user meant.
    private static func normalizedPath(_ path: String) -> String? {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/"),
              !expanded.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        return expanded
    }

    /// The image opacity a first image gets, as a tint. The highest tested
    /// value that keeps both default Themes above 3:1 over an all-black or
    /// all-white image.
    static let firstImageOpacity = 0.15

    /// The image opacity a first image gets when an agent picks it through
    /// `project create`/`edit`; the user asked for 30%. It keeps TokyoNight
    /// readable over any image, and TokyoNight Day only over light images
    /// (see `cliFirstImageTintReadability`).
    static let cliFirstImageOpacity = 0.3

    /// A 0-1 opacity as the whole percent the CLI reports and takes.
    static func percent(_ opacity: Double) -> Int {
        Int((opacity * 100).rounded())
    }

    /// The resolution chain. A non-nil override is complete, and `nil` follows
    /// the broader level. No level has a default so that no caller can leave
    /// a tier out by accident.
    static func effective(tab: Self?, pane: Self?, session: Self?, appWide: Self) -> Self {
        tab ?? pane ?? session ?? appWide
    }

    func withImagePath(_ imagePath: String?) -> Self {
        Self(imagePath: imagePath, fit: fit, position: position, imageOpacity: imageOpacity, terminalOpacity: terminalOpacity, opacityAffectsCells: opacityAffectsCells)
    }

    func withFit(_ fit: BackgroundImageFit) -> Self {
        Self(imagePath: imagePath, fit: fit, position: position, imageOpacity: imageOpacity, terminalOpacity: terminalOpacity, opacityAffectsCells: opacityAffectsCells)
    }

    func withPosition(_ position: BackgroundImagePosition) -> Self {
        Self(imagePath: imagePath, fit: fit, position: position, imageOpacity: imageOpacity, terminalOpacity: terminalOpacity, opacityAffectsCells: opacityAffectsCells)
    }

    func withImageOpacity(_ imageOpacity: Double) -> Self {
        Self(imagePath: imagePath, fit: fit, position: position, imageOpacity: imageOpacity, terminalOpacity: terminalOpacity, opacityAffectsCells: opacityAffectsCells)
    }

    func withTerminalOpacity(_ terminalOpacity: Double) -> Self {
        Self(imagePath: imagePath, fit: fit, position: position, imageOpacity: imageOpacity, terminalOpacity: terminalOpacity, opacityAffectsCells: opacityAffectsCells)
    }

    func withOpacityAffectsCells(_ opacityAffectsCells: Bool) -> Self {
        Self(imagePath: imagePath, fit: fit, position: position, imageOpacity: imageOpacity, terminalOpacity: terminalOpacity, opacityAffectsCells: opacityAffectsCells)
    }

    /// Replacing an image keeps its opacity. Only a first image gets the tint.
    func pickingImage(path: String) -> Self {
        let picked = withImagePath(path)
        return imagePath == nil ? picked.withImageOpacity(Self.firstImageOpacity) : picked
    }
}

/// How a saved Project stores its background. Reading never fails on a field's
/// value, because `LossyProject` drops a whole Project when its decoder throws:
/// an unreadable field takes its default, and the rest goes through the
/// normalizing `init`.
nonisolated extension TerminalBackgroundSettings: Hashable, Codable {
    private enum CodingKeys: String, CodingKey {
        case imagePath, fit, position, imageOpacity, terminalOpacity, opacityAffectsCells
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            imagePath: (try? c.decodeIfPresent(String.self, forKey: .imagePath)) ?? nil,
            fit: ((try? c.decodeIfPresent(String.self, forKey: .fit)) ?? nil).flatMap(BackgroundImageFit.init(rawValue:)) ?? .cover,
            position: ((try? c.decodeIfPresent(String.self, forKey: .position)) ?? nil).flatMap(BackgroundImagePosition.init(rawValue:)) ?? .center,
            imageOpacity: ((try? c.decodeIfPresent(Double.self, forKey: .imageOpacity)) ?? nil) ?? 1,
            terminalOpacity: ((try? c.decodeIfPresent(Double.self, forKey: .terminalOpacity)) ?? nil) ?? 1,
            opacityAffectsCells: ((try? c.decodeIfPresent(Bool.self, forKey: .opacityAffectsCells)) ?? nil) ?? false
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(imagePath, forKey: .imagePath)
        try c.encode(fit.rawValue, forKey: .fit)
        try c.encode(position.rawValue, forKey: .position)
        try c.encode(imageOpacity, forKey: .imageOpacity)
        try c.encode(terminalOpacity, forKey: .terminalOpacity)
        try c.encode(opacityAffectsCells, forKey: .opacityAffectsCells)
    }
}
