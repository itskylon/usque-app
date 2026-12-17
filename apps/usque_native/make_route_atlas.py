"""Regenerate Resources/RouteAtlas.json from local Natural Earth GeoJSON files.

Pass the 50m land, 50m populated places and 10m airports files in that order.
Source: https://github.com/nvkelso/natural-earth-vector/tree/master/geojson
The public-domain source files are only needed to regenerate the offline atlas.
"""
import json
import math
from pathlib import Path
import sys


def features(source):
    return json.loads(Path(source).read_text(encoding="utf8"))["features"]


def simplify(ring):
    """Douglas-Peucker in degrees, for a small regional overview."""
    if len(ring) < 3:
        return ring
    x, y = ring[0]
    dx, dy = ring[-1][0] - x, ring[-1][1] - y
    size = dx * dx + dy * dy or 1
    maximum, cut = .075 ** 2, None
    for i, (a, b) in enumerate(ring[1:-1], 1):
        u, v = a - x, b - y
        t = min(1, max(0, (dx * u + dy * v) / size))
        d = (u - t * dx) ** 2 + (v - t * dy) ** 2
        if d > maximum:
            maximum, cut = d, i
    if cut is None:
        return [ring[0], ring[-1]]
    return simplify(ring[:cut + 1])[:-1] + simplify(ring[cut:])


def coastlines(source):
    for f in features(source):
        g = f["geometry"]
        polygons = g["coordinates"]
        if g["type"] == "Polygon":
            polygons = [polygons]
        for polygon in polygons:
            line = simplify(polygon[0])[:-1]
            if len(line) >= 3:
                yield [round(c, 2) for point in line for c in point]


def cities(source):
    for f in sorted(features(source), key=lambda f: -f["properties"]["POP_MAX"]):
        p = f["properties"]
        name = p["NAMEASCII"] or p["NAME"]
        names = [p.get("NAME_" + key) or name for key in ("ZH", "ZHT", "JA", "KO")]
        lon, lat = f["geometry"]["coordinates"]
        yield dict(id=str(p["NE_ID"]), country=p["ISO_A2"], names=[name] + names,
                   lon=round(lon, 3), lat=round(lat, 3))


def airports(source, places):
    # Use the IATA metro area as an estimate only. Do not substitute the
    # coordinates of an airport when its city cannot be matched.
    for f in features(source):
        code = f["properties"]["iata_code"]
        if not code or len(code) != 3 or not code.isalpha():
            continue
        lon, lat = f["geometry"]["coordinates"]
        scale = math.cos(math.radians(lat))

        def distance(city):
            return math.hypot((city["lon"] - lon) * scale, city["lat"] - lat)

        city = min(places, key=distance)
        if distance(city) < .65:
            yield code, city["id"]


if __name__ == "__main__":
    _, land, populated, air = sys.argv
    points = list(cities(populated))
    data = dict(land=list(coastlines(land)), cities=points, airports=dict(airports(air, points)))
    path = Path(__file__).parent / "Resources/RouteAtlas.json"
    path.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")) + "\n", encoding="utf8")
