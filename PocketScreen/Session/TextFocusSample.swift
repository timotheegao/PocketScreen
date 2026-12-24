import CoreImage

/// A short-lived patch around one click. Never run text recognition, keep a
/// reference to the decoded surface between probes, or log any sampled pixels.
struct TextFocusSample: Sendable {
    private typealias Pixel = SIMD4<UInt8>
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private let pixels: [Pixel]
    private let width: Int
    private let height: Int
    private let x: Int
    private let y: Int
    private(set) var focused = false

    /// Cursor paths are already relative to the hotspot. Check both serifs
    /// and the narrow middle of an I-beam, excluding resize arrows and hands.
    static func isTextCursor(_ cursor: CanvasCursor) -> Bool {
        guard !cursor.hidden, let path = cursor.shape,
              (cursor.image?.width ?? 0) <= 256, (cursor.image?.height ?? 0) <= 256 else { return false }
        let box = path.boundingBox
        guard (8...256).contains(box.height), (0.22...0.74).contains(box.width / box.height),
              abs(box.midX) <= box.width * 0.24, abs(box.midY) <= box.height * 0.22 else { return false }
        func contains(_ dx: CGFloat, _ dy: CGFloat) -> Bool {
            path.contains(CGPoint(x: box.midX + dx * box.width, y: box.midY + dy * box.height))
        }
        for sign: CGFloat in [-1, 1] {
            guard contains(0, 0.2 * sign), !contains(0.36 * sign, 0),
                  [0.36, 0.4, 0.44].contains(where: {
                      contains(-0.31, sign * $0) && contains(0.31, sign * $0)
                  }) else { return false }
        }
        return true
    }

    @concurrent
    static func read(_ frame: DisconnectBackdrop?, at point: CGPoint,
                     previous: Self?, textCursor: Bool) async -> Self? {
        guard !Task.isCancelled, let frame else { return nil }
        let image: CIImage
        let region: CGRect
        switch frame {
        case .image(let source, let rect):
            image = CIImage(cgImage: source)
            region = rect
        case .video(let buffer, let rect):
            image = CIImage(cvPixelBuffer: buffer)
            region = rect
        }

        // RFB uses a top-left origin. Both the crop and click must be in
        // Core Image's bottom-left space, including a Standard display offset.
        let display = CGRect(x: region.minX, y: image.extent.maxY - region.maxY,
                             width: region.width, height: region.height).intersection(image.extent)
        let center = CGPoint(x: region.minX + floor(point.x), y: image.extent.maxY - region.minY - floor(point.y) - 1)
        guard display.contains(center) else { return nil }
        let rect = CGRect(x: center.x - 192, y: center.y - 52, width: 385, height: 105).intersection(display)
        let width = Int(rect.width), height = Int(rect.height)
        guard width >= 24, height >= 12 else { return nil }
        var pixels = [Pixel](repeating: .zero, count: width * height)
        pixels.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            context.render(image.cropped(to: rect), toBitmap: base, rowBytes: width * 4,
                           bounds: rect, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        }
        var sample = Self(pixels: pixels, width: width, height: height,
                          x: Int(center.x - rect.minX), y: Int(center.y - rect.minY))
        if let previous, previous.width == width, previous.height == height,
           previous.x == sample.x, previous.y == sample.y {
            // An I-beam also appears over selectable web text. Require
            // corroboration from a focus ring or a changing insertion caret.
            sample.focused = (sample.hasRing && (textCursor || !previous.hasRing))
                || sample.caretChanged(from: previous)
        }
        return sample
    }

    /// A thin blue outline on both sides of the click, not a filled
    /// selection, button, single divider, or the body of a toolbar.
    private var hasRing: Bool {
        func accent(_ row: Int) -> Bool {
            var count = 0
            for offset in -5...5 {
                let column = x + offset * 6
                guard (0..<width).contains(column) else { continue }
                let pixel = pixels[row * width + column]
                if Int(pixel.z) - Int(pixel.x) > 48, Int(pixel.z) - Int(pixel.y) > 16 {
                    count += 1
                }
            }
            return count >= 7
        }
        guard y >= 6, y + 6 < height, !accent(y) else { return false }
        func border(_ direction: Int) -> Int? {
            var start: Int?
            for distance in 1...52 {
                let row = y + distance * direction
                guard row >= 0, row < height else { break }
                if accent(row) {
                    if start == nil { start = distance }
                } else if let start {
                    return start >= 5 && distance - start <= 10 ? start : nil
                }
            }
            return nil
        }
        guard let upper = border(1), let lower = border(-1) else { return false }
        return (16...88).contains(upper + lower)
    }

    /// Reject moving content. A blink changes almost exclusively a tall
    /// 1–5 pixel strip (possibly far to the left in an empty text field).
    private func caretChanged(from previous: Self) -> Bool {
        var longest = 0, start = 0, end = 0
        var changed = 0
        for column in 0..<width {
            var run = 0
            for row in 0..<height {
                let i = row * width + column
                let a = pixels[i], b = previous.pixels[i]
                let difference = abs(Int(a.x) - Int(b.x)) + abs(Int(a.y) - Int(b.y)) + abs(Int(a.z) - Int(b.z))
                guard difference > 135 else {
                    run = 0
                    continue
                }
                changed += 1
                if changed > 320 { return false }
                run += 1
                if run > longest {
                    longest = run
                    end = row
                    start = row - run + 1
                }
            }
        }
        return (9...64).contains(longest) && start > 0 && end < height - 1
            && (start - 4...end + 4).contains(y) && changed <= longest * min(5, longest / 5 + 1)
    }
}
