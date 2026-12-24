import CoreImage
import Testing
@testable import PocketScreen

struct TextFocusSampleTests {
    @Test func distinguishesCenteredIBeamFromOtherCursors() {
        let path = CGMutablePath()
        path.addRect(CGRect(x: -2, y: -13, width: 4, height: 26))
        path.addRect(CGRect(x: -7, y: -18, width: 14, height: 5))
        path.addRect(CGRect(x: -7, y: 13, width: 14, height: 5))
        #expect(TextFocusSample.isTextCursor(CanvasCursor(shape: path)))
        #expect(!TextFocusSample.isTextCursor(CanvasCursor(shape: path, hidden: true)))
        var shift = CGAffineTransform(translationX: 9, y: 10)
        #expect(!TextFocusSample.isTextCursor(CanvasCursor(shape: path.copy(using: &shift))))
        path.addRect(CGRect(x: -6, y: -2, width: 12, height: 4))
        #expect(!TextFocusSample.isTextCursor(CanvasCursor(shape: path)))
        #expect(!TextFocusSample.isTextCursor(CanvasCursor()))
    }

    @Test func detectsCaretAppearingAndBlinkingOnSelectedDisplay() async throws {
        let plain = try frame { _ in }
        let active = try frame { context in
            context.fill(CGRect(x: 81, y: 61, width: 2, height: 22))
        }
        let plainSample = try #require(await sample(plain))
        #expect(!plainSample.focused)
        let typing = try #require(await sample(active, after: plainSample))
        #expect(typing.focused)
        #expect(await sample(plain, after: typing)?.focused == true)
        #expect(await sample(active, after: typing)?.focused == false)
    }

    @Test func ignoresSelectableTextAnimationsAndUnrelatedLines() async throws {
        let plain = try frame { _ in }
        let baseline = try #require(await sample(plain))
        #expect(await sample(plain, after: baseline, textCursor: true)?.focused == false)
        for rect in [CGRect(x: 200, y: 96, width: 1, height: 18),
                     CGRect(x: 200, y: 62, width: 16, height: 27),
                     CGRect(x: 160, y: 60, width: 130, height: 34)] {
            let changed = try frame { $0.fill(rect) }
            #expect(await sample(changed, after: baseline)?.focused == false)
        }
    }

    @Test func focusOutlineWorksOnVideoEvenWhenCaretIsOutsideCrop() async throws {
        let plain = try frame(video: true) { _ in }
        let ring = try frame(video: true) { context in
            context.setStrokeColor(CGColor(red: 0.32, green: 0.58, blue: 0.98, alpha: 1))
            context.setLineWidth(3)
            context.stroke(CGRect(x: 4, y: 50, width: 370, height: 46))
        }
        let baseline = try #require(await sample(plain))
        let outlined = try #require(await sample(ring, after: baseline))
        #expect(outlined.focused)
        #expect(await sample(ring, after: outlined)?.focused == false)
        #expect(await sample(ring, after: outlined, textCursor: true)?.focused == true)
    }

    private func sample(_ frame: DisconnectBackdrop, after previous: TextFocusSample? = nil,
                        textCursor: Bool = false) async -> TextFocusSample? {
        await TextFocusSample.read(frame, at: CGPoint(x: 221, y: 72), previous: previous, textCursor: textCursor)
    }

    private func frame(video: Bool = false, draw: (CGContext) -> Void) throws -> DisconnectBackdrop {
        let region = CGRect(x: video ? 0 : 195, y: video ? 0 : 92, width: 480, height: 320)
        let width = Int(region.maxX), height = Int(region.maxY)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: region.minX, y: region.height)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: region.size))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        draw(context)
        let image = try #require(context.makeImage())
        guard video else { return .image(image, region) }
        var buffer: CVPixelBuffer?
        let result = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        try #require(result == kCVReturnSuccess)
        let value = try #require(buffer)
        CIContext().render(CIImage(cgImage: image), to: value)
        return .video(value, region)
    }
}
