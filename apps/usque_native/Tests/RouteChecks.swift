import Foundation

@MainActor func checkRoutes() throws {
    func verify(_ ok: Bool, line: Int = #line) throws {
        guard ok else { throw EngineError.rejected("ROUTE_CHECK_LINE_\(line)") }
    }
    let atlas = RouteAtlas.shared
    try verify(!atlas.land.isEmpty && atlas.cities.count > 1000 && Set(atlas.cities.map(\.id)).count == atlas.cities.count)
    try verify(atlas.cities.allSatisfy { $0.names.count == 5 && abs($0.lon) <= 180 && abs($0.lat) <= 90 })
    let shanghai = atlas.matching("Shanghai", country: "CN")!
    try verify(atlas.city(atlas.airports["HKG"])?.country == "HK")
    try verify(atlas.city(atlas.airports["SIN"])?.country == "SG")
    let geo = Wire().setting(1, "192.0.2.21").setting(2, "AU").setting(5, "Sydney")
        .setting(8, 5_613_120).setting(9, 33_120_930)
    let point = RoutePoint(geo)!
    try verify(abs(point.lat + 33.8688) < 0.0001 && abs(point.lon - 151.2093) < 0.0001)
    try verify(RoutePoint(geo.removing(8)) == nil && RoutePoint(geo.setting(9, 36_000_001)) == nil)
    let sessionExit = Wire().setting(1, "192.0.2.21").setting(3, geo).setting(5, 1_800_000_000_000)
    let quality = Wire().setting(2, "test-instance").setting(12, "HKG")
    let live = Wire().setting(1, 5).setting(7, sessionExit).setting(17, quality)
    let session = Session(raw: live)
    let scope = RouteScope(session, account: "example")
    let site = TestSite("private.example.com/a")!
    let request = scope.request(site, locate: false)
    try verify(request.int(4) == 0 && request.string(3) == "test-instance" && request.string(1) == "example")
    try verify(scope.request(site, locate: true).int(4) == 1)
    func nodes(_ raw: Wire, _ target: TestSite? = nil, _ result: SiteObservation? = nil) -> [RouteNode] {
        RouteNode.nodes(session: Session(raw: raw), origin: .manual(shanghai.id), site: target, observation: result)
    }
    let initial = nodes(live)
    try verify(initial.map(\.role) == [.local, .ingress, .exit] && initial.allSatisfy { $0.point != nil })
    try verify(initial[1].code == "HKG" && initial[2].point == point)
    try verify(nodes(live.setting(17, quality.removing(12)))[1].point == nil)
    try verify(nodes(live.setting(17, quality.setting(12, "ABC-HKG")))[1].code.isEmpty)
    try verify(nodes(live.setting(7, sessionExit.setting(1, "192.0.2.22")))[2].point == nil)
    try verify(nodes(live.setting(1, 7), site).map(\.role) == [.local])
    let ip = "203.0.113.123"
    let peer = Wire().setting(1, ip).setting(2, "JP").setting(5, "Tokyo")
    let wire = Wire().setting(1, "example").setting(2, "test-instance").setting(3, 403)
        .setting(4, 98_500).setting(5, ip).setting(6, peer)
    func observed(_ raw: Wire) -> SiteObservation { SiteObservation(reply: Wire().setting(32, raw), scope: scope) }
    let response = observed(wire)
    try verify(response.ok && response.ttfb == 98.5 && response.detail == "HTTP 403")
    let website = nodes(live, site, response)
    try verify(website.map(\.role) == [.local, .ingress, .exit, .site] && website.last?.point != nil)
    let redacted = response.withoutLocation
    try verify(redacted.date == response.date && redacted.address == response.address && redacted.ttfb == response.ttfb)
    try verify(nodes(live, site, redacted).last?.point == nil)
    let hidden = nodes(live, site, observed(wire.removing(6)))
    try verify(hidden.last?.point == nil && hidden.last?.address == ip)
    try verify(!RouteNode.summary(hidden).contains("example.com"))
    let ipv6 = nodes(live, site, observed(wire.setting(5, "2001:db8::1")))
    try verify(ipv6[2].point == nil && ipv6[2].address.isEmpty && ipv6[3].point == nil)
    for rejected in [wire.setting(1, "other"), wire.setting(2, "old"), wire.setting(7, "dns")] {
        let stale = observed(rejected)
        try verify(!stale.ok && stale.address.isEmpty && stale.ttfb == nil && nodes(live, site, stale).last?.point == nil)
    }
    func chain(_ stage: String) -> Wire {
        let json = #"{"stage":"\#(stage)","generation":1,"current_profile":{"name":"Secret"},"active_endpoint":"192.0.2.89:443"}"#
        return live.setting(22, Wire().setting(1, json))
    }
    let five = nodes(chain("connected"), site, response)
    try verify(five.map(\.role) == [.local, .ingress, .relay, .exit, .site])
    try verify(nodes(chain("reconnecting")).count == 3 && nodes(chain("disabled")).count == 3)
    let summary = RouteNode.summary(five)
    try verify(!["Secret", "192.0.2", ip, site.title].contains(where: summary.contains))
    for other in [chain("connected"), live.setting(7, sessionExit.setting(1, "192.0.2.30")),
                  live.setting(17, quality.setting(2, "new")), live.setting(1, 7)] {
        try verify(scope != RouteScope(Session(raw: other), account: "example"))
    }
    let box = CGRect(x: 80, y: 10, width: 540, height: 260)
    let singapore = atlas.city(atlas.airports["SIN"])!
    var direct = initial
    direct[1].point = nil
    direct[2].point = singapore.point
    let track = RouteTrack(nodes: direct, bounds: box)
    try verify(track.legs.count == 1 && track.legs[0].dashed)
    let leg = track.legs[0]
    try verify(leg.from == .local && leg.to == .exit)
    try verify(leg.point(0) == track.projection.project(shanghai.point))
    try verify(leg.point(1) == track.projection.project(singapore.point))
    try verify(leg.point(0.3).y < leg.point(0.7).y && box.contains(leg.point(0.5)))
    try verify(track.position(at: 0.25)?.progress != track.position(at: 0.75)?.progress)
    try verify(track.position(at: track.duration)?.progress == 0)
    try verify(track.motion(reduceMotion: false, enabled: true, visible: true) == .playing)
    try verify(track.motion(reduceMotion: true, enabled: true, visible: true) == .hidden)
    try verify(track.motion(reduceMotion: false, enabled: false, visible: true) == .stopped)
    try verify(track.motion(reduceMotion: false, enabled: true, visible: false) == .stopped)
    let multi = RouteTrack(nodes: five, bounds: box)
    try verify(multi.legs.map(\.dashed) == [false, true, false])
    try verify(multi.position(at: multi.legs[0].duration + 0.01)?.leg.to == .exit)
    try verify(multi.position(at: multi.duration - 0.01)?.leg.to == .site)
    direct[2].point = shanghai.point
    try verify(RouteTrack(nodes: direct, bounds: box).position(at: 1) == nil)
    direct[2].point = RoutePoint(lon: shanghai.point.lon + 0.01, lat: shanghai.point.lat)
    let close = RouteTrack(nodes: direct, bounds: box)
    try verify(close.pins.count == 2 && close.motion(reduceMotion: false, enabled: true, visible: true) == .hidden)
    try verify(RouteTrack(nodes: [initial[0]], bounds: box).legs.isEmpty)
    try verify(RouteTrack(nodes: [], bounds: box).position(at: 0) == nil)
    print("PASS route motion follows projected cities in order, skips missing/coincident pins and preserves dashes")
    for points in [[RoutePoint(lon: 179, lat: 30), RoutePoint(lon: -179, lat: 31)],
                   [point, shanghai.point, RoutePoint(lon: -74, lat: 41)], [point], []] {
        let view = RouteProjection(points: points, bounds: box)
        for item in points { try verify(box.insetBy(dx: -0.1, dy: -0.1).contains(view.project(item))) }
        if points.count == 2 { try verify(abs(view.project(points[0]).x - view.project(points[1]).x) < 40) }
    }
    print("PASS offline map, 3/4/5 nodes, 403 response, address families, stale observations and redaction")
}
