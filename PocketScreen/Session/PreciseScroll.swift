import CoreGraphics
import RFBProtocol

struct PreciseScroll {
    enum Packet: Equatable {
        case move(UInt16, UInt16)
        case gesture(AppleGestureEvent)
        case scroll(AppleScrollEvent)
    }

    private struct Axis {
        var points: CGFloat = 0
        var wheel: CGFloat = 0
        var fixed: CGFloat = 0

        mutating func consume(_ value: CGFloat) -> (Int32, Int16, Int32) {
            // A malformed UI sample must never overflow a wire conversion.
            let delta = value.isFinite ? min(320_000, max(-320_000, value)) : 0
            points += delta
            wheel += delta
            fixed += delta * 65536 / 10
            let p = Int32(points), w = Int16(wheel / 10), f = Int32(fixed)
            points -= CGFloat(p)
            wheel -= CGFloat(w) * 10
            fixed -= CGFloat(f)
            return (p, w, f)
        }
    }

    private var horizontal = Axis()
    private var vertical = Axis()
    private(set) var direct = false
    private(set) var momentum = false

    mutating func packets(x: UInt16, y: UInt16, delta: CGPoint, phase: AppleScrollEvent.Phase,
                          momentumPhase: AppleScrollEvent.MomentumPhase, movePointer: Bool) -> [Packet] {
        var result: [Packet] = []
        if phase == .began {
            result += cancel(x: x, y: y)
            self = Self()
            direct = true
            if movePointer { result.append(.move(x, y)) }
            result.append(.gesture(.init(kind: .began, x: x, y: y)))
        }
        if momentumPhase == .began { momentum = true }
        guard direct || momentum else { return result }
        let (px, wx, fx) = horizontal.consume(delta.x)
        let (py, wy, fy) = vertical.consume(delta.y)
        result.append(.scroll(AppleScrollEvent(deltaX: wx, deltaY: wy, fixedDeltaX: fx, fixedDeltaY: fy,
                                               pointDeltaX: px, pointDeltaY: py, scrollPhase: phase,
                                               momentumPhase: momentumPhase, flags: [.continuous, .directionInvertedFromDevice],
                                               x: x, y: y)))
        if direct && (phase == .ended || phase == .cancelled) {
            result.append(.gesture(.init(kind: .ended, x: x, y: y)))
            direct = false
        }
        if momentumPhase == .ended { momentum = false }
        return result
    }

    mutating func cancel(x: UInt16, y: UInt16) -> [Packet] {
        guard direct || momentum else { return [] }
        return packets(x: x, y: y, delta: .zero, phase: direct ? .cancelled : .none,
                       momentumPhase: momentum ? .ended : .none, movePointer: false)
    }
}
