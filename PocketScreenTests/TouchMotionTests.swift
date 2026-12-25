import CoreGraphics
import RFBProtocol
import Testing
import UIKit
@testable import PocketScreen

struct TouchMotionTests {
    @Test func firstLiftClicksImmediatelyAndSecondLiftAddsOneClick() {
        var touch = TouchMotion()
        let point = CGPoint(x: 40, y: 65)
        #expect(touch.touchDown([point], at: 0).isEmpty)
        #expect(touch.touchUp([point], remaining: [], at: 0.04, mode: .trackpad) == [.click(point, 1)])
        #expect(touch.touchDown([point], at: 0.13).isEmpty)
        #expect(touch.touchUp([point], remaining: [], at: 0.18, mode: .trackpad) == [.click(point, 1)])
    }

    @Test func secondTouchAndMotionDragsBeforeLongPressAndCancellationBalances() {
        var touch = TouchMotion()
        let point = CGPoint(x: 100, y: 100)
        let moved = CGPoint(x: 108, y: 100)
        _ = touch.touchDown([point], at: 0)
        _ = touch.touchUp([point], remaining: [], at: 0.05, mode: .trackpad)
        _ = touch.touchDown([point], at: 0.15)
        #expect(touch.move([moved], at: 0.16, mode: .trackpad) ==
                [.dragBegan(point), .pointer(moved, timestamp: 0.16, dragging: true)])
        #expect(touch.cancel() == [.dragEnded])
        #expect(touch.cancel().isEmpty)
        #expect(touch.touchUp([moved], remaining: [], at: 0.17, mode: .trackpad).isEmpty)
    }

    @Test func secondTapToleratesJitterAndDistantTapsStartIndependentGestures() {
        for mode in [InputMode.trackpad, .directTouch] {
            var touch = TouchMotion()
            for (index, point) in [CGPoint.zero, CGPoint(x: 1, y: 1), CGPoint(x: 120, y: 32)].enumerated() {
                let start = Double(index) * 0.1
                let jitter = CGPoint(x: point.x + 4, y: point.y + 2)
                _ = touch.touchDown([point], at: start)
                #expect(touch.move([jitter], at: start + 0.02, mode: mode).isEmpty)
                let expected = mode == .trackpad ? jitter : (index < 2 ? .zero : point)
                #expect(touch.touchUp([jitter], remaining: [], at: start + 0.04, mode: mode) == [.click(expected, 1)])
            }
            _ = touch.touchDown([.zero], at: 0.3)
            let movement = touch.move([CGPoint(x: 8, y: 0)], at: 0.32, mode: mode)
            #expect(!movement.isEmpty && !touch.isDragging)
        }
    }

    @Test func longPressAndGenerationReplacementClearDragAndOldTapHistory() {
        var touch = TouchMotion()
        touch.setGeneration(1)
        _ = touch.touchDown([.zero], at: 0)
        #expect(touch.hold(at: 0.22).isEmpty)
        #expect(touch.hold(at: 0.24) == [.dragBegan(.zero)])
        touch.setGeneration(1)
        #expect(touch.isDragging)
        touch.setGeneration(2)
        #expect(!touch.isDragging)
        #expect(touch.hold(at: 0.3).isEmpty)
        #expect(touch.touchUp([.zero], remaining: [], at: 0.4, mode: .directTouch).isEmpty)
        _ = touch.touchDown([.zero], at: 0.5)
        _ = touch.touchUp([.zero], remaining: [], at: 0.55, mode: .trackpad)
        touch.setGeneration(3)
        _ = touch.touchDown([.zero], at: 0.6)
        #expect(touch.move([CGPoint(x: 4, y: 0)], at: 0.61, mode: .trackpad).isEmpty)
    }

    @Test func pairPanRemainsScrollingThroughPinchAndConsumesLastDelta() {
        var touch = TouchMotion()
        let a = CGPoint(x: 20, y: 30), b = CGPoint(x: 60, y: 30)
        _ = touch.touchDown([a], at: 0)
        _ = touch.touchDown([a, b], at: 0.01)
        let panned = [CGPoint(x: 20, y: 36), CGPoint(x: 60, y: 36)]
        #expect(touch.move(panned, at: 0.03, mode: .trackpad) ==
                [.scrollBegan(at: CGPoint(x: 40, y: 30), delta: CGPoint(x: 0, y: 6), timestamp: 0.03)])
        let spread = [CGPoint(x: 2, y: 38), CGPoint(x: 78, y: 38)]
        #expect(touch.move(spread, at: 0.04, mode: .trackpad) ==
                [.scrollChanged(CGPoint(x: 0, y: 2), timestamp: 0.04)])
        let final = [CGPoint(x: 2, y: 39), spread[1]]
        #expect(touch.touchUp(final, remaining: [spread[1]], at: 0.05, mode: .trackpad) ==
                [.scrollEnded(CGPoint(x: 0, y: 0.5), timestamp: 0.05)])
        #expect(touch.move([CGPoint(x: 120, y: 120)], at: 0.06, mode: .trackpad).isEmpty)
        #expect(touch.touchUp([spread[1]], remaining: [], at: 0.07, mode: .trackpad).isEmpty)
    }

    @Test func pinchRemainsLocalThroughTranslationAndPairTapWaitsOnlyForItsOwnLastLift() {
        var touch = TouchMotion()
        let a = CGPoint(x: 20, y: 30), b = CGPoint(x: 60, y: 30)
        _ = touch.touchDown([a, b], at: 0.01)
        let spread = [CGPoint(x: 10, y: 30), CGPoint(x: 70, y: 30)]
        let center = CGPoint(x: 40, y: 30)
        #expect(touch.move(spread, at: 0.04, mode: .directTouch) ==
                [.viewport(from: center, to: center, multiplier: 1.5)])
        let panned = spread.map { CGPoint(x: $0.x, y: $0.y + 14) }
        #expect(touch.move(panned, at: 0.07, mode: .directTouch) ==
                [.viewport(from: center, to: CGPoint(x: 40, y: 44), multiplier: 1)])
        _ = touch.touchUp(panned, remaining: [panned[0]], at: 0.08, mode: .directTouch)
        #expect(touch.touchUp([panned[0]], remaining: [], at: 0.09, mode: .directTouch).isEmpty)
        _ = touch.touchDown([a, b], at: 0.11)
        #expect(touch.touchUp([a, b], remaining: [a], at: 0.12, mode: .directTouch).isEmpty)
        #expect(touch.touchUp([a], remaining: [], at: 0.15, mode: .directTouch) == [.click(center, 4)])
    }

    @Test func speedCurveIsIndependentOfRefreshRate() {
        func travel(speed: CGFloat, hz: Int) -> CGFloat {
            var trackpad = TrackpadMotion()
            trackpad.begin(at: .zero, time: 0)
            return (1...hz).reduce(0) { total, sample in
                let t = Double(sample) / Double(hz)
                return total + trackpad.displacement(to: CGPoint(x: speed * t, y: 0), at: t).x
            }
        }
        #expect(abs(travel(speed: 600, hz: 60) - travel(speed: 600, hz: 120)) < 0.001)
        #expect(travel(speed: 20, hz: 120) < 20)
        #expect(travel(speed: 1200, hz: 120) > 2400)
    }

    @Test func fractionalDirectScrollSurvivesThroughWireEncoding() {
        var motion = ScrollMotion()
        var wire = PreciseScroll()
        var direct = [motion.begin(CGPoint(x: 0, y: 0.5), at: 0)]
        for index in 1..<119 {
            if let sample = motion.change(CGPoint(x: 0, y: 0.5), at: Double(index) / 120) {
                direct.append(sample)
            }
        }
        direct += motion.end(CGPoint(x: 0, y: 0.5), at: 119 / 120)
        #expect(direct.count == 120)
        let packets = direct.flatMap {
            wire.packets(x: 15, y: 12, delta: $0.delta, phase: $0.phase, momentumPhase: $0.momentum, movePointer: $0.movePointer)
        }
        #expect(packets.first == .move(15, 12))
        #expect(packets.last == .gesture(.init(kind: .ended, x: 15, y: 12)))
        let values = packets.compactMap { packet -> AppleScrollEvent? in
            if case .scroll(let event) = packet { return event }
            return nil
        }
        #expect(values.reduce(0) { $0 + $1.pointDeltaY } == 60)
        #expect(values.reduce(0) { $0 + $1.deltaY } == 6)
    }

    @Test func momentumDecaysWithTimeAndNewTouchStopsImmediately() throws {
        func flick() -> ScrollMotion {
            var motion = ScrollMotion()
            _ = motion.begin(.zero, at: 0)
            for frame in 1...8 { _ = motion.change(CGPoint(x: 0, y: 5), at: Double(frame) / 120) }
            let ending = motion.end(CGPoint(x: 0, y: -2), at: 0.072)
            #expect(ending.map(\.phase) == [.ended, .none])
            #expect(ending.map(\.momentum) == [.none, .began])
            #expect(ending[0].delta.y == -2)
            return motion
        }
        var slow = flick(), fast = flick()
        let slowFirst = try #require(slow.step(1 / 60).first)
        let fastFirst = try #require(fast.step(1 / 120).first)
        let fastSecond = try #require(fast.step(1 / 120).first)
        #expect(slowFirst.phase == .none && slowFirst.momentum == .changed)
        #expect(fastFirst.delta.y > fastSecond.delta.y && fastSecond.delta.y > 0)
        #expect(abs(slowFirst.delta.y - fastFirst.delta.y - fastSecond.delta.y) < 0.0001)
        #expect(fast.cancel() == [.init(delta: .zero, phase: .none, momentum: .ended)])
        #expect(fast.step(1 / 120).isEmpty)
        let future = (0..<160).flatMap { _ in slow.step(1 / 120) }
        #expect(future.last?.momentum == .ended)
        #expect(future.filter { $0.momentum == .ended }.count == 1)
        #expect(!slow.isCoasting)
    }

    @Test func pauseBeforeLiftDoesNotGenerateMomentum() {
        var motion = ScrollMotion()
        _ = motion.begin(.zero, at: 0)
        _ = motion.change(CGPoint(x: 0, y: 20), at: 0.03)
        #expect(motion.end(.zero, at: 0.14).map(\.momentum) == [.none])
    }
}

extension TouchMotionTests {
    @Test func directDragStartsAtContactWhenMotionBeatsTheHoldTimer() {
        var motion = TouchMotion()
        _ = motion.touchDown([.zero], at: 0)
        let end = CGPoint(x: 32, y: 12)
        #expect(motion.move([end], at: 0.21, mode: .directTouch) == [
            .dragBegan(.zero), .pointer(end, timestamp: 0.21, dragging: true)
        ])
        #expect(motion.hold(at: 0.22, mode: .directTouch).isEmpty)
        #expect(motion.touchUp([end], remaining: [], at: 0.29, mode: .directTouch) == [.dragEnded])
    }

    @Test func swipesFireOnceAfterAllThreeFingersCommit() {
        let start = [CGPoint(x: 50, y: 80), CGPoint(x: 100, y: 70), CGPoint(x: 150, y: 85)]
        let directions: [(CGFloat, CGFloat, DesktopGesture)] = [
            (60, 8, .previousSpace), (-60, 3, .nextSpace), (10, -65, .missionControl), (-6, 55, .appWindows)
        ]
        for mode in [InputMode.directTouch, .trackpad] {
            for (dx, dy, command) in directions {
                var motion = TouchMotion()
                let end = start.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
                #expect(motion.touchDown([start[0]], at: 0).isEmpty)
                #expect(motion.touchDown(Array(start.prefix(2)), at: 0.02).isEmpty)
                if mode == .directTouch {
                    let jitter = start.prefix(2).map { CGPoint(x: $0.x + 6, y: $0.y) }
                    #expect(motion.move(jitter, at: 0.025, mode: mode).isEmpty)
                }
                #expect(motion.touchDown(start, at: 0.04).isEmpty)
                #expect(!motion.canHold)
                #expect(motion.move([end[0], end[1], start[2]], at: 0.10, mode: mode).isEmpty)
                #expect(motion.move(end, at: 0.13, mode: mode) == [.desktop(command)])
                #expect(motion.move(start, at: 0.17, mode: mode).isEmpty)
                #expect(motion.touchUp(start, remaining: [start[0]], at: 0.2, mode: mode).isEmpty)
                #expect(motion.touchUp([start[0]], remaining: [], at: 0.21, mode: mode).isEmpty)
            }
        }
    }

    @Test func threeFingerTapWaitsForFinalLiftAndCancelsCleanly() {
        let points = [CGPoint(x: 80, y: 60), CGPoint(x: 110, y: 50), CGPoint(x: 150, y: 70)]
        let pair = Array(points.prefix(2))
        let one = [points[0]]
        var motion = TouchMotion()
        _ = motion.touchDown(points, at: 0)
        #expect(motion.touchUp(points, remaining: pair, at: 0.05, mode: .directTouch).isEmpty)
        #expect(motion.touchUp(pair, remaining: one, at: 0.07, mode: .directTouch).isEmpty)
        #expect(motion.touchUp(one, remaining: [], at: 0.09, mode: .directTouch) == [.desktop(.controls)])

        for cancel in 0...3 {
            _ = motion.touchDown(points, at: 1)
            switch cancel {
            case 0: motion.setGeneration(2)
            case 1: _ = motion.touchDown(points + [.zero], at: 1.01)
            case 2: _ = motion.cancel()
            default:
                let diagonal = points.map { CGPoint(x: $0.x - 60, y: $0.y - 60) }
                #expect(motion.move(diagonal, at: 1.08, mode: .directTouch).isEmpty)
            }
            #expect(motion.touchUp(points, remaining: [], at: 1.15, mode: .directTouch).isEmpty)
        }
    }

    @Test func threeFingersRetireAnEstablishedDragOrScrollWithoutAnotherCommand() {
        let start = [CGPoint.zero, CGPoint(x: 30, y: 30), CGPoint(x: 60, y: 60)]
        let end = start.map { CGPoint(x: $0.x + 90, y: $0.y) }
        for drag in [true, false] {
            var motion = TouchMotion()
            _ = motion.touchDown([start[0]], at: 0)
            if drag {
                #expect(motion.hold(at: 0.21, mode: .directTouch) == [.dragBegan(.zero)])
            } else {
                _ = motion.move([end[0]], at: 0.04, mode: .directTouch)
            }
            #expect(motion.touchDown(start, at: 0.24) == [drag ? .dragEnded : .scrollCancelled])
            #expect(motion.move(end, at: 0.32, mode: .directTouch).isEmpty)
            #expect(motion.touchUp(end, remaining: [], at: 0.36, mode: .directTouch).isEmpty)
        }
    }

    @Test func directPanAtZoomKeepsScaleWhileTrackpadPanScrolls() {
        let start = [CGPoint(x: 20, y: 40), CGPoint(x: 60, y: 40)]
        let end = [CGPoint(x: 18, y: 90), CGPoint(x: 62, y: 90)]
        for mode in [InputMode.directTouch, .trackpad] {
            var motion = TouchMotion()
            _ = motion.touchDown(start, at: 0, pansViewport: true)
            let actions = motion.move(end, at: 0.03, mode: mode)
            let center = CGPoint(x: 40, y: 40)
            if mode == .directTouch {
                #expect(actions == [.viewport(from: center, to: CGPoint(x: 40, y: 90), multiplier: 1)])
            } else {
                #expect(actions == [.scrollBegan(at: center, delta: CGPoint(x: 0, y: 50), timestamp: 0.03)])
            }
        }
    }

    @Test func brakingTouchCanRestartScrollButDoesNotClickOrHold() {
        var scroll = ScrollMotion()
        _ = scroll.begin(.zero, at: 0)
        _ = scroll.change(CGPoint(x: 0, y: -35), at: 0.03)
        _ = scroll.end(.zero, at: 0.04)
        #expect(scroll.shouldBrakeOnTap)
        var motion = TouchMotion()
        _ = motion.touchDown([.zero], at: 0.05, stoppingMomentum: scroll.shouldBrakeOnTap)
        _ = scroll.cancel()
        #expect(!scroll.shouldBrakeOnTap && !motion.canHold)
        #expect(motion.touchUp([.zero], remaining: [], at: 0.1, mode: .directTouch).isEmpty)
        _ = motion.touchDown([.zero], at: 0.15, stoppingMomentum: true)
        let delta = CGPoint(x: 0, y: 10)
        #expect(motion.move([delta], at: 0.16, mode: .directTouch) == [.scrollBegan(at: .zero, delta: delta, timestamp: 0.16)])
    }

    @Test func reversingJustBeforeLiftCannotCoastInOldDirection() {
        var scroll = ScrollMotion()
        _ = scroll.begin(.zero, at: 0)
        _ = scroll.change(CGPoint(x: 0, y: -50), at: 0.04)
        _ = scroll.change(CGPoint(x: 0, y: 8), at: 0.06)
        _ = scroll.end(.zero, at: 0.07)
        #expect(scroll.step(1 / 120).first?.delta.y ?? 0 >= 0)
    }

    @MainActor @Test func fullBleedDirectTapUsesDesktopPixelsAndSuppressesRemoteCursorUntilHover() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let client = RecordingMockSessionClient(drawDesktop: false)
        client.cursor = CanvasCursor(shape: CGPath(rect: CGRect(x: 0, y: 0, width: 12, height: 24), transform: nil))
        let canvas = RemoteCanvas(client: client)
        canvas.frame.size = CGSize(width: 320, height: 320)
        window.addSubview(canvas)
        defer { canvas.detach(); canvas.removeFromSuperview() }
        var clicks: [CGPoint] = []
        var gestures: [DesktopGesture] = []
        canvas.configure(size: client.framebufferSize, mode: .directTouch, resetCounter: 0, allowsInput: true,
                         generation: client.attemptGeneration, fillsScreen: true,
                         onDesktopGesture: { gestures.append($0) }, onDirectClick: { pixel, windowPoint in
                             clicks.append(pixel)
                             #expect(windowPoint == CGPoint(x: 160, y: 40))
                         }, onInteraction: {})
        canvas.layoutIfNeeded()
        let cursor = try #require(canvas.layer.sublayers?.dropFirst().first)
        #expect(cursor.isHidden)
        let location = CGPoint(x: 160, y: 40)
        canvas.finishTouch([.click(location, 1), .click(location, 4), .desktop(.missionControl)])
        #expect(clicks.count == 1 && gestures == [.missionControl])
        let click = try #require(clicks.first)
        #expect(abs(click.x - client.framebufferSize.width / 2) < 0.01)
        #expect(abs(click.y - client.framebufferSize.height / 8) < 0.01)
        #expect(client.events == [
            "pointer:0:640,104", "pointer:1:640,104", "pointer:0:640,104",
            "pointer:0:640,104", "pointer:4:640,104", "pointer:0:640,104"
        ])
        canvas.finishTouch([.dragBegan(CGPoint(x: 80, y: 160)), .dragEnded])
        // The square viewport crops 224 pixels from each side of the 1280 × 832 desktop.
        #expect(client.events.suffix(3) == ["pointer:0:432,416", "pointer:1:432,416", "pointer:0:432,416"])
        #expect(clicks == [click])
        canvas.updateHover(at: location, active: true)
        #expect(!cursor.isHidden)
        canvas.updateHover(at: .zero, active: false)
        #expect(cursor.isHidden)
        client.attemptGeneration += 1
        let before = client.events
        canvas.finishTouch([.desktop(.nextSpace), .click(location, 1), .dragBegan(location)])
        #expect(client.events == before)
        #expect(gestures == [.missionControl])
    }
}

extension TouchMotionTests {
    @Test func fingerDriftKeepsClicksAndQuickDrag() {
        for (sample, lift) in [(0.08, 0.10), (0.11, 0.16), (0.18, 0.22)] {
            for dx: CGFloat in [1, 2.5, 4] {
                var motion = TouchMotion()
                let drift = CGPoint(x: dx, y: 0)
                _ = motion.touchDown([.zero], at: 0)
                #expect(motion.move([drift], at: sample, mode: .trackpad).isEmpty)
                #expect(motion.touchUp([drift], remaining: [], at: lift, mode: .trackpad) == [.click(drift, 1)])
                _ = motion.touchDown([drift], at: lift + 0.05)
                let drag = CGPoint(x: dx + 8, y: 0)
                #expect(motion.move([drag], at: lift + 0.09, mode: .trackpad) == [
                    .dragBegan(drift), .pointer(drag, timestamp: lift + 0.09, dragging: true)
                ])
            }
        }
    }

    @Test func fingerDriftKeepsLongPressArmed() {
        var motion = TouchMotion()
        _ = motion.touchDown([.zero], at: 0)
        let drift = CGPoint(x: 2.5, y: 0)
        #expect(motion.move([drift], at: 0.12, mode: .trackpad).isEmpty)
        #expect(motion.canHold)
        #expect(motion.hold(at: 0.24) == [.dragBegan(drift)])
        #expect(motion.touchUp([drift], remaining: [], at: 0.30, mode: .trackpad) == [.dragEnded])
    }

    @MainActor @Test func crossingTapSlopReanchorsBeforeOnePixelMovementOn5K() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let client = RecordingMockSessionClient(drawDesktop: false)
        let canvas = RemoteCanvas(client: client)
        canvas.frame.size = CGSize(width: 390, height: 720)
        window.addSubview(canvas)
        defer { canvas.detach(); canvas.removeFromSuperview() }
        canvas.configure(size: CGSize(width: 5120, height: 2880), mode: .trackpad, resetCounter: 0, allowsInput: true,
                         generation: client.attemptGeneration, onInteraction: {})
        canvas.layoutIfNeeded()
        let cursor = try #require(canvas.layer.sublayers?.dropFirst().first)
        let initial = cursor.position
        var motion = TouchMotion()
        _ = motion.touchDown([.zero], at: 0)
        #expect(motion.move([CGPoint(x: 6.9, y: 0)], at: 0.01, mode: .trackpad).isEmpty)
        let anchor = CGPoint(x: 7, y: 0)
        let first = motion.move([anchor], at: 0.02, mode: .trackpad)
        #expect(first == [.trackpadBegan(anchor, timestamp: 0.02)])
        canvas.finishTouch(first)
        canvas.flushMotion()
        #expect(cursor.position == initial && client.events.isEmpty)
        canvas.finishTouch(motion.move([CGPoint(x: 8, y: 0)], at: 0.12, mode: .trackpad))
        canvas.flushMotion()
        #expect(client.events == ["pointer:0:2561,1440"])
    }

    @Test func microAdjustmentsAndFastSwipesScaleAcrossDesktops() {
        for desktop in [CGSize(width: 1024, height: 600), CGSize(width: 5120, height: 2880)] {
            let tiny = CGPoint(x: 1, y: 0)
            for viewport in [CGSize(width: 390, height: 720), CGSize(width: 1194, height: 760)] {
                let transform = ViewportTransform(viewport: viewport, framebuffer: desktop)
                var trackpad = TrackpadMotion()
                trackpad.begin(at: .zero, time: 0)
                let fine = trackpad.displacement(to: tiny, at: 0.1, scale: transform.scale)
                #expect((0.7...1).contains(fine.x) && fine.y == 0)
                let length = transform.frame.width * 0.36
                trackpad.begin(at: .zero, time: 1)
                let samples = Int(ceil(length / 10))
                var travel: CGFloat = 0
                for step in 1...samples {
                    let x = length * CGFloat(step) / CGFloat(samples)
                    travel += trackpad.displacement(to: CGPoint(x: x, y: 0), at: 1 + Double(step) / 120,
                                                     scale: transform.scale).x
                }
                print("Trackpad desktop=\(Int(desktop.width)) viewport=\(Int(viewport.width)) fine=\(fine.x) swipe_pt=\(length) pixels=\(travel) ratio=\(travel / desktop.width)")
                #expect((0.80...0.90).contains(travel / desktop.width))
            }
        }
    }

    @Test func ignoresLocalEchoAndAcceptsOnlyTheLatestQuietWarp() {
        var cursor = CursorPrediction()
        let old = CGPoint(x: 520, y: 350), current = CGPoint(x: 600, y: 350), warp = CGPoint(x: 1200, y: 700)
        cursor.sent(old, at: 0)
        cursor.sent(current, at: 0.03)
        cursor.receive(old, at: 0.04)
        #expect(!cursor.awaitingCorrection)
        cursor.receive(warp, at: 0.05)
        let early = cursor.takeCorrection(at: 0.120)
        #expect(early == nil)
        cursor.moved(at: 0.125)
        #expect(!cursor.awaitingCorrection)
        cursor.receive(warp, at: 0.13)
        let quiet = cursor.takeCorrection(at: 0.226)
        #expect(quiet == warp)
        #expect(!cursor.awaitingCorrection)
    }
}

extension TouchMotionTests {
    @Test func delayedHalfScaleEchoAfter120HzBurst() {
        let canvas = CanvasPresentation(path: .standard, region: CGRect(x: 0, y: 0, width: 2560, height: 1440), scale: 0.5)
        var prediction = CursorPrediction()
        for tick in 0..<360 {
            let time = Double(tick) / 120
            let point = CGPoint(x: CGFloat(tick) + 0.5, y: 70.4)
            prediction.sent(canvas.echo(point), at: time)
            if tick >= 96 {
                prediction.receive(CGPoint(x: tick - 96, y: 70), at: time)
                #expect(!prediction.awaitingCorrection)
            }
        }
        #expect((0.90...1).contains(prediction.echoWindow))
        let warp = CGPoint(x: 2500, y: 456)
        prediction.receive(warp, at: 3.01)
        let early = prediction.takeCorrection(at: 3.05)
        #expect(early == nil)
        let corrected = prediction.takeCorrection(at: 3.12)
        #expect(corrected == warp)
        prediction = .init()
        prediction.receive(CGPoint(x: 359, y: 70), at: 3.13)
        #expect(prediction.awaitingCorrection)
    }
}
