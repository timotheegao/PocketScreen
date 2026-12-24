import CoreGraphics
import RFBProtocol
import Testing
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
                #expect(touch.touchUp([jitter], remaining: [], at: start + 0.04, mode: mode) == [.click(jitter, 1)])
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
        #expect(touch.hold(at: 0.26).isEmpty)
        #expect(touch.hold(at: 0.36) == [.dragBegan(.zero)])
        touch.setGeneration(1)
        #expect(touch.isDragging)
        touch.setGeneration(2)
        #expect(!touch.isDragging)
        #expect(touch.hold(at: 0.38).isEmpty)
        #expect(touch.touchUp([.zero], remaining: [], at: 0.4, mode: .directTouch).isEmpty)
        _ = touch.touchDown([.zero], at: 0.5)
        _ = touch.touchUp([.zero], remaining: [], at: 0.55, mode: .trackpad)
        touch.setGeneration(3)
        _ = touch.touchDown([.zero], at: 0.6)
        #expect(touch.move([CGPoint(x: 4, y: 0)], at: 0.61, mode: .trackpad).isEmpty)
    }

    @Test func aSlowTrackpadAdjustmentNeverEndsWithAClick() {
        let endpoint = CGPoint(x: 4, y: 0)
        var touch = TouchMotion()
        _ = touch.touchDown([.zero], at: 0)
        #expect(touch.move([endpoint], at: 0.12, mode: .trackpad) ==
                [.pointer(endpoint, timestamp: 0.12, dragging: false)])
        #expect(!touch.canHold)
        #expect(touch.touchUp([endpoint], remaining: [], at: 0.16, mode: .trackpad).isEmpty)
        _ = touch.touchDown([.zero], at: 0.5)
        #expect(touch.touchUp([endpoint], remaining: [], at: 0.62, mode: .trackpad) ==
                [.pointer(endpoint, timestamp: 0.62, dragging: false)])
        _ = touch.touchDown([.zero], at: 1)
        #expect(touch.touchUp([endpoint], remaining: [], at: 1.12, mode: .directTouch) == [.click(endpoint, 1)])
        _ = touch.touchDown([.zero], at: 2)
        #expect(touch.touchUp([.zero], remaining: [], at: 2.30, mode: .trackpad) == [.click(.zero, 1)])
    }

    @Test func threeFingerPanCancelsScrollAndNeverClicksOnLift() {
        for mode in [InputMode.trackpad, .directTouch] {
            var touch = TouchMotion()
            let contacts = [CGPoint(x: 0, y: 8), CGPoint(x: 30, y: 8), CGPoint(x: 60, y: 8)]
            _ = touch.touchDown([.zero, CGPoint(x: 30, y: 0)], at: 0)
            _ = touch.move(Array(contacts.prefix(2)), at: 0.01, mode: mode)
            #expect(touch.touchDown(contacts, at: 0.02) == [.scrollCancelled])
            let moved = contacts.map { CGPoint(x: $0.x + 15, y: $0.y - 2) }
            #expect(touch.move(moved, at: 0.04, mode: mode) == [.pan(CGPoint(x: 15, y: -2))])
            #expect(touch.touchUp(moved, remaining: [moved[0]], at: 0.05, mode: mode).isEmpty)
            #expect(touch.touchUp([moved[0]], remaining: [], at: 0.06, mode: mode).isEmpty)
            _ = touch.touchDown(contacts, at: 0.3)
            #expect(touch.touchUp(moved, remaining: [], at: 0.31, mode: mode) == [.pan(CGPoint(x: 15, y: -2))])
            #expect(touch.cancel().isEmpty)
        }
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
