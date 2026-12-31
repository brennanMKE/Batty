// ProbePicture.swift

import AppKit
import Testing
@testable import BattyKit

/// What a hosted view draws now, read by point from its top left: its layers,
/// so texts and symbols too. A Metal layer, so what a terminal prints, isn't in it.
@MainActor
struct ProbePicture {
    private let bytes: [UInt8]
    private let width: Int
    private let height: Int

    init(_ root: NSView, sourceLocation: SourceLocation = #_sourceLocation) throws {
        CATransaction.flush()
        let layer = try #require(root.layer, sourceLocation: sourceLocation)
        width = Int(root.bounds.width * Self.scale)
        height = Int(root.bounds.height * Self.scale)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), sourceLocation: sourceLocation)
        if layer.contentsAreFlipped() {
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
        }
        context.scaleBy(x: Self.scale, y: Self.scale)
        layer.render(in: context)
        let data = try #require(context.data)
        bytes = Array(UnsafeRawBufferPointer(start: data, count: width * height * 4))
    }

    private static let scale: CGFloat = 2

    /// In sRGB. What is clear is clear here, too.
    func color(at point: CGPoint, sourceLocation: SourceLocation = #_sourceLocation) throws -> NSColor {
        let x = Int(point.x * Self.scale), y = Int(point.y * Self.scale)
        try #require((0..<width).contains(x) && (0..<height).contains(y), "\(point) is outside", sourceLocation: sourceLocation)
        let offset = (y * width + x) * 4
        let alpha = CGFloat(bytes[offset + 3]) / 255
        func part(_ index: Int) -> CGFloat { alpha == 0 ? 0 : min(CGFloat(bytes[offset + index]) / 255 / alpha, 1) }
        return NSColor(srgbRed: part(0), green: part(1), blue: part(2), alpha: alpha)
    }

    /// The share of `rect` that isn't the color of its top left corner.
    func ink(in rect: CGRect) throws -> Double {
        let empty = try color(at: rect.origin)
        var drawn = 0, count = 0
        for x in stride(from: rect.minX, to: rect.maxX, by: 0.5) {
            for y in stride(from: rect.minY, to: rect.maxY, by: 0.5) {
                count += 1
                if try color(at: CGPoint(x: x, y: y)).distance(to: empty) > 0.2 { drawn += 1 }
            }
        }
        return Double(drawn) / Double(count)
    }
}

extension NSColor {
    /// The largest difference in red, green, blue or alpha, both in sRGB.
    func distance(to other: NSColor) -> CGFloat {
        max(abs(redComponent - other.redComponent), abs(greenComponent - other.greenComponent),
            abs(blueComponent - other.blueComponent), abs(alphaComponent - other.alphaComponent))
    }
}
