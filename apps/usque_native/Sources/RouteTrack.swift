import Foundation

// One set of projected curves for the static map and the moving highlight.
// Durations are for legibility only. They do not encode traffic or latency.
struct RouteTrack {
    enum Motion { case hidden, stopped, playing }

    struct Leg: Equatable {
        let from, to: RouteNode.Role
        let start, control, end: CGPoint
        let length: CGFloat
        let dashed: Bool
        var duration: TimeInterval { min(4, max(1.15, length / 105)) }

        func point(_ t: CGFloat) -> CGPoint {
            let u = 1 - t
            return CGPoint(x: u * u * start.x + 2 * u * t * control.x + t * t * end.x,
                           y: u * u * start.y + 2 * u * t * control.y + t * t * end.y)
        }
    }

    let unlocated: [RouteNode]
    let projection: RouteProjection
    let pins: [(node: RouteNode, point: CGPoint)]
    let legs: [Leg]
    let duration: TimeInterval

    init(nodes: [RouteNode], bounds: CGRect) {
        unlocated = nodes.filter { $0.point == nil && $0.role != .local }
        let located = nodes.enumerated().compactMap { index, node in
            node.point.map { (index: index, point: $0) }
        }
        let view = RouteProjection(points: located.map(\.point), bounds: bounds)
        projection = view
        let markers = located.map { (node: nodes[$0.index], point: view.project($0.point)) }
        pins = markers
        legs = markers.indices.dropFirst().compactMap { i in
            let a = markers[i - 1].point, b = markers[i].point
            let dx = b.x - a.x, dy = b.y - a.y, length = hypot(dx, dy)
            guard length > 18 else { return nil }
            let bend = min(0.29, 76 / length)
            let control = CGPoint(x: (a.x + b.x) / 2 - dy * bend, y: (a.y + b.y) / 2 + dx * bend)
            let source = located[i - 1].index, target = located[i].index
            return Leg(from: nodes[source].role, to: nodes[target].role, start: a, control: control,
                       end: b, length: length, dashed: nodes[target].dashed || target - source > 1)
        }
        duration = legs.reduce(0) { $0 + $1.duration }
    }

    func motion(reduceMotion: Bool, enabled: Bool, visible: Bool) -> Motion {
        guard !reduceMotion && !legs.isEmpty else { return .hidden }
        return enabled && visible ? .playing : .stopped
    }

    func position(at seconds: TimeInterval) -> (leg: Leg, progress: CGFloat)? {
        guard duration > 0 else { return nil }
        var elapsed = seconds.truncatingRemainder(dividingBy: duration)
        for leg in legs {
            if elapsed < leg.duration { return (leg, elapsed / leg.duration) }
            elapsed -= leg.duration
        }
        return nil
    }
}
