import SwiftUI

// Work in continuous longitudes. The largest unoccupied gap is outside the
// viewport so e.g. Tokyo to California crosses the Pacific, not Europe.
struct RouteProjection {
    private let meridian, midY, scale: Double
    private let center: CGPoint
    let bounds: CGRect

    init(points: [RoutePoint], bounds: CGRect) {
        self.bounds = bounds
        center = CGPoint(x: bounds.midX, y: bounds.midY)
        let xs = points.map(\.lon).sorted()
        let ys = points.map { Self.northing($0.lat) }
        var gap = -1.0, start = 0.0
        for (i, x) in xs.enumerated() {
            let next = i + 1 < xs.count ? xs[i + 1] : xs[0] + 360
            if next - x > gap { gap = next - x; start = next }
        }
        let span = xs.isEmpty ? 315 : 360 - gap
        meridian = xs.isEmpty ? 10 : (start + span / 2 + 180).truncatingRemainder(dividingBy: 360) - 180
        let top = ys.max() ?? 72, bottom = ys.min() ?? -42
        midY = (top + bottom) / 2
        scale = min(max(1, bounds.width) / max(42, span), max(1, bounds.height) / max(26, top - bottom))
    }

    private static func northing(_ latitude: Double) -> Double {
        // Miller cylindrical. Finite at both poles.
        180 / .pi * log(tan(.pi / 4 + min(90, max(-90, latitude)) * .pi / 450))
    }

    func project(_ point: RoutePoint) -> CGPoint {
        var d = point.lon - meridian
        if d > 180 { d -= 360 }
        if d < -180 { d += 360 }
        return CGPoint(x: center.x + d * scale, y: center.y - (Self.northing(point.lat) - midY) * scale)
    }

    func transform(world: Int) -> CGAffineTransform {
        CGAffineTransform(a: scale, b: 0, c: 0, d: -scale,
                          tx: center.x + (360 * Double(world) - meridian) * scale, ty: center.y + midY * scale)
    }

    // Build once. Projecting 50m coastlines every time the clock ticks would
    // make the live graph needlessly expensive.
    static let land: Path = {
        var path = Path()
        for line in RouteAtlas.shared.land where line.count >= 6 && line.count.isMultiple(of: 2) {
            path.move(to: CGPoint(x: line[0], y: northing(line[1])))
            for i in stride(from: 2, to: line.count, by: 2) {
                path.addLine(to: CGPoint(x: line[i], y: northing(line[i + 1])))
            }
            path.closeSubpath()
        }
        return path
    }()
}

extension RouteNode.Role {
    func color(dark: Bool) -> Color {
        switch self {
        case .local: return dark ? Color(red: 0.23, green: 0.94, blue: 0.82) : Color(red: 0, green: 0.49, blue: 0.43)
        case .ingress: return dark ? Color(red: 0.26, green: 0.81, blue: 1) : Color(red: 0.02, green: 0.46, blue: 0.64)
        case .relay: return dark ? .orange : Color(red: 0.72, green: 0.33, blue: 0.02)
        case .exit: return dark ? Color(red: 0.37, green: 0.68, blue: 1) : Color(red: 0.03, green: 0.35, blue: 0.81)
        case .site: return dark ? Color(red: 0.74, green: 0.62, blue: 1) : Color(red: 0.44, green: 0.22, blue: 0.76)
        }
    }
}

private struct RoutePulse: View {
    let track: RouteTrack
    let dark: Bool
    let seconds: TimeInterval

    var body: some View {
        Canvas { context, _ in
            guard let (leg, t) = track.position(at: seconds) else { return }
            let head = leg.point(t)
            let color = leg.to.color(dark: dark)
            func circle(_ p: CGPoint, _ r: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
            }
            // A short, fading trail leaves the underlying dashed line readable.
            let start = max(0, t - min(0.38, 37 / leg.length))
            let tail = leg.point(start)
            var trail = Path()
            trail.move(to: tail)
            for step in 1...10 {
                trail.addLine(to: leg.point(start + (t - start) * CGFloat(step) / 10))
            }
            let glow = dark ? Color.cyan : Color(red: 0, green: 0.45, blue: 1)
            let brush = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [glow.opacity(0), glow, dark ? .white : color]), startPoint: tail, endPoint: head)
            var light = context
            light.opacity = min(1, min(t, 1 - t) * 9)
            light.stroke(trail, with: brush, style: StrokeStyle(lineWidth: 3.2, lineCap: .round))
            light.fill(circle(head, 16), with: .radialGradient(Gradient(colors: [glow.opacity(0.72), glow.opacity(0)]),
                                                               center: head, startRadius: 1, endRadius: 16))
            light.fill(circle(head, 4.8), with: .color(dark ? glow : .white))
            light.fill(circle(head, 3.3), with: .color(dark ? .white : color))
            let wave = min(t * leg.duration / 1.1, 1)
            context.stroke(circle(leg.start, 12 + wave * 21),
                           with: .color(leg.from.color(dark: dark).opacity(0.7 * (1 - wave))), lineWidth: 1.4)
        }
    }
}

struct RouteMap: View, Equatable {
    let track: RouteTrack
    let dark: Bool
    let inset: CGFloat
    let animate: Bool

    // Ignore timestamps, addresses and HTTP status updates while the map is unchanged.
    static func == (lhs: RouteMap, rhs: RouteMap) -> Bool {
        func sameLabel(_ a: RouteNode, _ b: RouteNode) -> Bool {
            a.role == b.role && a.point == b.point && a.mapLabel == b.mapLabel && a.mapCaption == b.mapCaption
        }
        return lhs.dark == rhs.dark && lhs.inset == rhs.inset && lhs.animate == rhs.animate &&
        lhs.track.projection.bounds == rhs.track.projection.bounds && lhs.track.legs == rhs.track.legs &&
        lhs.track.unlocated.elementsEqual(rhs.track.unlocated, by: sameLabel) &&
        lhs.track.pins.elementsEqual(rhs.track.pins) {
            sameLabel($0.node, $1.node)
        }
    }

    private var ocean: Color {
        dark ? Color(red: 0.046, green: 0.086, blue: 0.156) : Color(red: 0.86, green: 0.931, blue: 1)
    }
    private var coast: Color {
        dark ? Color(red: 0.5, green: 0.75, blue: 1) : Color(red: 0.2, green: 0.46, blue: 0.69)
    }
    private var land: Color {
        dark ? Color(red: 0.096, green: 0.18, blue: 0.274) : Color(red: 0.965, green: 0.982, blue: 0.995)
    }

    var body: some View {
        ZStack {
            Canvas { context, size in
                drawTerrain(&context, track.projection, CGRect(origin: .zero, size: size))
                for leg in track.legs { drawArc(&context, leg) }
            }
            // Only the lightweight overlay advances. Terrain, labels and the
            // dashboard stay outside the timeline, including in the large map.
            if animate {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { tick in
                    RoutePulse(track: track, dark: dark, seconds: tick.date.timeIntervalSinceReferenceDate)
                }
            }
            Canvas { context, size in
                drawPins(&context, size: size)
            }
        }
        .background(ocean)
        .accessibilityHidden(true)
    }

    private func drawPins(_ context: inout GraphicsContext, size: CGSize) {
        let pins = track.pins
        var reserved = pins.map { CGRect(x: $0.point.x - 13, y: $0.point.y - 13, width: 26, height: 26) }
        reserved.append(CGRect(x: size.width - 99, y: 0, width: 99, height: 54))
        if track.legs.contains(where: \.dashed) {
            let legend = context.resolve(Text(L("虚线表示路径未知")).font(.system(size: 11)))
            let width = legend.measure(in: size).width + 75
            reserved.append(CGRect(x: size.width - width, y: size.height - 42, width: width, height: 42))
        }
        // Don't place city names over a curve or the travelling light.
        for leg in track.legs {
            for t in stride(from: 0.0, to: 1.0, by: 4 / leg.length) {
                let point = leg.point(t)
                reserved.append(CGRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10))
            }
        }
        let area = CGRect(x: inset + 6, y: 8, width: size.width - inset - 16, height: size.height - 16)
        var placed: [(point: CGPoint, frame: CGRect)] = []
        for (node, point) in pins {
            let shared = placed.first { hypot($0.point.x - point.x, $0.point.y - point.y) < 12 }
            if shared == nil { drawPin(&context, point, node.role.color(dark: dark)) }
            let frame = placeLabel(&context, node, point, area, reserved, preferLeft: (shared?.frame.midX ?? 0) > point.x)
            placed.append((point, frame))
            reserved.append(frame.insetBy(dx: -5, dy: -5))
        }
        // Keep unknown stops visible without drawing a fictitious geographic point.
        for node in track.unlocated {
            let frame = placeLabel(&context, node, nil, area, reserved)
            reserved.append(frame.insetBy(dx: -5, dy: -5))
        }
    }

    private func drawTerrain(_ context: inout GraphicsContext, _ projection: RouteProjection, _ rect: CGRect) {
        let canvas = Path(rect)
        context.fill(canvas, with: .linearGradient(Gradient(colors: [ocean, dark
            ? Color(red: 0.073, green: 0.117, blue: 0.204) : Color(red: 0.8, green: 0.89, blue: 1)]),
            startPoint: .zero, endPoint: CGPoint(x: rect.maxX, y: rect.maxY)))
        var grid = Path()
        for x in stride(from: 0.0, to: rect.width, by: 76) {
            grid.move(to: CGPoint(x: x, y: 0))
            grid.addLine(to: CGPoint(x: x, y: rect.height))
        }
        for y in stride(from: 22.0, to: rect.height, by: 64) {
            grid.move(to: CGPoint(x: 0, y: y))
            grid.addLine(to: CGPoint(x: rect.width, y: y))
        }
        context.stroke(grid, with: .color(coast.opacity(0.10)), lineWidth: 0.6)
        let worlds = track.pins.isEmpty ? 0...0 : -1...1
        for world in worlds {
            let transform = projection.transform(world: world)
            let bounds = CGRect(x: -180, y: -133, width: 360, height: 266).applying(transform)
            guard bounds.intersects(rect) else { continue }
            let mask = RouteProjection.land.applying(transform)
            context.fill(mask, with: .color(land))
            context.stroke(mask, with: .color(coast.opacity(dark ? 0.44 : 0.33)), lineWidth: 0.75)
            var texture = context
            texture.clip(to: mask)
            var dots = Path()
            for y in stride(from: 0.0, to: rect.height, by: 4) {
                for x in stride(from: 0.0, to: rect.width, by: 4) {
                    dots.addRect(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
            texture.fill(dots, with: .color(coast.opacity(dark ? 0.16 : 0.11)))
        }
        var lights = Path()
        for city in RouteAtlas.shared.cities {
            let p = projection.project(city.point)
            guard rect.contains(p) else { continue }
            lights.addEllipse(in: CGRect(x: p.x - 0.85, y: p.y - 0.85, width: 1.7, height: 1.7))
        }
        var glow = context
        glow.addFilter(.shadow(color: coast.opacity(0.6), radius: 3))
        glow.fill(lights, with: .color(dark ? .white.opacity(0.53) : coast.opacity(0.44)))
    }

    private func drawArc(_ context: inout GraphicsContext, _ leg: RouteTrack.Leg) {
        let a = leg.start, b = leg.end
        let start = leg.from.color(dark: dark), end = leg.to.color(dark: dark)
        var arc = Path()
        arc.move(to: a)
        arc.addQuadCurve(to: b, control: leg.control)
        let brush = GraphicsContext.Shading.linearGradient(Gradient(colors: [start, end]), startPoint: a, endPoint: b)
        var soft = context
        soft.opacity = 0.16
        soft.addFilter(.blur(radius: 2))
        soft.stroke(arc, with: brush, lineWidth: 6)
        context.stroke(arc, with: brush, style: StrokeStyle(lineWidth: 2.25, lineCap: .round, dash: leg.dashed ? [6, 6] : []))
        guard !animate, leg.length > 54 else { return }
        let mid = leg.point(0.5)
        let ux = (b.x - a.x) / leg.length, uy = (b.y - a.y) / leg.length
        var triangle = Path()
        triangle.move(to: CGPoint(x: mid.x + 5 * ux, y: mid.y + 5 * uy))
        triangle.addLine(to: CGPoint(x: mid.x - 5 * ux - 4 * uy, y: mid.y - 5 * uy + 4 * ux))
        triangle.addLine(to: CGPoint(x: mid.x - 5 * ux + 4 * uy, y: mid.y - 5 * uy - 4 * ux))
        triangle.closeSubpath()
        context.fill(triangle, with: brush)
    }

    private func drawPin(_ context: inout GraphicsContext, _ point: CGPoint, _ color: Color) {
        func dot(_ radius: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius))
        }
        context.fill(dot(26), with: .radialGradient(Gradient(colors: [color.opacity(0.43), color.opacity(0)]),
                                                   center: point, startRadius: 2, endRadius: 26))
        context.stroke(dot(12), with: .color(color.opacity(0.65)), lineWidth: 1.2)
        context.fill(dot(7.5), with: .color(dark ? ocean : .white))
        context.fill(dot(6), with: .color(color))
        context.fill(dot(3.8), with: .color(.white))
    }

    private func placeLabel(_ context: inout GraphicsContext, _ node: RouteNode, _ point: CGPoint?,
                            _ bounds: CGRect, _ reserved: [CGRect], preferLeft: Bool = false) -> CGRect {
        let ink = dark ? Color.white : Color(red: 0.06, green: 0.14, blue: 0.28)
        var label = context.resolve(Text(verbatim: node.mapLabel).font(.system(size: 13, weight: .semibold)))
        var detail = context.resolve(Text(verbatim: node.mapCaption).font(.system(size: 11, weight: .medium)))
        label.shading = .color(ink)
        detail.shading = .color(ink.opacity(0.76))
        let limit = CGSize(width: min(220, bounds.width / 2 - 28), height: 18)
        let width = ceil(max(label.measure(in: limit).width, detail.measure(in: limit).width)) + 20
        let box = labelFrame(point, width: width, in: bounds, avoiding: reserved, preferLeft: preferLeft)
        let background = Path(roundedRect: box, cornerRadius: 8)
        context.fill(background, with: .color((dark ? ocean : Color.white).opacity(0.96)))
        context.stroke(background, with: .color(coast.opacity(0.38)), lineWidth: 0.8)
        context.draw(label, in: CGRect(x: box.minX + 10, y: box.minY + 5, width: width - 20, height: 17))
        context.draw(detail, in: CGRect(x: box.minX + 10, y: box.minY + 22, width: width - 20, height: 15))
        return box
    }

    private func labelFrame(_ point: CGPoint?, width: CGFloat, in bounds: CGRect,
                            avoiding reserved: [CGRect], preferLeft: Bool) -> CGRect {
        let height: CGFloat = 43
        func available(_ x: CGFloat, _ y: CGFloat) -> CGRect? {
            let box = CGRect(x: x, y: y, width: width, height: height)
            return bounds.contains(box) && !reserved.contains(where: { $0.intersects(box) }) ? box : nil
        }
        if let point {
            let right = point.x + 18, left = point.x - width - 18
            let sides = preferLeft ? [left, right] : [right, left]
            for x in sides {
                if let box = available(x, point.y - height / 2) { return box }
            }
            for y in [point.y - height - 16, point.y + 16] {
                if let box = available(point.x - width / 2, y) { return box }
            }
            for shift: CGFloat in [-14, 14, -28, 28, -44, 44, -60, 60] {
                for x in sides {
                    if let box = available(x, point.y - height / 2 + shift) { return box }
                }
            }
        }
        // If all nearby slots are blocked, search the rest of the map. Unlocated
        // stops start at the top left, away from the geographic markers.
        let anchor = point ?? CGPoint(x: bounds.minX + width / 2 + 8, y: 37)
        var best: CGRect?
        var distance = CGFloat.infinity
        for y in stride(from: bounds.minY, through: bounds.maxY - height, by: 8) {
            for x in stride(from: bounds.minX, through: bounds.maxX - width, by: 8) {
                let d = hypot(x + width / 2 - anchor.x, y + height / 2 - anchor.y)
                if d < distance, let box = available(x, y) {
                    best = box
                    distance = d
                }
            }
        }
        return best ?? CGRect(origin: bounds.origin, size: CGSize(width: width, height: height))
    }
}
