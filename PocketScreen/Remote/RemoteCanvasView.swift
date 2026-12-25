import UIKit
import SwiftUI

struct RemoteCanvasView: UIViewRepresentable {
    let client: any RemoteSessionClient
    let presentation: CanvasPresentation
    let generation: UInt64
    let mode: InputMode
    let resetCounter: Int
    let allowsInput: Bool
    var coveredBelow = false
    let fillingPassword: Bool
    let onInteraction: () -> Void
    var onDesktopGesture: (DesktopGesture) -> Void = { _ in }
    var onDirectClick: (CGPoint, CGPoint) -> Void = { _, _ in }
    var fillsScreen = true

    func makeUIView(context: Context) -> RemoteCanvas {
        RemoteCanvas(client: client)
    }

    func updateUIView(_ view: RemoteCanvas, context: Context) {
        view.configure(size: presentation.region.size, mode: mode, resetCounter: resetCounter,
                       allowsInput: allowsInput, generation: generation, coveredBelow: coveredBelow,
                       fillingPassword: fillingPassword, fillsScreen: fillsScreen,
                       onDesktopGesture: onDesktopGesture, onDirectClick: onDirectClick,
                       onInteraction: onInteraction)
    }

    static func dismantleUIView(_ view: RemoteCanvas, coordinator: Void) {
        view.detach()
    }
}

final class RemoteCanvas: UIView, UIPointerInteractionDelegate {
    private let client: any RemoteSessionClient
    private let surface = CALayer()
    private let cursorLayer = CALayer()
    private let cursorShape = CAShapeLayer()
    private let cursorImage = CALayer()
    private let tapLayer = CAShapeLayer()
    private var cursor = CanvasCursor()
    private var cursorObservationID = UUID()
    private var attached = false
    private weak var frameLayer: CALayer?
    private weak var fadingLayer: CALayer?
    private var viewportTransform = ViewportTransform(viewport: .zero, framebuffer: .zero)
    private var pointer = CGPoint.zero
    private var prediction = CursorPrediction()
    private var pendingPointer: (point: CGPoint, mask: UInt8)?
    private var pendingScroll: CGPoint?
    private var inputLink: UIUpdateLink?
    private var lastTick: CFTimeInterval?
    private var scrollTarget = CGPoint.zero
    private var scrollFactor: CGFloat = 1
    private var mode = InputMode.trackpad
    private var resetCounter = 0
    private var heldMask: UInt8 = 0
    private var motion = TouchMotion()
    private var trackpad = TrackpadMotion()
    private var scroll = ScrollMotion()
    private var touchesInOrder: [UITouch] = []
    private var ignoresCurrentContacts = false
    private var holdTask: Task<Void, Never>?
    private var edgeVelocity = CGPoint.zero
    private(set) var displayLink: CADisplayLink?
    private var hovering = false
    private var mouseScrolling = false
    private var onInteraction: () -> Void = {}
    private var onDesktopGesture: (DesktopGesture) -> Void = { _ in }
    private var onDirectClick: (CGPoint, CGPoint) -> Void = { _, _ in }
    private var allowsInput = false

    private lazy var wheel = UIPanGestureRecognizer(target: self, action: #selector(mouseWheel(_:)))
    private lazy var feedback = UIImpactFeedbackGenerator(style: .light, view: self)
    private var coveredBelow = false
    private var fillingPassword = false
    private var contactObserver: TouchDownObserver?

    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    init(client: any RemoteSessionClient) {
        self.client = client
        super.init(frame: .zero)
        backgroundColor = UIColor(white: 0.035, alpha: 1)
        clipsToBounds = true
        isMultipleTouchEnabled = true
        isAccessibilityElement = true
        accessibilityIdentifier = "remote.canvas"
        accessibilityLabel = String(localized: "Remote Desktop")

        layer.addSublayer(surface)
        layer.addSublayer(cursorLayer)
        cursorLayer.addSublayer(cursorShape)
        cursorImage.anchorPoint = .zero
        cursorLayer.addSublayer(cursorImage)
        layer.addSublayer(tapLayer)
        tapLayer.path = UIBezierPath(ovalIn: CGRect(x: -6, y: -6, width: 12, height: 12)).cgPath
        tapLayer.fillColor = UIColor.black.withAlphaComponent(0.35).cgColor
        tapLayer.strokeColor = UIColor.white.cgColor
        tapLayer.lineWidth = 1.25
        tapLayer.opacity = 0
        tapLayer.shadowOpacity = 0.4
        tapLayer.shadowRadius = 2

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(mouseHover(_:)))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        hover.cancelsTouchesInView = false
        addGestureRecognizer(hover)
        addInteraction(UIPointerInteraction(delegate: self))
        wheel.allowedTouchTypes = []
        wheel.allowedScrollTypesMask = .all
        addGestureRecognizer(wheel)

        registerForTraitChanges([UITraitDisplayScale.self]) { (view: RemoteCanvas, _) in
            view.layoutSurface()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive),
                                               name: UIApplication.willResignActiveNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    isolated deinit {
        inputLink?.isEnabled = false
        displayLink?.invalidate()
        holdTask?.cancel()
        if let contactObserver { contactObserver.view?.removeGestureRecognizer(contactObserver) }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if let window, window !== newWindow {
            fillingPassword = false
            suspendInput()
            touchesInOrder.removeAll()
            ignoresCurrentContacts = false
        }
        super.willMove(toWindow: newWindow)
    }

    func configure(size: CGSize, mode: InputMode, resetCounter: Int, allowsInput: Bool,
                   generation: UInt64 = 0, coveredBelow: Bool = false, fillingPassword: Bool = false,
                   fillsScreen: Bool = false,
                   onDesktopGesture: @escaping (DesktopGesture) -> Void = { _ in },
                   onDirectClick: @escaping (CGPoint, CGPoint) -> Void = { _, _ in },
                   onInteraction: @escaping () -> Void) {
        if !attached {
            attached = true
            // Flush once at the end of this UIKit update, without waiting for
            // the next display tick. Button and phase changes are barriers.
            let link = UIUpdateLink(view: self)
            link.addAction(to: .beforeCATransactionCommit) { [weak self] _, _ in self?.flushMotion() }
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.isEnabled = true
            inputLink = link
            observeCursor()
            observeRemotePointer()
        }
        if self.coveredBelow != coveredBelow { setNeedsLayout() }
        self.coveredBelow = coveredBelow
        self.fillingPassword = fillingPassword
        self.onInteraction = onInteraction
        self.onDesktopGesture = onDesktopGesture
        self.onDirectClick = onDirectClick
        if motion.generation != generation {
            suspendInput(send: false)
            prediction = CursorPrediction()
            motion.setGeneration(generation)
        } else if self.mode != mode || (self.allowsInput && !allowsInput)
                    || viewportTransform.framebuffer != size || self.resetCounter != resetCounter
                    || viewportTransform.fillsScreen != fillsScreen {
            suspendInput()
        }
        reconcileDisplayLink()
        self.mode = mode
        self.allowsInput = allowsInput
        var geometryChanged = false
        if frameLayer !== client.framebufferLayer {
            // A replacement layer is exposed only after its first real frame.
            // Keep the old picture underneath while the new surface fades in.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            finishHandoff()
            let previous = frameLayer
            frameLayer = client.framebufferLayer
            if let frameLayer { surface.addSublayer(frameLayer) }
            if let previous, previous.superlayer === surface {
                if let frameLayer, !UIAccessibility.isReduceMotionEnabled {
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 0
                    fade.toValue = 1
                    fade.duration = 0.10
                    fadingLayer = previous
                    let retiring = ObjectIdentifier(previous)
                    CATransaction.setCompletionBlock { [weak self] in
                        Task { @MainActor in
                            guard let self, let fadingLayer = self.fadingLayer,
                                  ObjectIdentifier(fadingLayer) == retiring else { return }
                            self.finishHandoff()
                        }
                    }
                    frameLayer.add(fade, forKey: "handoff")
                } else {
                    previous.removeFromSuperlayer()
                }
            }
            CATransaction.commit()
            geometryChanged = true
        }
        viewportTransform.pixelStep = client.presentation.scale
        if viewportTransform.framebuffer != size {
            let old = viewportTransform.framebuffer
            if old.width > 0, old.height > 0 {
                pointer = CGPoint(x: pointer.x * size.width / old.width, y: pointer.y * size.height / old.height)
            } else {
                pointer = CGPoint(x: size.width / 2, y: size.height / 2)
            }
            pendingPointer = nil
            if pendingScroll == nil { inputLink?.requiresContinuousUpdates = false }
            accessibilityValue = size == .zero ? nil : "\(Int(size.width)) × \(Int(size.height))"
            prediction = CursorPrediction()
            viewportTransform.framebuffer = size
            pointer = viewportTransform.clampedPixel(pointer)
            geometryChanged = true
        }
        if self.resetCounter != resetCounter || viewportTransform.fillsScreen != fillsScreen {
            self.resetCounter = resetCounter
            viewportTransform.fillsScreen = fillsScreen
            viewportTransform.reset()
            edgeVelocity = .zero
            reconcileDisplayLink()
            geometryChanged = true
        }
        if geometryChanged { layoutSurface() }
        updateCursorPosition()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if viewportTransform.viewport != .zero, viewportTransform.viewport != bounds.size {
            // Never turn coordinates from before rotation into a click after it.
            suspendInput()
        }
        let unoccluded: CGSize?
        if attached, let window, frameLayer == nil || frameLayer?.superlayer === surface {
            // The client canvas extends behind the system insets. Floating
            // overlays never participate in remote display negotiation.
            let size = coveredBelow
                ? MatchClientViewport.size(canvas: convert(bounds, to: window), safeWindow: window.bounds, coveredBelow: true)
                : bounds.size
            unoccluded = size
            client.updateViewport(size, scene: window.windowScene)
        } else {
            unoccluded = nil
        }
        viewportTransform.resize(to: bounds.size, unoccluded: unoccluded)
        layoutSurface()
    }

    private func layoutSurface() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.frame = viewportTransform.frame
        if frameLayer?.superlayer === surface {
            client.layoutFramebuffer(in: surface.bounds, scale: traitCollection.displayScale)
        }
        applyCursorScale()
        CATransaction.commit()
        updateCursorPosition()
    }

    private static let arrow: CGPath = {
        let path = CGMutablePath()
        path.addLines(between: [.zero, CGPoint(x: 2, y: 19), CGPoint(x: 6.5, y: 14.5), CGPoint(x: 10, y: 21),
                                CGPoint(x: 13, y: 19), CGPoint(x: 9.5, y: 12.5), CGPoint(x: 16, y: 12)])
        path.closeSubpath()
        return path
    }()

    private func observeCursor() {
        let id = cursorObservationID
        cursor = withObservationTracking { client.cursor } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.attached, self.cursorObservationID == id else { return }
                self.observeCursor()
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorImage.contents = cursor.image
        cursorImage.isHidden = cursor.image == nil
        cursorShape.path = cursor.shape ?? Self.arrow
        cursorShape.isHidden = cursor.image != nil
        cursorShape.fillColor = UIColor.black.cgColor
        cursorShape.strokeColor = UIColor.white.cgColor
        cursorShape.lineWidth = 1.35
        cursorShape.lineJoin = .round
        cursorShape.shadowOpacity = 0.45
        cursorShape.shadowRadius = 2
        applyCursorScale()
        CATransaction.commit()
        updateCursorPosition()
    }

    private func observeRemotePointer() {
        let id = cursorObservationID
        let point = withObservationTracking { client.remotePointer } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.attached, self.cursorObservationID == id else { return }
                self.observeRemotePointer()
            }
        }
        guard let point, ready, heldMask == 0, !mouseScrolling, !scroll.isCoasting else { return }
        prediction.receive(point, at: CACurrentMediaTime())
        reconcilePointer()
        reconcileDisplayLink()
    }

    private func reconcilePointer() {
        guard let point = prediction.takeCorrection(at: CACurrentMediaTime()), pointer != point else { return }
        let start = cursorLayer.presentation()?.position ?? cursorLayer.position
        pointer = viewportTransform.clampedPixel(point)
        updateCursorPosition()
        if !UIAccessibility.isReduceMotionEnabled {
            let correction = CABasicAnimation(keyPath: "position")
            correction.fromValue = start
            correction.toValue = cursorLayer.position
            correction.duration = 0.055
            correction.timingFunction = CAMediaTimingFunction(name: .easeOut)
            cursorLayer.add(correction, forKey: "correction")
        }
    }

    private func applyCursorScale() {
        let scale = viewportTransform.scale
        if let image = cursor.image {
            cursorImage.frame = CGRect(x: -cursor.hotspot.x * scale, y: -cursor.hotspot.y * scale,
                                       width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        }
        if cursor.shape != nil {
            cursorShape.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
            // The decoder builds its silhouette in hotspot-relative pixel coordinates.
            cursorShape.position = .zero
        } else {
            cursorShape.setAffineTransform(.identity)
            cursorShape.position = .zero
        }
    }

    private func updateCursorPosition() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.position = viewportTransform.screenPoint(pointer)
        cursorLayer.isHidden = frameLayer == nil || viewportTransform.scale <= 0 || cursor.hidden || !client.isInputReady
            || (mode == .directTouch && !hovering)
        CATransaction.commit()
    }

    private func showTap(at location: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tapLayer.position = location
        if !UIAccessibility.isReduceMotionEnabled {
            let expansion = CABasicAnimation(keyPath: "transform.scale")
            expansion.fromValue = 0.75
            expansion.toValue = 1.7
            expansion.duration = 0.22
            expansion.timingFunction = CAMediaTimingFunction(name: .easeOut)
            tapLayer.add(expansion, forKey: "pulse")
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.82
        fade.toValue = 0
        fade.duration = 0.22
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        tapLayer.add(fade, forKey: "tap")
        CATransaction.commit()
    }

    func detach() {
        attached = false
        fillingPassword = false
        cursorObservationID = UUID()
        inputLink?.isEnabled = false
        inputLink = nil
        suspendInput()
        onInteraction = {}
        onDesktopGesture = { _ in }
        onDirectClick = { _, _ in }
        touchesInOrder.removeAll()
        ignoresCurrentContacts = false
        detachFramebuffer()
    }

    private func finishHandoff() {
        if fadingLayer?.superlayer === surface { fadingLayer?.removeFromSuperlayer() }
        fadingLayer = nil
    }

    private func detachFramebuffer() {
        finishHandoff()
        if frameLayer?.superlayer === surface { frameLayer?.removeFromSuperlayer() }
        frameLayer = nil
    }

    @objc private func willResignActive() { suspendInput() }

    private var ready: Bool {
        window != nil && attached && allowsInput && client.isInputReady && motion.generation == client.attemptGeneration
            && viewportTransform.scale > 0
    }

    private func suspendInput(send: Bool = true) {
        pendingPointer = nil
        pendingScroll = nil
        inputLink?.requiresContinuousUpdates = false
        prediction = CursorPrediction()
        cursorLayer.removeAnimation(forKey: "correction")
        holdTask?.cancel()
        holdTask = nil
        _ = motion.cancel()
        ignoresCurrentContacts = !touchesInOrder.isEmpty
        let ending = scroll.cancel()
        let current = motion.generation == client.attemptGeneration
        if send && current {
            releaseDrag()
            emit(ending)
        }
        heldMask = 0
        edgeVelocity = .zero
        hovering = false
        mouseScrolling = false
        tapLayer.removeAllAnimations()
        reconcileDisplayLink()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        let wasEmpty = touchesInOrder.isEmpty
        touchesInOrder.append(contentsOf: touches)
        if !ready {
            ignoresCurrentContacts = true
            return
        }
        let wasSensitive = fillingPassword
        onInteraction()
        if wasSensitive { ignoresCurrentContacts = true }
        guard !ignoresCurrentContacts else { return }
        if touchesInOrder.contains(where: { ($0.type == .indirectPointer) != (touch.type == .indirectPointer) }) {
            suspendInput()
            return
        }
        // Stop coasting on contact, before waiting to classify the new gesture.
        let stoppingMomentum = mode == .directTouch && scroll.shouldBrakeOnTap
        interruptCoast()
        if mouseScrolling {
            let ending = scroll.cancel()
            emit(ending)
            mouseScrolling = false
        }
        holdTask?.cancel()
        edgeVelocity = .zero
        let points = touchLocations
        if touch.type == .indirectPointer {
            if wasEmpty, viewportTransform.frame.contains(points[0]) {
                hovering = true
                pointer = viewportTransform.framebufferPoint(points[0])
                heldMask = event?.buttonMask.contains(.secondary) == true ? 4 : 1
                sendPointer(mask: heldMask)
            }
        } else {
            if hovering {
                hovering = false
                updateCursorPosition()
            }
            let actions = motion.touchDown(points, at: touch.timestamp, stoppingMomentum: stoppingMomentum,
                                           pansViewport: viewportTransform.zoom > 1.02)
            handle(actions)
            if wasEmpty && motion.canHold {
                trackpad.begin(at: points[0], time: touch.timestamp)
                let generation = motion.generation
                let delay = TouchMotion.holdDuration(for: mode)
                holdTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let self, self.ready, self.motion.generation == generation else { return }
                    let time = ProcessInfo.processInfo.systemUptime
                    let actions = self.motion.hold(at: time, mode: self.mode)
                    if !actions.isEmpty, let point = self.touchLocations.first {
                        self.trackpad.begin(at: point, time: time)
                    }
                    self.handle(actions)
                    self.reconcileDisplayLink()
                }
            }
        }
        reconcileDisplayLink()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard ready, !ignoresCurrentContacts, let touch = touches.first, touchesInOrder.contains(touch) else { return }
        if touch.type == .indirectPointer {
            guard heldMask != 0 else { return }
            pointer = viewportTransform.framebufferPoint(touch.location(in: self))
            sendPointer(mask: heldMask, motion: true)
            return
        }
        if touchesInOrder.count == 1, let samples = event?.coalescedTouches(for: touch), !samples.isEmpty {
            for sample in samples {
                processTouchMove([sample.location(in: self)], at: sample.timestamp)
            }
        } else {
            processTouchMove(touchLocations, at: touches.map(\.timestamp).max() ?? touch.timestamp)
        }
        if !motion.canHold { holdTask?.cancel() }
        reconcileDisplayLink()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let points = touchLocations
        touchesInOrder.removeAll { touches.contains($0) }
        let ignored = ignoresCurrentContacts
        if touchesInOrder.isEmpty { ignoresCurrentContacts = false }
        guard ready, !ignored, let touch = touches.first else { return }
        holdTask?.cancel()
        if touch.type == .indirectPointer {
            let lastPoint = viewportTransform.framebufferPoint(touch.location(in: self))
            if heldMask != 0, pointer != lastPoint {
                pointer = lastPoint
                sendPointer(mask: heldMask, motion: true)
            }
            finishTouch([.dragEnded])
        } else {
            let actions = motion.touchUp(points, remaining: touchLocations, at: touches.map(\.timestamp).max() ?? touch.timestamp,
                                         mode: mode)
            finishTouch(actions)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesInOrder.removeAll { touches.contains($0) }
        suspendInput()
    }

    private var touchLocations: [CGPoint] { touchesInOrder.map { $0.location(in: self) } }

    private func processTouchMove(_ points: [CGPoint], at time: TimeInterval) {
        let actions = motion.move(points, at: time, mode: mode)
        handle(actions)
    }

    func finishTouch(_ actions: [TouchMotion.Action]) {
        handle(actions)
        edgeVelocity = .zero
        reconcileDisplayLink()
    }

    // A finger has no hover phase. Move before pressing so a remote control
    // that hit-tests the current pointer doesn't use the last field's position.
    private func positionForDirectPress(at location: CGPoint) -> Bool {
        guard ready, viewportTransform.frame.contains(location) else { return false }
        pointer = viewportTransform.framebufferPoint(location)
        sendPointer(mask: 0)
        return true
    }

    private func handle(_ actions: [TouchMotion.Action]) {
        for action in actions {
            switch action {
            case .click(let location, let mask):
                if mode == .directTouch {
                    guard positionForDirectPress(at: location) else { continue }
                    showTap(at: location)
                }
                sendPointer(mask: mask)
                sendPointer(mask: 0)
                if mode == .directTouch, mask == 1, ready {
                    onDirectClick(pointer, convert(location, to: window))
                }
            case .dragBegan(let location):
                if mode == .directTouch && !positionForDirectPress(at: location) { continue }
                showTap(at: viewportTransform.screenPoint(pointer))
                heldMask = 1
                sendPointer(mask: heldMask)
                if mode == .directTouch { feedback.impactOccurred(at: location) }
            case .dragEnded:
                releaseDrag()
            case .trackpadBegan(let point, let timestamp):
                trackpad.begin(at: point, time: timestamp)
            case .pointer(let point, let timestamp, let dragging):
                if dragging && heldMask == 0 { continue }
                if mode == .directTouch {
                    pointer = viewportTransform.framebufferPoint(point)
                } else {
                    let delta = trackpad.displacement(to: point, at: timestamp, scale: viewportTransform.scale)
                    let destination = CGPoint(x: pointer.x + delta.x, y: pointer.y + delta.y)
                    if viewportTransform.zoom > 1 {
                        let screen = viewportTransform.screenPoint(destination)
                        let visible = CGPoint(x: min(max(0, screen.x), max(0, bounds.width - 1)),
                                              y: min(max(0, screen.y), max(0, bounds.height - 1)))
                        pointer = viewportTransform.framebufferPoint(visible)
                    } else {
                        pointer = viewportTransform.clampedPixel(destination)
                    }
                }
                updateEdgeVelocity()
                sendPointer(mask: heldMask, motion: true)
            case .scrollBegan(let at, let delta, let time):
                if mode == .directTouch && !viewportTransform.frame.contains(at) { continue }
                let target = mode == .directTouch ? viewportTransform.framebufferPoint(at) : pointer
                beginScroll(at: target, delta: delta, time: time)
            case .scrollChanged(let delta, let time):
                if let sample = scroll.change(delta, at: time) { emit([sample]) }
            case .scrollEnded(let delta, let time):
                let samples = scroll.end(delta, at: time)
                emit(samples)
            case .scrollCancelled:
                let samples = scroll.cancel()
                emit(samples)
            case .viewport(let from, let to, let multiplier):
                viewportTransform.magnify(by: multiplier, from: from, to: to)
                layoutSurface()
            case .desktop(let gesture):
                guard ready, !fillingPassword else { continue }
                if gesture == .controls || !client.lockSignal.isLocked { feedback.impactOccurred() }
                onDesktopGesture(gesture)
            }
        }
    }

    private func sendPointer(mask: UInt8, motion: Bool = false) {
        cursorLayer.removeAnimation(forKey: "correction")
        prediction.moved(at: CACurrentMediaTime())
        updateCursorPosition()
        if motion {
            pendingPointer = (pointer, mask)
            inputLink?.requiresContinuousUpdates = true
        } else {
            flushMotion()
            prediction.sent(client.presentation.echo(pointer), at: CACurrentMediaTime())
            client.pointer(pointer, mask: mask)
        }
    }

    func flushMotion() {
        guard pendingPointer != nil || pendingScroll != nil else { return }
        defer {
            pendingPointer = nil
            pendingScroll = nil
            inputLink?.requiresContinuousUpdates = false
        }
        guard ready else { return }
        if let pendingPointer {
            prediction.sent(client.presentation.echo(pendingPointer.point), at: CACurrentMediaTime())
            client.pointer(pendingPointer.point, mask: pendingPointer.mask)
        }
        if let pendingScroll {
            client.scroll(at: scrollTarget, delta: pendingScroll, phase: .changed, momentum: .none, movePointer: false)
        }
    }

    private func releaseDrag() {
        guard heldMask != 0 else { return }
        heldMask = 0
        sendPointer(mask: 0)
    }

    private func beginScroll(at target: CGPoint, delta: CGPoint, time: TimeInterval) {
        flushMotion()
        prediction.sent(client.presentation.echo(target), at: CACurrentMediaTime())
        pointer = target
        scrollTarget = target
        scrollFactor = directScrollFactor()
        let sample = scroll.begin(delta, at: time)
        emit([sample])
        updateCursorPosition()
    }

    /// Apple scroll events carry desktop points. Only assume a Retina density
    /// if the Mac actually delivered the requested virtual display.
    private func directScrollFactor() -> CGFloat {
        guard mode == .directTouch, !mouseScrolling, client.displaySizingMode == .matchClient,
              viewportTransform.scale > 0 else { return 1 }
        let media = client.mediaStatus
        let constrained = (media.active ?? media.resolved) == .constrained
        let video = client.presentation.path == .video
        guard let target = MatchClientViewport.target(for: bounds.size, isPad: traitCollection.userInterfaceIdiom == .pad,
                                                      constrainedFramebuffer: constrained && !video,
                                                      constrainedVideo: constrained && video),
              CGFloat(target.pixelWidth) == viewportTransform.framebuffer.width,
              CGFloat(target.pixelHeight) == viewportTransform.framebuffer.height else { return 1 }
        return CGFloat(target.pointWidth) / viewportTransform.frame.width
    }

    private func emit(_ events: [ScrollMotion.Event]) {
        for event in events {
            let delta = CGPoint(x: event.delta.x * scrollFactor, y: event.delta.y * scrollFactor)
            if event.phase == .changed {
                let old = pendingScroll ?? .zero
                pendingScroll = CGPoint(x: old.x + delta.x, y: old.y + delta.y)
                inputLink?.requiresContinuousUpdates = true
                continue
            }
            flushMotion()
            client.scroll(at: scrollTarget, delta: delta, phase: event.phase,
                          momentum: event.momentum, movePointer: event.movePointer)
        }
    }

    private func updateEdgeVelocity() {
        guard viewportTransform.zoom > 1.02, motion.followsPointer else {
            edgeVelocity = .zero
            return
        }
        let position = viewportTransform.screenPoint(pointer)
        let frame = viewportTransform.frame
        func speed(_ point: CGFloat, _ length: CGFloat, _ start: CGFloat, _ end: CGFloat) -> CGFloat {
            let margin = min(28, length / 4)
            if start < -0.01 && point < margin { return 270 * min(1, (margin - point) / margin) }
            if end > length + 0.01 && point > length - margin { return -270 * min(1, (point - length + margin) / margin) }
            return 0
        }
        edgeVelocity = CGPoint(x: speed(position.x, bounds.width, frame.minX, frame.maxX),
                               y: speed(position.y, bounds.height, frame.minY, frame.maxY))
    }

    private func interruptCoast() {
        guard scroll.isCoasting else { return }
        let ending = scroll.cancel()
        if motion.generation == client.attemptGeneration { emit(ending) }
        reconcileDisplayLink()
    }

    private func reconcileDisplayLink() {
        if scroll.isCoasting || fillingPassword {
            if contactObserver == nil, let window {
                let observer = TouchDownObserver { [weak self] view in
                    guard let self else { return }
                    if self.fillingPassword { self.onInteraction() }
                    // The canvas consumes a braking tap itself. A contact on
                    // any overlay should still stop momentum immediately.
                    if view !== self { self.interruptCoast() }
                }
                contactObserver = observer
                window.addGestureRecognizer(observer)
            }
        } else if let contactObserver {
            contactObserver.view?.removeGestureRecognizer(contactObserver)
            self.contactObserver = nil
        }
        if window != nil && (scroll.isCoasting || edgeVelocity != .zero || prediction.awaitingCorrection) {
            guard displayLink == nil else { return }
            let driver = DisplayLinkDriver(canvas: self)
            let link = CADisplayLink(target: driver, selector: #selector(DisplayLinkDriver.tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            displayLink?.invalidate()
            displayLink = nil
            lastTick = nil
        }
    }

    fileprivate func displayTick(_ link: CADisplayLink) {
        guard ready else {
            suspendInput()
            return
        }
        let interval = min(0.05, max(0, link.targetTimestamp - (lastTick ?? link.timestamp)))
        lastTick = link.targetTimestamp
        reconcilePointer()
        let events = scroll.step(interval)
        emit(events)
        if edgeVelocity != .zero {
            let location = viewportTransform.screenPoint(pointer)
            viewportTransform.translate(by: CGPoint(x: edgeVelocity.x * interval, y: edgeVelocity.y * interval))
            pointer = viewportTransform.framebufferPoint(location)
            layoutSurface()
            sendPointer(mask: heldMask, motion: true)
            updateEdgeVelocity()
        }
        reconcileDisplayLink()
    }

    @objc private func mouseHover(_ recognizer: UIHoverGestureRecognizer) {
        let active = recognizer.state == .began || recognizer.state == .changed
        updateHover(at: recognizer.location(in: self), active: active)
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest,
                            defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        updateHover(at: request.location, active: true)
        return hovering ? defaultRegion : nil
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        .hidden()
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, willExit region: UIPointerRegion,
                            animator: any UIPointerInteractionAnimating) {
        updateHover(at: .zero, active: false)
    }

    func updateHover(at point: CGPoint, active: Bool) {
        guard ready, touchesInOrder.isEmpty, !mouseScrolling else { return }
        if fillingPassword { onInteraction(); return }
        let wasHovering = hovering
        hovering = active && viewportTransform.frame.contains(point)
        guard hovering else {
            if wasHovering { updateCursorPosition() }
            return
        }
        let next = viewportTransform.framebufferPoint(point)
        guard !wasHovering || pointer != next else { return }
        interruptCoast()
        pointer = next
        sendPointer(mask: 0, motion: true)
    }

    @objc private func mouseWheel(_ recognizer: UIPanGestureRecognizer) {
        guard ready, touchesInOrder.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let delta = recognizer.translation(in: self)
        recognizer.setTranslation(.zero, in: self)
        switch recognizer.state {
        case .began:
            let location = recognizer.location(in: self)
            guard viewportTransform.frame.contains(location) else { return }
            let wasSensitive = fillingPassword
            onInteraction()
            if wasSensitive { return }
            let ending = scroll.cancel()
            emit(ending)
            hovering = true
            mouseScrolling = true
            beginScroll(at: viewportTransform.framebufferPoint(location), delta: delta, time: now)
        case .changed where mouseScrolling:
            if let sample = scroll.change(delta, at: now) { emit([sample]) }
        case .ended, .cancelled, .failed:
            if mouseScrolling {
                let ending = recognizer.state == .ended ? scroll.end(delta, at: now, coast: false) : scroll.cancel()
                emit(ending)
                mouseScrolling = false
            }
        default: break
        }
        reconcileDisplayLink()
    }
}

@MainActor
private final class DisplayLinkDriver: NSObject {
    weak var canvas: RemoteCanvas?

    init(canvas: RemoteCanvas) { self.canvas = canvas }

    @objc func tick(_ link: CADisplayLink) {
        if let canvas { canvas.displayTick(link) }
        else { link.invalidate() }
    }
}

/// Observe the next contact anywhere in the canvas window, including its toolbar.
private final class TouchDownObserver: UIGestureRecognizer {
    private let onDown: (UIView?) -> Void

    init(onDown: @escaping (UIView?) -> Void) {
        self.onDown = onDown
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .failed
        onDown(touches.first?.view)
    }
}
