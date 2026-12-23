import CoreGraphics
import Foundation

/// What one subtitle track shows from `pts` on, until the next cue of the same
/// track or `end`, whichever comes first. Timestamps are 90 kHz.
struct SubtitleCue: Equatable, Sendable {
    let track: Int
    let pts: UInt64
    let end: UInt64
    let content: Content

    enum Content: Equatable, Sendable {
        /// Takes the previous cue off the screen.
        case clear
        case text([SubtitleLine])
        case bitmap(SubtitleBitmap)
    }
}

/// A line of teletext, split where its colour changes.
struct SubtitleLine: Equatable, Sendable {
    /// Teletext row, 1 (top) to 24 (bottom).
    let row: Int
    var runs: [Run]

    struct Run: Equatable, Sendable {
        var text: String
        /// Teletext colour, 0 (black) to 7 (white); its bits are red, green, blue.
        var color: UInt8
    }

    var text: String { runs.map(\.text).joined() }
}

/// A DVB subtitle page: palette pictures placed on a canvas that is stretched
/// over the whole video.
struct SubtitleBitmap: Equatable, Sendable {
    let canvasWidth: Int
    let canvasHeight: Int
    let regions: [Region]

    struct Region: Equatable, Sendable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
        /// One palette index per pixel, LZ4-compressed: with live rewind an
        /// hour of these is kept in memory, and they are mostly empty.
        let compressedPixels: Data
        /// Premultiplied RGBA, one entry per index.
        let palette: [UInt32]

        init?(x: Int, y: Int, width: Int, height: Int, pixels: [UInt8], palette: [UInt32]) {
            guard let packed = try? (Data(pixels) as NSData).compressed(using: .lz4) else { return nil }
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.compressedPixels = packed as Data
            self.palette = palette
        }

        var pixels: [UInt8]? {
            guard let data = try? (compressedPixels as NSData).decompressed(using: .lz4),
                  data.length == width * height else { return nil }
            return [UInt8](data as Data)
        }

        func makeImage() -> CGImage? {
            guard let pixels else { return nil }
            var rgba = [UInt32](repeating: 0, count: pixels.count)
            for (i, index) in pixels.enumerated() where Int(index) < palette.count {
                rgba[i] = palette[Int(index)]
            }
            let data = rgba.withUnsafeBytes { Data($0) }
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            return CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }
}

/// What the view draws: pictures already decoded, positions relative to the
/// video (0…1).
enum SubtitleFrame {
    case text([SubtitleLine])
    case images([(image: CGImage, rect: CGRect)])

    init?(_ content: SubtitleCue.Content) {
        switch content {
        case .clear:
            return nil
        case .text(let lines):
            self = .text(lines)
        case .bitmap(let bitmap):
            let width = CGFloat(bitmap.canvasWidth), height = CGFloat(bitmap.canvasHeight)
            let images = bitmap.regions.compactMap { region -> (image: CGImage, rect: CGRect)? in
                guard let image = region.makeImage() else { return nil }
                return (image, CGRect(x: CGFloat(region.x) / width, y: CGFloat(region.y) / height,
                                      width: CGFloat(region.width) / width,
                                      height: CGFloat(region.height) / height))
            }
            guard !images.isEmpty else { return nil }
            self = .images(images)
        }
    }
}
