// hero-images.swift
//
// Turns frames of the hero screenshot scene into contact sheets and the final website
// images (#1031). Called by make-hero.sh; edits files only.
//
//   swift hero-images.swift sheet <frames-dir>
//   swift hero-images.swift build <icons.png> <names.png> <phone.png> <app-icon.png> <out-dir>
//
// It scales, crops and rounds corners. It never retouches what the app drew.

import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("hero-images: \(message)\n".utf8))
    exit(1)
}

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

/// The website's page background. It fills the corners outside the Window's curve, which
/// would otherwise show the guest's desktop.
let pageBackground = color(0x0d0b14)
/// The Window's corner radius in points, slightly more than the system draws.
let cornerRadius: CGFloat = 24

func load(_ path: String) -> CGImage {
    guard let source = CGImageSourceCreateWithURL(URL(filePath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fail("can't read \(path)") }
    return image
}

func canvas(_ width: Int, _ height: Int) -> CGContext {
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { fail("no \(width)x\(height) canvas") }
    context.interpolationQuality = .high
    return context
}

/// JPEG for a `.jpg` path, at `quality`; PNG otherwise. Returns the size in bytes.
@discardableResult
func write(_ context: CGContext, to path: String, quality: Double = 0.8) -> Int {
    let type = path.hasSuffix(".jpg") ? UTType.jpeg : UTType.png
    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(URL(filePath: path) as CFURL, type.identifier as CFString, 1, nil) else { fail("can't write \(path)") }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { fail("can't write \(path)") }
    let bytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
    print("\(path): \(image.width)x\(image.height), \(bytes / 1024) KB")
    return bytes
}

/// Pixels per point of a frame: the Window is never 1300 px wide or more at 1x.
func scale(of image: CGImage) -> CGFloat { image.height > 1000 ? 2 : 1 }

/// The whole Window at `width` pixels, on the page background with its corners rounded.
func window(_ image: CGImage, width: Int) -> CGContext {
    let factor = CGFloat(width) / CGFloat(image.width)
    let context = canvas(width, Int((CGFloat(image.height) * factor).rounded()))
    let bounds = CGRect(x: 0, y: 0, width: context.width, height: context.height)
    context.setFillColor(pageBackground)
    context.fill(bounds)
    let radius = cornerRadius * scale(of: image) * factor
    context.addPath(CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil))
    context.clip()
    context.draw(image, in: bounds)
    return context
}

func draw(_ text: String, size: CGFloat, weight: CGFloat, color: CGColor, x: CGFloat, baseline: CGFloat, in context: CGContext) {
    let traits = [kCTFontWeightTrait: weight] as CFDictionary
    let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: "Helvetica Neue", kCTFontTraitsAttribute: traits] as CFDictionary)
    let font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
    let string = CFAttributedStringCreate(nil, text as CFString, [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color] as CFDictionary)!
    context.textPosition = CGPoint(x: x, y: CGFloat(context.height) - baseline)
    CTLineDraw(CTLineCreateWithAttributedString(string), context)
}

/// The 1280x640 social card: the icon and wording on the left, the Window's left part on the
/// right, running off the right and bottom edges.
func card(hero: CGImage, icon: CGImage) -> CGContext {
    let context = canvas(1280, 640)
    let gradient = CGGradient(colorsSpace: sRGB, colors: [color(0x1b2150), color(0x1c1838), color(0x2a2058)] as CFArray, locations: [0, 0.55, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 640), end: CGPoint(x: 1280, y: 0), options: [])
    let glow = CGGradient(colorsSpace: sRGB, colors: [color(0x2a3a9a, 0.75), color(0x2a3a9a, 0)] as CFArray, locations: [0, 1])!
    context.drawRadialGradient(glow, startCenter: CGPoint(x: 240, y: 480), startRadius: 0, endCenter: CGPoint(x: 240, y: 480), endRadius: 420, options: [])

    // The icon file has a checkerboard baked in around its rounded frame, so draw only the frame.
    guard icon.width == 1024, let frameOnly = icon.cropping(to: CGRect(x: 34, y: 13, width: 958, height: 996)) else { fail("the icon isn't the 1024 px file this crop is for") }
    let iconRect = CGRect(x: 73, y: 640 - 84 - 132, width: 127, height: 132)
    context.saveGState()
    context.addPath(CGPath(roundedRect: iconRect, cornerWidth: 28, cornerHeight: 28, transform: nil))
    context.clip()
    context.draw(frameOnly, in: iconRect)
    context.restoreGState()
    draw("Batty", size: 88, weight: 0.4, color: color(0xffffff), x: 70, baseline: 312, in: context)
    draw("A native Mac terminal for", size: 38, weight: 0, color: color(0xdcdcfa), x: 73, baseline: 374, in: context)
    draw("running coding agents", size: 38, weight: 0, color: color(0xdcdcfa), x: 73, baseline: 422, in: context)
    draw("Built on Ghostty. Free and open source.", size: 25, weight: 0, color: color(0xa9a4d6), x: 73, baseline: 500, in: context)
    draw("No account, no telemetry.", size: 25, weight: 0, color: color(0xa9a4d6), x: 73, baseline: 536, in: context)

    let factor = 0.8 / scale(of: hero)
    let size = CGSize(width: CGFloat(hero.width) * factor, height: CGFloat(hero.height) * factor)
    let frame = CGRect(x: 590, y: 640 - 90 - size.height, width: size.width, height: size.height)
    let radius = cornerRadius * 0.8
    let outline = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -12), blur: 40, color: color(0x000000, 0.6))
    context.addPath(outline)
    context.setFillColor(pageBackground)
    context.fillPath()
    context.restoreGState()
    context.saveGState()
    context.addPath(outline)
    context.clip()
    context.draw(hero, in: frame)
    context.restoreGState()
    context.addPath(outline)
    context.setStrokeColor(color(0xffffff, 0.22))
    context.setLineWidth(1)
    context.strokePath()
    return context
}

/// Writes `frames` at the first of `widths` at which every one is within `limit` KB, so
/// images that take each other's place on the page have the same size.
func writeWindows(_ frames: [(CGImage, String)], widths: [Int], limit: Int) {
    for width in widths where frames.allSatisfy({ $0.0.width >= width }) {
        let sizes = frames.map { write(window($0.0, width: width), to: $0.1) }
        if sizes.allSatisfy({ $0 <= limit * 1024 }) { return }
    }
    fail("over \(limit) KB at every width in \(widths), or smaller than all of them")
}

func build(icons iconsPath: String, names namesPath: String, phone phonePath: String, appIcon: String, out: String) {
    let icons = load(iconsPath), names = load(namesPath), phone = load(phonePath)
    guard icons.width == names.width, icons.height == names.height else { fail("the icons and names frames differ in size") }
    writeWindows([(icons, "\(out)/batty-projects-icons.jpg"), (names, "\(out)/batty-projects-names.jpg")], widths: [2400, 1800, 1200], limit: 400)
    writeWindows([(phone, "\(out)/batty-projects-phone.jpg")], widths: [phone.width, 1080, 880, 660], limit: 150)
    write(card(hero: icons, icon: load(appIcon)), to: "\(out)/batty-social-projects.jpg", quality: 0.85)
}

func sheet(_ directory: String) {
    let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).filter { $0.hasPrefix("hero.") && $0.hasSuffix(".png") }.sorted()
    guard !names.isEmpty else { fail("no hero.*.png in \(directory)") }
    let previews = "\(directory)/preview"
    try? FileManager.default.createDirectory(atPath: previews, withIntermediateDirectories: true)
    let columns = 3, cell = CGSize(width: 800, height: 560)
    let rows = (names.count + columns - 1) / columns
    let context = canvas(columns * Int(cell.width), rows * Int(cell.height))
    for (index, name) in names.enumerated() {
        let image = load("\(directory)/\(name)")
        write(window(image, width: name.contains(".phone.") ? 360 : 870), to: "\(previews)/\(name)")
        let factor = min((cell.width - 16) / CGFloat(image.width), (cell.height - 40) / CGFloat(image.height))
        let x = CGFloat(index % columns) * cell.width + 8
        let top = CGFloat(index / columns) * cell.height
        draw(name, size: 18, weight: 0, color: color(0xffffff), x: x, baseline: top + 22, in: context)
        let height = CGFloat(image.height) * factor
        context.draw(image, in: CGRect(x: x, y: CGFloat(context.height) - top - 32 - height, width: CGFloat(image.width) * factor, height: height))
    }
    write(context, to: "\(directory)/sheet.png")
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "sheet" where arguments.count == 2: sheet(arguments[1])
case "build" where arguments.count == 6: build(icons: arguments[1], names: arguments[2], phone: arguments[3], appIcon: arguments[4], out: arguments[5])
default: fail("usage: hero-images.swift sheet <dir> | build <icons.png> <names.png> <phone.png> <app-icon.png> <out-dir>")
}
