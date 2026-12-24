import CoreGraphics

struct ViewportTransform: Equatable {
    var viewport: CGSize { didSet { clampPan() } }
    var framebuffer: CGSize {
        didSet {
            // The server may deliver the new framebuffer after several local resize events.
            // Keep the same relative desktop location once those new pixels arrive.
            let oldScale = oldValue.width > 0 && oldValue.height > 0
                ? min(viewport.width / oldValue.width, viewport.height / oldValue.height) * zoom : 0
            if oldScale > 0, zoom > 1, framebuffer.width > 0, framebuffer.height > 0 {
                let center = resizeAnchor?.pixel ?? CGPoint(x: oldValue.width / 2 - pan.x / oldScale,
                                                            y: oldValue.height / 2 - pan.y / oldScale)
                let pixel = CGPoint(x: center.x * framebuffer.width / oldValue.width,
                                    y: center.y * framebuffer.height / oldValue.height)
                align(pixel, to: CGPoint(x: viewport.width / 2, y: viewport.height / 2))
            }
            resizeAnchor = nil
            clampPan()
        }
    }
    private var resizeAnchor: ResizeAnchor?
    private var unoccludedViewport: CGSize?
    private(set) var zoom: CGFloat = 1
    private(set) var pan = CGPoint.zero

    private struct ResizeAnchor: Equatable {
        let pixel: CGPoint
        let scale: CGFloat
    }

    init(viewport: CGSize, framebuffer: CGSize) {
        self.viewport = viewport
        self.framebuffer = framebuffer
    }

    var fitScale: CGFloat { fitScale(in: viewport) }

    private func fitScale(in size: CGSize) -> CGFloat {
        guard framebuffer.width > 0, framebuffer.height > 0 else { return 0 }
        return min(size.width / framebuffer.width, size.height / framebuffer.height)
    }

    private var maximumZoom: CGFloat {
        guard fitScale > 0, let unoccludedViewport else { return 5 }
        return max(1, fitScale(in: unoccludedViewport) / fitScale) * 5
    }

    var scale: CGFloat { fitScale * zoom }

    var frame: CGRect {
        let size = CGSize(width: framebuffer.width * scale, height: framebuffer.height * scale)
        return CGRect(x: (viewport.width - size.width) / 2 + pan.x,
                      y: (viewport.height - size.height) / 2 + pan.y, width: size.width, height: size.height)
    }

    func screenPoint(_ pixel: CGPoint) -> CGPoint {
        CGPoint(x: frame.minX + pixel.x * scale, y: frame.minY + pixel.y * scale)
    }

    func framebufferPoint(_ point: CGPoint) -> CGPoint {
        guard scale > 0 else { return .zero }
        return clampedPixel(CGPoint(x: (point.x - frame.minX) / scale, y: (point.y - frame.minY) / scale))
    }

    func clampedPixel(_ pixel: CGPoint) -> CGPoint {
        CGPoint(x: min(max(0, pixel.x), max(0, framebuffer.width - 1)),
                y: min(max(0, pixel.y), max(0, framebuffer.height - 1)))
    }

    var centerPixel: CGPoint {
        framebufferPoint(CGPoint(x: viewport.width / 2, y: viewport.height / 2))
    }

    func isVisible(_ pixel: CGPoint) -> Bool {
        scale > 0 && CGRect(origin: .zero, size: framebuffer).contains(pixel)
            && CGRect(origin: .zero, size: viewport).contains(screenPoint(pixel))
    }

    /// Match Client uses two framebuffer pixels per Mac point. While typing,
    /// aim for a 1:1 point scale, without zooming out an already magnified view.
    mutating func focusForTyping(at pixel: CGPoint) {
        guard scale > 0 else { return }
        resizeAnchor = ResizeAnchor(pixel: clampedPixel(pixel), scale: max(0.5, scale))
        applyResizeAnchor()
    }

    mutating func resize(to size: CGSize, unoccluded: CGSize? = nil) {
        guard viewport != size || unoccludedViewport != unoccluded,
              size.width > 0, size.height > 0 else { return }
        if resizeAnchor == nil, zoom > 1, scale > 0 {
            resizeAnchor = ResizeAnchor(pixel: centerPixel, scale: scale)
        }
        viewport = size
        unoccludedViewport = unoccluded
        applyResizeAnchor()
    }

    private mutating func applyResizeAnchor() {
        guard let resizeAnchor, fitScale > 0 else { return }
        // Keyboard and unlock bars shorten the clip, without lowering the zoom ceiling.
        zoom = min(max(resizeAnchor.scale / fitScale, 1), maximumZoom)
        align(resizeAnchor.pixel, to: CGPoint(x: viewport.width / 2, y: viewport.height / 2))
    }

    mutating func magnify(by multiplier: CGFloat, around anchor: CGPoint) {
        magnify(by: multiplier, from: anchor, to: anchor)
    }

    mutating func magnify(by multiplier: CGFloat, from anchor: CGPoint, to destination: CGPoint) {
        guard scale > 0, multiplier.isFinite else { return }
        resizeAnchor = nil
        let pixel = framebufferPoint(anchor)
        let oldPosition = screenPoint(pixel)
        zoom = min(max(zoom * multiplier, 1), maximumZoom)
        align(pixel, to: CGPoint(x: oldPosition.x + destination.x - anchor.x,
                                 y: oldPosition.y + destination.y - anchor.y))
    }

    mutating func translate(by delta: CGPoint) {
        resizeAnchor = nil
        pan.x += delta.x
        pan.y += delta.y
        clampPan()
    }

    mutating func reset() {
        resizeAnchor = nil
        zoom = 1
        pan = .zero
    }

    private mutating func align(_ pixel: CGPoint, to position: CGPoint) {
        let current = screenPoint(pixel)
        pan.x += position.x - current.x
        pan.y += position.y - current.y
        clampPan()
    }

    private mutating func clampPan() {
        let maxX = max(0, (framebuffer.width * scale - viewport.width) / 2)
        let maxY = max(0, (framebuffer.height * scale - viewport.height) / 2)
        pan.x = min(max(-maxX, pan.x), maxX)
        pan.y = min(max(-maxY, pan.y), maxY)
    }
}
