// SpanningPicture.swift

import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import ImageIO
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "SpanningPicture")

/// A decoded background image in an `IOSurface`, which Core Animation shows
/// without copying it, however many Windows do.
nonisolated final class SpanningPicture: Sendable {
    let path: String
    let pixelSize: CGSize
    let surface: IOSurface

    private init(path: String, pixelSize: CGSize, surface: IOSurface) {
        self.path = path
        self.pixelSize = pixelSize
        self.surface = surface
    }

    /// Reads and decodes the whole file, so never on the main thread. `nil` for
    /// a file that is missing, damaged or larger than an importer's copy. A
    /// copy's folder is named for its bytes, which finds damage ImageIO accepts.
    static func decode(path: String) -> SpanningPicture? {
        let url = URL(filePath: path, directoryHint: .notDirectory)
        guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            logger.error("background image is missing: \(path, privacy: .private)")
            return nil
        }
        if let digest = TerminalBackgroundImageImporter.digest(ofPath: path), TerminalBackgroundImageImporter.hexDigest(of: bytes) != digest {
            logger.error("background image has changed since it was imported: \(path, privacy: .private)")
            return nil
        }
        guard TerminalBackgroundImageImporter.isWithinPixelLimit(path: path),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let surface = draw(image)
        else {
            logger.error("background image can't be decoded: \(path, privacy: .private)")
            return nil
        }
        return SpanningPicture(path: path, pixelSize: CGSize(width: image.width, height: image.height), surface: surface)
    }

    private static func draw(_ image: CGImage) -> IOSurface? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let surface = IOSurface(properties: [
                  .width: image.width,
                  .height: image.height,
                  .bytesPerElement: 4,
                  .pixelFormat: kCVPixelFormatType_32BGRA,
              ])
        else { return nil }
        IOSurfaceSetValue(surface, kIOSurfaceColorSpace, colorSpace.copyPropertyList() as CFTypeRef)
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        guard let context = CGContext(
            data: surface.baseAddress,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: surface.bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return surface
    }
}

/// One decoded copy per image, shared by every Session that shows it and freed
/// with the last one.
final class SpanningPictureStore {
    static let shared = SpanningPictureStore()

    private struct Entry { weak var picture: SpanningPicture? }

    private var entries: [String: Entry] = [:]
    private var loads: [String: Task<SpanningPicture?, Never>] = [:]
    private let decode: @Sendable (String) -> SpanningPicture?

    /// `decode` is a seam so tests can count and hold decodes.
    init(decode: @escaping @Sendable (String) -> SpanningPicture? = SpanningPicture.decode(path:)) {
        self.decode = decode
    }

    func picture(forPath path: String) -> SpanningPicture? { entries[path]?.picture }

    /// A failure isn't kept, so a file that was repaired loads the next time.
    func load(path: String) async -> SpanningPicture? {
        if let picture = picture(forPath: path) { return picture }
        if let load = loads[path] { return await load.value }
        let decode = decode
        let load = Task.detached(priority: .userInitiated) { decode(path) }
        loads[path] = load
        let picture = await load.value
        loads[path] = nil
        entries = entries.filter { $0.value.picture != nil }
        entries[path] = picture.map { Entry(picture: $0) }
        return picture
    }
}
