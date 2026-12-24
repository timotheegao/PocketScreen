import UIKit
import SwiftUI

struct RemoteCanvasView: UIViewRepresentable {
    let client: any RemoteSessionClient
    let presentation: CanvasPresentation
    let generation: UInt64
    let mode: InputMode
    let resetCounter: Int
    let allowsInput: Bool
    let coveredBelow: Bool
    let fillingPassword: Bool
    let onInteraction: () -> Void
    var keyboardVisible: Bool = false

    func makeUIView(context: Context) -> RemoteCanvas {
        RemoteCanvas(client: client)
    }

    func updateUIView(_ view: RemoteCanvas, context: Context) {
        view.configure(size: presentation.region.size, mode: mode, resetCounter: resetCounter,
                       allowsInput: allowsInput, generation: generation, coveredBelow: coveredBelow,
                       fillingPassword: fillingPassword, keyboardVisible: keyboardVisible,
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
    private var viewportTransform = ViewportTransform(viewport: .zero, framebuffer: .zero)
    private var beforeTyping: ViewportTransform?
    private var lastPrimaryClick: CGPoint?
    private var pointer = CGPoint.zero
    private var scrollTarget = CGPoint.zero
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
    private var allowsInput = false

    private lazy var wheel = UIPanGestureRecognizer(target: self, action: #selector(mouseWheel(_:)))
    private var coveredBelow = false
    private var keyboardVisible = false
    private var fillingPassword = false
    private var contactObserver: TouchDownObserver?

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
                   keyboardVisible: Bool = false,
                   onInteraction: @escaping () -> Void) {
        if !attached {
            attached = true
            observeCursor()
        }
        if self.coveredBelow != coveredBelow || self.keyboardVisible != keyboardVisible { setNeedsLayout() }
        self.coveredBelow = coveredBelow
        self.keyboardVisible = keyboardVisible
        self.fillingPassword = fillingPassword
        self.onInteraction = onInteraction
        if motion.generation != generation {
            suspendInput(send: false)
            lastPrimaryClick = nil
            motion.setGeneration(generation)
        } else if self.mode != mode || (self.allowsInput && !allowsInput) {
            suspendInput()
        }
        reconcileDisplayLink()
        self.mode = mode
        self.allowsInput = allowsInput
        var geometryChanged = false
        if frameLayer !== client.framebufferLayer {
            detachFramebuffer()
            frameLayer = client.framebufferLayer
            if let frameLayer { surface.addSublayer(frameLayer) }
            geometryChanged = true
        }
        if viewportTransform.framebuffer != size {
            if viewportTransform.framebuffer == .zero { pointer = CGPoint(x: size.width / 2, y: size.height / 2) }
            beforeTyping?.framebuffer = size
            lastPrimaryClick = nil
            accessibilityValue = size == .zero ? nil : "\(Int(size.width)) × \(Int(size.height))"
            viewportTransform.framebuffer = size
            pointer = viewportTransform.clampedPixel(pointer)
            geometryChanged = true
        }
        if self.resetCounter != resetCounter {
            self.resetCounter = resetCounter
            viewportTransform.reset()
            beforeTyping?.reset()
            edgeVelocity = .zero
            reconcileDisplayLink()
            geometryChanged = true
        }
        if geometryChanged { layoutSurface() }
        updateCursorPosition()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let unoccluded: CGSize?
        if attached, let window, frameLayer == nil || frameLayer?.superlayer === surface {
            let canvas = convert(bounds, to: window)
            let safe = window.safeAreaLayoutGuide.layoutFrame
            // UIKit can still be animating a docked keyboard after the toolbar dismisses it.
            let keyboardTop = window.keyboardLayoutGuide.layoutFrame.minY
            let keyboardClipsCanvas = keyboardTop < safe.maxY - 1 && canvas.maxY <= keyboardTop + 1
            let size = MatchClientViewport.size(canvas: canvas, safeWindow: safe,
                                                coveredBelow: coveredBelow || keyboardClipsCanvas)
            unoccluded = size
            client.updateViewport(size, scene: window.windowScene)
        } else {
            unoccluded = nil
        }
        // SwiftUI can deliver several layout passes during a single keyboard
        // transition. Save the original viewport only once and keep subsequent
        // user pans/zooms intact until dismissal. Unlock controls never focus.
        let clipped = unoccluded.map { $0.height > bounds.height + 1 } ?? false
        if keyboardVisible, clipped, beforeTyping == nil, viewportTransform.scale > 0 {
            beforeTyping = viewportTransform
            let focus = lastPrimaryClick.flatMap { viewportTransform.isVisible($0) ? $0 : nil } ?? pointer
            let anchor = viewportTransform.isVisible(focus) ? focus : viewportTransform.centerPixel
            viewportTransform.focusForTyping(at: anchor)
        } else if let beforeTyping, !keyboardVisible || !clipped {
            viewportTransform = beforeTyping
            self.beforeTyping = nil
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
        cursorLayer.isHidden = frameLayer == nil || viewportTransform.scale <= 0 || cursor.hidden
            || (mode == .directTouch && !hovering && cursor.image == nil && cursor.shape == nil)
        CATransaction.commit()
    }

    private func showTap(at location: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tapLayer.position = location
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.82
        fade.toValue = 0
        fade.duration = 0.24
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        tapLayer.add(fade, forKey: "tap")
        CATransaction.commit()
    }

    func detach() {
        attached = false
        fillingPassword = false
        cursorObservationID = UUID()
        suspendInput()
        touchesInOrder.removeAll()
        ignoresCurrentContacts = false
        detachFramebuffer()
    }

    private func detachFramebuffer() {
        if frameLayer?.superlayer === surface { frameLayer?.removeFromSuperlayer() }
        frameLayer = nil
    }

    @objc private func willResignActive() { suspendInput() }

    private var ready: Bool {
        window != nil && attached && allowsInput && client.isInputReady && motion.generation == client.attemptGeneration
            && viewportTransform.scale > 0
    }

    private func suspendInput(send: Bool = true) {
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
        onInteraction()
        guard !ignoresCurrentContacts else { return }
        if touchesInOrder.contains(where: { ($0.type == .indirectPointer) != (touch.type == .indirectPointer) }) {
            suspendInput()
            return
        }
        // Stop coasting on contact, before waiting to classify the new gesture.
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
                pointer = viewportTransform.framebufferPoint(points[0])
                heldMask = event?.buttonMask.contains(.secondary) == true ? 4 : 1
                lastPrimaryClick = heldMask == 1 ? pointer : nil
                sendPointer(mask: heldMask)
            }
        } else {
            hovering = false
            let actions = motion.touchDown(points, at: touch.timestamp)
            handle(actions)
            if wasEmpty && points.count == 1 {
                trackpad.begin(at: points[0], time: touch.timestamp)
                let generation = motion.generation
                holdTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(TouchMotion.holdDuration))
                    guard !Task.isCancelled, let self, self.ready, self.motion.generation == generation else { return }
                    let time = ProcessInfo.processInfo.systemUptime
                    let actions = self.motion.hold(at: time)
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
            sendPointer(mask: heldMask)
            return
        }
        if mode == .trackpad, touchesInOrder.count == 1, let samples = event?.coalescedTouches(for: touch) {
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

    private func handle(_ actions: [TouchMotion.Action]) {
        for action in actions {
            switch action {
            case .click(let location, let mask):
                if mode == .directTouch {
                    guard bounds.contains(location), viewportTransform.frame.contains(location) else { continue }
                    pointer = viewportTransform.framebufferPoint(location)
                    showTap(at: location)
                } else if !prepareTrackpadTarget() {
                    continue
                }
                lastPrimaryClick = mask == 1 ? pointer : nil
                sendPointer(mask: mask)
                sendPointer(mask: 0)
            case .dragBegan(let location):
                if mode == .directTouch {
                    guard bounds.contains(location), viewportTransform.frame.contains(location) else { continue }
                    pointer = viewportTransform.framebufferPoint(location)
                } else if !prepareTrackpadTarget() {
                    continue
                }
                lastPrimaryClick = nil
                showTap(at: viewportTransform.screenPoint(pointer))
                heldMask = 1
                sendPointer(mask: heldMask)
            case .dragEnded:
                releaseDrag()
            case .pointer(let point, let timestamp, let dragging):
                if dragging && heldMask == 0 { continue }
                if mode == .directTouch {
                    pointer = viewportTransform.framebufferPoint(point)
                } else {
                    if !dragging && !viewportTransform.isVisible(pointer) {
                        pointer = viewportTransform.centerPixel
                    }
                    let delta = trackpad.displacement(to: point, at: timestamp)
                    let scale = viewportTransform.scale
                    let destination = CGPoint(x: pointer.x + delta.x / scale, y: pointer.y + delta.y / scale)
                    if viewportTransform.zoom > 1 {
                        let screen = viewportTransform.screenPoint(destination)
                        let visible = CGPoint(x: min(max(0, screen.x), max(0, bounds.width - 1)),
                                              y: min(max(0, screen.y), max(0, bounds.height - 1)))
                        pointer = viewportTransform.framebufferPoint(visible)
                    } else {
                        pointer = viewportTransform.clampedPixel(destination)
                    }
                    updateEdgeVelocity()
                }
                sendPointer(mask: heldMask)
            case .scrollBegan(let at, let delta, let time):
                if mode == .trackpad && !prepareTrackpadTarget() { continue }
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
            case .pan(let delta):
                guard viewportTransform.zoom > 1 else { continue }
                viewportTransform.translate(by: delta)
                layoutSurface()
            }
        }
    }

    /// A pinch or local pan can leave the remote pointer outside the clip.
    /// Consume the first tap to reveal it locally, without clicking a hidden target.
    private func prepareTrackpadTarget() -> Bool {
        guard !viewportTransform.isVisible(pointer) else { return true }
        pointer = viewportTransform.centerPixel
        motion.forgetLastTap()
        updateCursorPosition()
        showTap(at: viewportTransform.screenPoint(pointer))
        return false
    }

    private func sendPointer(mask: UInt8) {
        client.pointer(pointer, mask: mask)
        updateCursorPosition()
    }

    private func releaseDrag() {
        guard heldMask != 0 else { return }
        heldMask = 0
        sendPointer(mask: 0)
    }

    private func beginScroll(at target: CGPoint, delta: CGPoint, time: TimeInterval, movePointer: Bool = true) {
        lastPrimaryClick = nil
        pointer = target
        scrollTarget = target
        var sample = scroll.begin(delta, at: time)
        sample.movePointer = movePointer
        emit([sample])
        updateCursorPosition()
    }

    private func emit(_ events: [ScrollMotion.Event]) {
        for event in events {
            client.scroll(at: scrollTarget, delta: event.delta, phase: event.phase,
                          momentum: event.momentum, movePointer: event.movePointer)
        }
    }

    private func updateEdgeVelocity() {
        guard viewportTransform.zoom > 1, motion.followsPointer else {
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
                let observer = TouchDownObserver { [weak self] in
                    guard let self else { return }
                    if self.fillingPassword { self.onInteraction() }
                    self.interruptCoast()
                }
                contactObserver = observer
                window.addGestureRecognizer(observer)
            }
        } else if let contactObserver {
            contactObserver.view?.removeGestureRecognizer(contactObserver)
            self.contactObserver = nil
        }
        if window != nil && (scroll.isCoasting || edgeVelocity != .zero) {
            guard displayLink == nil else { return }
            let driver = DisplayLinkDriver(canvas: self)
            let link = CADisplayLink(target: driver, selector: #selector(DisplayLinkDriver.tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    fileprivate func displayTick(_ link: CADisplayLink) {
        guard ready else {
            suspendInput()
            return
        }
        let interval = link.targetTimestamp - link.timestamp
        let events = scroll.step(interval)
        emit(events)
        if edgeVelocity != .zero {
            let location = viewportTransform.screenPoint(pointer)
            viewportTransform.translate(by: CGPoint(x: edgeVelocity.x * interval, y: edgeVelocity.y * interval))
            pointer = viewportTransform.framebufferPoint(location)
            layoutSurface()
            client.pointer(pointer, mask: heldMask)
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
        guard hovering else { return nil }
        // A canvas-wide region can stay active for the whole session. Keep asking
        // for locations even when UIKit coalesces hover recognizer callbacks.
        let location = request.location
        let rect = CGRect(x: location.x - 1, y: location.y - 1, width: 2, height: 2)
        return UIPointerRegion(rect: rect.intersection(defaultRegion.rect), identifier: "remote.canvas" as NSString)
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
        sendPointer(mask: 0)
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
            onInteraction()
            let ending = scroll.cancel()
            emit(ending)
            // A wheel event can be the first location after a click. Synchronize
            // it before locking the scroll target, without a second RFB move.
            mouseScrolling = false
            updateHover(at: location, active: true)
            mouseScrolling = true
            beginScroll(at: pointer, delta: delta, time: now, movePointer: false)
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
    private let onDown: () -> Void

    init(onDown: @escaping () -> Void) {
        self.onDown = onDown
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .failed
        onDown()
    }
}
