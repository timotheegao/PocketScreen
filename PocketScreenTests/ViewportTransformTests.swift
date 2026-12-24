import CoreGraphics
import Testing
import UIKit
@testable import PocketScreen

struct ViewportTransformTests {
    @MainActor @Test func dismantlingReplacedCanvasPreservesCurrentRendererAndScale() throws {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let old = RemoteCanvas(client: client)
        let new = RemoteCanvas(client: client)
        let frame = try #require(client.framebufferLayer)
        for canvas in [old, new] {
            canvas.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
            canvas.configure(size: client.framebufferSize, mode: .trackpad, resetCounter: 0,
                             allowsInput: true, onInteraction: {})
            canvas.layoutIfNeeded()
        }
        old.frame.size = CGSize(width: 100, height: 100)
        old.layoutIfNeeded()
        old.detach()
        #expect(frame.superlayer?.superlayer === new.layer)
        #expect(frame.contentsScale == new.traitCollection.displayScale)
        #expect(frame.bounds.size == CGSize(width: 320, height: 208))
        new.detach()
        #expect(frame.superlayer == nil)
    }

    @MainActor @Test func cursorObservationLeavesFramebufferLayoutUntouched() async throws {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let canvas = RemoteCanvas(client: client)
        canvas.frame.size = CGSize(width: 320, height: 240)
        canvas.configure(size: client.framebufferSize, mode: .trackpad, resetCounter: 0,
                         allowsInput: true, generation: client.attemptGeneration, onInteraction: {})
        canvas.layoutIfNeeded()
        let cursor = try #require(canvas.layer.sublayers?.dropFirst().first)
        let layouts = client.framebufferLayouts
        #expect(!cursor.isHidden)
        client.cursor = CanvasCursor(hidden: true)
        for _ in 0..<20 where !cursor.isHidden { await Task.yield() }
        #expect(cursor.isHidden)
        #expect(client.framebufferLayouts == layouts)
        canvas.detach()
    }

    @MainActor @Test func detachingCancelsMomentumAndReleasesDragBeforeNextTick() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let client = RecordingMockSessionClient(drawDesktop: false)
        var canvas: RemoteCanvas? = RemoteCanvas(client: client)
        weak let released = canvas
        let size = CGRect(x: 0, y: 0, width: 400, height: 300)
        func start() throws {
            let canvas = try #require(canvas)
            canvas.frame = size
            window.addSubview(canvas)
            canvas.configure(size: client.framebufferSize, mode: .trackpad, resetCounter: 0,
                             allowsInput: true, generation: client.attemptGeneration, onInteraction: {})
            canvas.layoutIfNeeded()
            canvas.finishTouch([.scrollBegan(at: .zero, delta: .zero, timestamp: 0),
                           .scrollChanged(CGPoint(x: 10, y: 0), timestamp: 0.02),
                           .scrollEnded(.zero, timestamp: 0.03)])
            #expect(canvas.displayLink != nil)
        }
        try start()
        canvas?.removeFromSuperview()
        #expect(canvas?.displayLink == nil)
        try start()
        canvas?.touchesCancelled([], with: nil)
        #expect(canvas?.displayLink == nil)
        try start()
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        #expect(canvas?.displayLink == nil)
        try start()
        client.attemptGeneration += 1
        canvas?.configure(size: client.framebufferSize, mode: .trackpad, resetCounter: 0,
                          allowsInput: true, generation: client.attemptGeneration, onInteraction: {})
        #expect(canvas?.displayLink == nil)
        canvas?.finishTouch([.dragBegan(.zero)])
        canvas?.removeFromSuperview()
        #expect(client.events.suffix(2).map { $0.components(separatedBy: ":")[1] } == ["1", "0"])
        canvas = nil
        // UIKit releases transient layer and responder ownership after the layout transaction.
        for _ in 0..<50 where released != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(released == nil)
    }

    @MainActor @Test func cursorHotspotUsesFramebufferPixelsOnceAtEachScale() async throws {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let canvas = RemoteCanvas(client: client)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = try #require(UIGraphicsImageRenderer(size: CGSize(width: 64, height: 40), format: format)
            .image { $0.fill(CGRect(x: 0, y: 0, width: 64, height: 40)) }.cgImage)
        let hotspot = CGPoint(x: 8, y: 12)
        let path = CGPath(rect: CGRect(x: -8, y: -12, width: 64, height: 40), transform: nil)
        for pixels in [CGSize(width: 5120, height: 2880), CGSize(width: 2048, height: 3712)] {
            canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 700)
            canvas.configure(size: pixels, mode: .trackpad, resetCounter: 0, allowsInput: true, onInteraction: {})
            canvas.layoutIfNeeded()
            var transform = ViewportTransform(viewport: canvas.bounds.size, framebuffer: pixels)
            let center = CGPoint(x: 200, y: 350)
            for factor in [CGFloat(1), 2, 0.5] {
                canvas.finishTouch([.viewport(from: center, to: center, multiplier: factor)])
                transform.magnify(by: factor, around: center)
                let layers = try #require(canvas.layer.sublayers?[1].sublayers)
                let layoutCount = client.framebufferLayouts
                client.cursor = CanvasCursor(image: image, hotspot: hotspot)
                for _ in 0..<100 where layers[1].isHidden { await Task.yield() }
                let scale = transform.scale
                let expected = CGRect(x: -8 * scale, y: -12 * scale, width: 64 * scale, height: 40 * scale)
                #expect(layers[1].frame == expected)
                client.cursor = CanvasCursor(shape: path, hotspot: hotspot)
                for _ in 0..<100 where layers[0].isHidden { await Task.yield() }
                #expect(layers[0].position == .zero)
                #expect(layers[0].affineTransform().a == scale)
                #expect(client.framebufferLayouts == layoutCount)
            }
        }
        canvas.detach()
    }

    @Test func keyboardAndRotationPreserveMagnifiedCenterAndEffectiveScale() {
        var transform = ViewportTransform(viewport: CGSize(width: 400, height: 700),
                                          framebuffer: CGSize(width: 1600, height: 1000))
        transform.magnify(by: 3.2, around: CGPoint(x: 220, y: 370))
        transform.translate(by: CGPoint(x: 32, y: -25))
        let pixel = transform.framebufferPoint(CGPoint(x: 200, y: 350))
        let scale = transform.scale
        let portrait = CGSize(width: 400, height: 700)
        let landscape = CGSize(width: 760, height: 350)
        for (size, unoccluded) in [(CGSize(width: 400, height: 370), portrait), (portrait, portrait),
                                   (landscape, landscape), (CGSize(width: 760, height: 110), landscape),
                                   (portrait, portrait)] {
            transform.resize(to: size, unoccluded: unoccluded)
            let center = transform.framebufferPoint(CGPoint(x: size.width / 2, y: size.height / 2))
            #expect(abs(center.x - pixel.x) < 0.00001)
            #expect(abs(center.y - pixel.y) < 0.00001)
            #expect(abs(transform.scale - scale) < 0.00001)
        }
        transform.reset()
        #expect(transform.zoom == 1 && transform.pan == .zero)
    }

    @Test func aTemporaryScaleClampPreservesTheZoomForTheNextResize() {
        let portrait = CGSize(width: 350, height: 650)
        var transform = ViewportTransform(viewport: portrait, framebuffer: CGSize(width: 1600, height: 900))
        transform.magnify(by: 1.35, around: CGPoint(x: 170, y: 320))
        let previous = transform
        transform.resize(to: CGSize(width: 900, height: 400))
        #expect(transform.zoom == 1)
        transform.resize(to: portrait)
        #expect(abs(transform.scale - previous.scale) < 0.00001)
        #expect(abs(transform.pan.x - previous.pan.x) < 0.00001)
    }

    @Test func iPadResizingPreservesFitAndMagnifiedAnchorAcrossNewFramebuffer() {
        let landscape = CGSize(width: 1210, height: 762)
        let portrait = CGSize(width: 834, height: 1138)
        let split = CGSize(width: 510, height: 780)
        var fit = ViewportTransform(viewport: landscape, framebuffer: CGSize(width: 2416, height: 1520))
        fit.resize(to: portrait, unoccluded: portrait)
        #expect(fit.zoom == 1 && fit.pan == .zero)
        #expect(abs(fit.frame.width - portrait.width) < 0.001)
        fit.resize(to: landscape, unoccluded: landscape)
        fit.magnify(by: 3, around: CGPoint(x: 700, y: 430))
        let anchor = fit.framebufferPoint(CGPoint(x: landscape.width / 2, y: landscape.height / 2))
        for visible in [portrait, split, CGSize(width: 510, height: 390)] {
            fit.resize(to: visible, unoccluded: visible == portrait ? portrait : split)
            let current = fit.framebufferPoint(CGPoint(x: visible.width / 2, y: visible.height / 2))
            #expect(abs(current.x - anchor.x) < 0.001 && abs(current.y - anchor.y) < 0.001)
        }
        let old = fit.framebuffer
        fit.framebuffer = CGSize(width: 1024, height: 1568)
        let center = fit.framebufferPoint(CGPoint(x: 255, y: 195))
        #expect(abs(center.x / fit.framebuffer.width - anchor.x / old.width) < 0.001)
        #expect(abs(center.y / fit.framebuffer.height - anchor.y / old.height) < 0.001)
    }

    @Test func portraitAspectFitAndInverse() {
        let transform = ViewportTransform(viewport: CGSize(width: 400, height: 800),
                                          framebuffer: CGSize(width: 1600, height: 900))
        #expect(transform.frame == CGRect(x: 0, y: 287.5, width: 400, height: 225))
        #expect(transform.framebufferPoint(CGPoint(x: 100, y: 400)) == CGPoint(x: 400, y: 450))
        #expect(transform.framebufferPoint(CGPoint(x: 420, y: 200)) == CGPoint(x: 1599, y: 0))
    }

    @Test func landscapeAspectFitAndInverse() {
        let transform = ViewportTransform(viewport: CGSize(width: 900, height: 400),
                                          framebuffer: CGSize(width: 1600, height: 1000))
        #expect(transform.frame == CGRect(x: 130, y: 0, width: 640, height: 400))
        let pixel = CGPoint(x: 800, y: 500)
        #expect(transform.framebufferPoint(transform.screenPoint(pixel)) == pixel)
    }

    @Test func anchoredZoomClampsScaleAndPanThroughResize() {
        var transform = ViewportTransform(viewport: CGSize(width: 400, height: 800),
                                         framebuffer: CGSize(width: 400, height: 400))
        let anchor = CGPoint(x: 125, y: 400)
        let pixel = transform.framebufferPoint(anchor)
        transform.magnify(by: 4, around: anchor)
        #expect(transform.zoom == 4)
        #expect(transform.screenPoint(pixel) == anchor)
        transform.translate(by: CGPoint(x: 10_000, y: -10_000))
        #expect(transform.pan == CGPoint(x: 600, y: -400))
        transform.magnify(by: 10, around: anchor)
        #expect(transform.zoom == 5)
        transform.viewport = CGSize(width: 900, height: 300)
        #expect(abs(transform.pan.x) <= 300)
        #expect(abs(transform.pan.y) <= 600)
        transform.magnify(by: 0.001, around: anchor)
        #expect(transform.zoom == 1)
        #expect(transform.pan == .zero)
    }
}

extension ViewportTransformTests {
    @MainActor @Test func localCursorOutrunsServerEchoAndCancelsMotionOnGenerationChange() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let client = RecordingMockSessionClient(drawDesktop: false)
        let canvas = RemoteCanvas(client: client)
        canvas.frame.size = client.framebufferSize
        window.addSubview(canvas)
        defer { canvas.detach(); canvas.removeFromSuperview() }
        func configure() {
            canvas.configure(size: client.framebufferSize, mode: .trackpad, resetCounter: 0, allowsInput: true,
                             generation: client.attemptGeneration, onInteraction: {})
        }
        configure()
        canvas.layoutIfNeeded()
        let cursor = try #require(canvas.layer.sublayers?.dropFirst().first)
        let old = CGPoint(x: 520, y: 350), latest = CGPoint(x: 600, y: 350)
        canvas.updateHover(at: old, active: true)
        canvas.flushMotion()
        canvas.updateHover(at: latest, active: true)
        #expect(cursor.position == latest)
        client.remotePointer = old
        try await Task.sleep(for: .milliseconds(30))
        #expect(cursor.position == latest)
        try await Task.sleep(for: .milliseconds(100))
        #expect(cursor.position == latest)
        let warp = CGPoint(x: 130, y: 440)
        client.remotePointer = warp
        for _ in 0..<25 where cursor.position != warp { await Task.yield() }
        #expect(cursor.position == warp)
        let count = client.events.count
        canvas.updateHover(at: .zero, active: true)
        client.attemptGeneration += 1
        configure()
        canvas.flushMotion()
        #expect(client.events.count == count)
        #expect(cursor.animation(forKey: "correction") == nil)
    }
}

extension ViewportTransformTests {
    @Test func immersiveRotationRetargetsWhenTheRemoteResizeArrives() {
        let landscape = CGSize(width: 1210, height: 834)
        let portrait = CGSize(width: 834, height: 1210)
        var transform = ViewportTransform(viewport: landscape, framebuffer: CGSize(width: 2416, height: 1664))
        transform.fillsScreen = true
        transform.reset()
        for size in [portrait, landscape] {
            transform.resize(to: size)
            #expect(transform.frame.width >= size.width - 0.01 && transform.frame.height >= size.height - 0.01)
            transform.framebuffer = size == portrait ? CGSize(width: 1664, height: 2416) : CGSize(width: 2416, height: 1664)
            #expect(transform.zoom < 1.01)
            #expect(transform.pan == .zero)
            let tap = CGPoint(x: 35, y: 42)
            let mapped = transform.screenPoint(transform.framebufferPoint(tap))
            #expect(abs(tap.x - mapped.x) < 0.001 && abs(tap.y - mapped.y) < 0.001)
        }
        transform.magnify(by: 2, around: CGPoint(x: 610, y: 450))
        transform.resize(to: portrait)
        transform.framebuffer = CGSize(width: 1664, height: 2416)
        #expect(transform.zoom > 1.5)
        transform.fillsScreen = false
        transform.reset()
        #expect(transform.zoom == 1)
    }
}
