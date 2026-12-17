import CoreImage
import rootshellVNC

enum DisconnectBackdrop: @unchecked Sendable {
    case image(CGImage, CGRect)
    case video(CVPixelBuffer, CGRect)

    @MainActor
    init?(session: VNCSession, presentation: CanvasPresentation) {
        switch presentation.path {
        case .video:
            guard let frame = session.videoBandRenderer.latestComposedFrame else { return nil }
            // The video surface already contains just the selected display.
            // Standard surfaces below still use global framebuffer coordinates.
            self = .video(frame, CGRect(origin: .zero, size: presentation.region.size))
        case .standard:
            let renderer = session.standardFramebufferRenderer
            if let buffer = renderer.latestPresentedSurface?.makeRetainedPixelBufferForReading() {
                self = .video(buffer, presentation.region)
            } else if renderer.latestPresentedSurface == nil, let image = renderer.makeCurrentCGImage() {
                self = .image(image, presentation.region)
            } else { return nil }
        case nil: return nil
        }
    }

    private func selectedImage(maxDimension: CGFloat) -> CIImage? {
        let input: CIImage
        let region: CGRect
        switch self {
        case .image(let image, let crop):
            input = CIImage(cgImage: image)
            region = crop
        case .video(let buffer, let crop):
            input = CIImage(cvPixelBuffer: buffer)
            region = crop
        }
        let crop = CGRect(x: region.minX, y: input.extent.maxY - region.maxY,
                          width: region.width, height: region.height).intersection(input.extent)
        guard !crop.isEmpty, !crop.isNull else { return nil }
        let scale = min(1, maxDimension / max(crop.width, crop.height))
        return input.cropped(to: crop).transformed(by: .init(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: .init(scaleX: scale, y: scale))
    }

    private static let inspectionContext = CIContext(options: [.cacheIntermediates: false])

    func desktopEvidence() -> DesktopEvidence? {
        guard let scaled = selectedImage(maxDimension: 2560),
              let image = Self.inspectionContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return .image(image)
    }

    func render(software: Bool = false) -> CGImage? {
        guard let scaled = selectedImage(maxDimension: 960) else { return nil }
        let blurred = scaled.clampedToExtent().applyingGaussianBlur(sigma: 12).cropped(to: scaled.extent)
        let shade = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.45)).cropped(to: scaled.extent)
        let context = CIContext(options: [.useSoftwareRenderer: software, .cacheIntermediates: false])
        return context.createCGImage(shade.composited(over: blurred), from: scaled.extent)
    }
}
