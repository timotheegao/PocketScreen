import CoreGraphics
import Foundation
import RFBProtocol

struct TouchMotion {
    enum Action: Equatable {
        case click(CGPoint, UInt8)
        case dragBegan(CGPoint)
        case dragEnded
        case trackpadBegan(CGPoint, timestamp: TimeInterval)
        case pointer(CGPoint, timestamp: TimeInterval, dragging: Bool)
        case scrollBegan(at: CGPoint, delta: CGPoint, timestamp: TimeInterval)
        case scrollChanged(CGPoint, timestamp: TimeInterval)
        case scrollEnded(CGPoint, timestamp: TimeInterval)
        case scrollCancelled
        case viewport(from: CGPoint, to: CGPoint, multiplier: CGFloat)
    }

    private enum Intent {
        case single, pointer, drag, pair, scroll, viewport, remainder, blocked
    }

    static let holdDuration: TimeInterval = 0.23
    private static let tapDuration: TimeInterval = 0.25
    private static let tapSlop: CGFloat = 7
    private var intent = Intent.blocked
    private var origin: [CGPoint] = []
    private var previous: [CGPoint] = []
    private var began: TimeInterval = 0
    private var lastTap: (point: CGPoint, time: TimeInterval)?
    private var quickDrag = false
    private var pendingRightClick: CGPoint?
    private var pairCanTap = false
    private(set) var generation: UInt64?

    var canHold: Bool { intent == .single }
    var followsPointer: Bool { intent == .pointer || intent == .drag }
    var isDragging: Bool { intent == .drag }

    mutating func setGeneration(_ generation: UInt64) {
        guard self.generation != generation else { return }
        // The session releases the retired transport. Never send its release to the new one.
        self = Self(generation: generation)
    }

    mutating func touchDown(_ points: [CGPoint], at time: TimeInterval) -> [Action] {
        let actions = endActiveInput()
        pairCanTap = previous.isEmpty || (intent == .single && time - began <= Self.tapDuration)
        if points.count == 1 {
            intent = .single
            quickDrag = lastTap.map { time - $0.time <= 0.28 && distance(points[0], $0.point) <= 24 } ?? false
        } else if points.count == 2 && (previous.isEmpty || (previous.count == 1 && intent != .remainder && intent != .blocked)) {
            intent = .pair
            quickDrag = false
        } else {
            intent = .blocked
        }
        lastTap = nil
        pendingRightClick = nil
        origin = points
        previous = points
        began = time
        return actions
    }

    mutating func hold(at time: TimeInterval) -> [Action] {
        guard intent == .single, time - began >= Self.holdDuration else { return [] }
        intent = .drag
        return [.dragBegan(previous[0])]
    }

    mutating func move(_ points: [CGPoint], at time: TimeInterval, mode: InputMode) -> [Action] {
        guard points.count == previous.count, let first = points.first else { return [] }
        let last = previous[0]
        defer { previous = points }
        switch intent {
        case .single:
            guard distance(first, origin[0]) >= Self.tapSlop else { return [] }
            if quickDrag {
                intent = .drag
                return [.dragBegan(origin[0]), .pointer(first, timestamp: time, dragging: true)]
            }
            if mode == .trackpad {
                intent = .pointer
                // Start measuring at this sample so tap jitter never becomes
                // an accelerated jump when the contact becomes a pointer.
                return [.trackpadBegan(first, timestamp: time)]
            }
            intent = .scroll
            return [.scrollBegan(at: origin[0], delta: subtract(first, origin[0]), timestamp: time)]
        case .pointer, .drag:
            guard first != last else { return [] }
            return [.pointer(first, timestamp: time, dragging: intent == .drag)]
        case .pair:
            let start = center(origin)
            let now = center(points)
            let translation = distance(start, now)
            let spread = abs(separation(points) - separation(origin)) / 2
            guard max(translation, spread) >= 5 else { return [] }
            if spread > translation {
                intent = .viewport
                return [viewport(from: origin, to: points)]
            }
            intent = .scroll
            return [.scrollBegan(at: start, delta: subtract(now, start), timestamp: time)]
        case .scroll:
            let delta = subtract(center(points), center(previous))
            return delta == .zero ? [] : [.scrollChanged(delta, timestamp: time)]
        case .viewport:
            return [viewport(from: previous, to: points)]
        case .remainder:
            if distance(first, origin[0]) >= Self.tapSlop { pendingRightClick = nil }
            return []
        case .blocked:
            return []
        }
    }

    mutating func touchUp(_ points: [CGPoint], remaining: [CGPoint], at time: TimeInterval,
                          mode: InputMode) -> [Action] {
        var actions: [Action] = []
        switch intent {
        case .single:
            if let first = points.first, time - began <= Self.tapDuration, distance(first, origin[0]) < Self.tapSlop {
                actions = [.click(first, 1)]
                lastTap = (first, time)
            }
        case .drag, .pointer, .viewport:
            actions = move(points, at: time, mode: mode)
            if intent == .drag { actions.append(.dragEnded) }
        case .pair:
            if pairCanTap, points.count == 2, time - began <= Self.tapDuration,
               zip(points, origin).allSatisfy({ distance($0, $1) < Self.tapSlop }) {
                if remaining.isEmpty { actions = [.click(center(points), 4)] }
                else { pendingRightClick = center(points) }
            }
        case .scroll:
            let delta = points.count == previous.count ? subtract(center(points), center(previous)) : .zero
            actions = [.scrollEnded(delta, timestamp: time)]
        case .remainder:
            if let rightClick = pendingRightClick, let first = points.first, time - began <= Self.tapDuration,
               distance(first, origin[0]) < Self.tapSlop {
                actions = [.click(rightClick, 4)]
            }
            pendingRightClick = nil
        case .blocked:
            break
        }
        intent = remaining.isEmpty ? .blocked : .remainder
        origin = remaining
        previous = remaining
        return actions
    }

    mutating func cancel() -> [Action] {
        let actions = endActiveInput()
        self = Self(generation: generation)
        return actions
    }

    private func endActiveInput() -> [Action] {
        switch intent {
        case .drag: [.dragEnded]
        case .scroll: [.scrollCancelled]
        default: []
        }
    }

    private func viewport(from old: [CGPoint], to new: [CGPoint]) -> Action {
        .viewport(from: center(old), to: center(new), multiplier: separation(new) / max(1, separation(old)))
    }

    private func separation(_ points: [CGPoint]) -> CGFloat { distance(points[0], points[1]) }

    private func center(_ points: [CGPoint]) -> CGPoint {
        guard points.count == 2 else { return points.first ?? .zero }
        return CGPoint(x: (points[0].x + points[1].x) / 2, y: (points[0].y + points[1].y) / 2)
    }
}

private func subtract(_ lhs: CGPoint, _ rhs: CGPoint) -> CGPoint {
    CGPoint(x: lhs.x - rhs.x, y: lhs.y - rhs.y)
}

private func distance(_ lhs: CGPoint, _ rhs: CGPoint) -> CGFloat {
    hypot(lhs.x - rhs.x, lhs.y - rhs.y)
}

struct TrackpadMotion {
    private var sample: (point: CGPoint, time: TimeInterval)?
    private var speed: CGFloat?

    mutating func begin(at point: CGPoint, time: TimeInterval) {
        sample = (point, time)
        speed = nil
    }

    /// Return framebuffer pixels. At low speed one point can still address
    /// a single pixel on a fitted 5K desktop. At speed use visible distance,
    /// including the actual zoom, so crossing a display takes one gesture.
    mutating func displacement(to point: CGPoint, at time: TimeInterval, scale: CGFloat = 1) -> CGPoint {
        guard let sample else {
            begin(at: point, time: time)
            return .zero
        }
        guard time > sample.time, scale.isFinite, scale > 0 else { return .zero }
        let delta = subtract(point, sample.point)
        let dt = max(0.001, time - sample.time)
        let instantaneous = hypot(delta.x, delta.y) / dt
        let old = speed ?? instantaneous
        let response = instantaneous < old ? 0.012 : 0.025
        let filtered = old + (instantaneous - old) * (1 - exp(-dt / response))
        speed = filtered
        self.sample = (point, time)
        func blend(_ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
            let u = min(1, max(0, (filtered - lower) / (upper - lower)))
            return u * u * (3 - 2 * u)
        }
        let fine = min(1, 0.9 / scale)
        let cruise = 1.15 / scale
        let gain = fine + (cruise - fine) * blend(45, 440) + (1.25 / scale) * blend(440, 1150)
        return CGPoint(x: delta.x * gain, y: delta.y * gain)
    }
}

struct ScrollMotion {
    struct Event: Equatable {
        let delta: CGPoint
        let phase: AppleScrollEvent.Phase
        var momentum: AppleScrollEvent.MomentumPhase = .none
        var movePointer = false
    }

    private var direct = false
    private var velocity: CGPoint?
    private var samples: [(delta: CGPoint, start: TimeInterval, end: TimeInterval)] = []
    private var lastTime: TimeInterval = 0
    var isCoasting: Bool { velocity != nil }

    mutating func begin(_ delta: CGPoint, at time: TimeInterval) -> Event {
        direct = true
        lastTime = time
        samples.removeAll(keepingCapacity: true)
        return Event(delta: delta, phase: .began, movePointer: true)
    }

    mutating func change(_ delta: CGPoint, at time: TimeInterval) -> Event? {
        guard direct else { return nil }
        if time > lastTime {
            samples.append((delta, lastTime, time))
            while let first = samples.first, samples.count > 1, first.end < time - 0.075 {
                samples.removeFirst()
            }
            lastTime = time
        }
        return Event(delta: delta, phase: .changed)
    }

    mutating func end(_ delta: CGPoint, at time: TimeInterval, coast: Bool = true) -> [Event] {
        guard direct else { return [] }
        direct = false
        var events = [Event(delta: delta, phase: .ended)]
        // Estimate from motion leading into the lift, excluding its final possibly noisy position.
        if coast, let first = samples.first, let last = samples.last, time - last.end <= 0.08,
           last.end - first.start >= 0.016 {
            let sum = samples.reduce(CGPoint.zero) {
                CGPoint(x: $0.x + $1.delta.x, y: $0.y + $1.delta.y)
            }
            let duration = last.end - first.start
            let candidate = CGPoint(x: sum.x / duration, y: sum.y / duration)
            let speed = hypot(candidate.x, candidate.y)
            if speed >= 95 {
                let limit = min(1, 3100 / speed)
                velocity = CGPoint(x: candidate.x * limit, y: candidate.y * limit)
                events.append(Event(delta: .zero, phase: .none, momentum: .began))
            }
        }
        samples.removeAll(keepingCapacity: true)
        return events
    }

    mutating func step(_ interval: TimeInterval) -> [Event] {
        guard let velocity, interval > 0, interval.isFinite else { return [] }
        let decay = exp(-6 * interval)
        let distanceFactor = (1 - decay) / 6
        let next = CGPoint(x: velocity.x * decay, y: velocity.y * decay)
        self.velocity = next
        var events = [Event(delta: CGPoint(x: velocity.x * distanceFactor, y: velocity.y * distanceFactor),
                            phase: .none, momentum: .changed)]
        if hypot(next.x, next.y) < 12 { events += cancel() }
        return events
    }

    mutating func cancel() -> [Event] {
        var events: [Event] = []
        if direct { events.append(Event(delta: .zero, phase: .cancelled)) }
        if isCoasting { events.append(Event(delta: .zero, phase: .none, momentum: .ended)) }
        self = Self()
        return events
    }
}

/// A 1100 rectangle has no request ID. Filter echoes of recently sent wire
/// pixels and only accept an unfamiliar location once local motion settles.
struct CursorPrediction {
    private static let quietInterval = 0.100
    private var lastLocal = -TimeInterval.infinity
    private var history = [(pixel: CGPoint, time: TimeInterval)?](repeating: nil, count: 192)
    private var next = 0
    private var samples = [TimeInterval]()
    private(set) var echoWindow: TimeInterval = 1
    private var pending: CGPoint?

    var awaitingCorrection: Bool { pending != nil }

    mutating func moved(at time: TimeInterval) {
        lastLocal = time
        pending = nil
    }

    mutating func sent(_ point: CGPoint, at time: TimeInterval) {
        moved(at: time)
        history[next] = (point, time)
        next = (next + 1) % history.count
    }

    mutating func receive(_ point: CGPoint, at time: TimeInterval) {
        for offset in 1...history.count {
            guard let sent = history[(next + history.count - offset) % history.count] else { break }
            let latency = time - sent.time
            if latency > 1 { break }
            guard sent.pixel == point, latency >= 0 else { continue }
            samples.append(latency)
            if samples.count > 32 { samples.removeFirst() }
            // Learn from late matches up to the hard cap, including a path
            // change that suddenly exceeds the previously measured window.
            if samples.count >= 8 {
                let sorted = samples.sorted()
                echoWindow = min(1, max(0.35, sorted[Int(Double(sorted.count - 1) * 0.95)] + 0.12))
            }
            if latency <= echoWindow { pending = nil; return }
            break
        }
        pending = point
    }

    mutating func takeCorrection(at time: TimeInterval) -> CGPoint? {
        guard time - lastLocal >= Self.quietInterval else { return nil }
        defer { pending = nil }
        return pending
    }
}
