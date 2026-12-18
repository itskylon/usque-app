"""Regenerate Resources/RouteAtlas.json from local Natural Earth GeoJSON files.

Pass the 50m land, 50m populated places, 10m airports and 10m populated places files in that order.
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


# Cloudflare status cities missing from the airport layer, 2026-12-18.
# https://www.cloudflarestatus.com/api/v2/components.json
# Match by Natural Earth ID, not nearest airport or ambiguous city name.
COLO_CITIES = {
    "AAE": "1159150341",  # Annaba
    "ACX": "1159146881",  # Xingyi
    "AIP": "1159149167",  # Jalandhar
    "AKX": "1159150105",  # Aktobe
    "ARU": "1159147703",  # Aracatuba
    "ASK": "1159150999",  # Yamoussoukro
    "AVA": "1159146883",  # Anshun
    "BGR": "1159147479",  # Bangor
    "BGW": "1159151547",  # Baghdad
    "CAW": "1159148823",  # Campos dos Goytacazes
    "CFC": "1159131209",  # Cacador
    "CGD": "1159147011",  # Changde
    "CGY": "1159148193",  # Cagayan de Oro
    "CLT": "1159147443",  # Charlotte
    "CMH": "1159147453",  # Columbus
    "CRK": "1159137955",  # Tarlac City
    "CZX": "1159147099",  # Changzhou
    "DLA": "1159149365",  # Douala
    "DMM": "1159136389",  # Dammam
    "DPS": "1159146905",  # Denpasar
    "DUS": "1159140545",  # Düsseldorf
    "DYU": "1159150609",  # Dushanbe
    "EBL": "1159147267",  # Erbil
    "FUO": "1159146901",  # Foshan
    "GOT": "1159148253",  # Gothenburg
    "HFA": "1159142281",  # Haifa
    "ISU": "1159142699",  # Sulaymaniyah
    "JDO": "1159147613",  # Juazeiro do Norte
    "JHB": "1159146479",  # Johor Bahru
    "JOG": "1159148273",  # Yogyakarta
    "JOI": "1159147609",  # Joinville
    "JRG": "1159141805",  # Sambalpur
    "JXG": "1159147105",  # Jiaxing
    "KEF": "1159150587",  # Reykjavík
    "KWE": "1159151325",  # Guiyang
    "LCA": "1159151209",  # Nicosia
    "LHW": "1159151321",  # Lanzhou
    "LYA": "1159147063",  # Luoyang
    "MTY": "1159151527",  # Monterrey
    "NJF": "1159150089",  # Najaf
    "NQN": "1159150285",  # Neuquen
    "NQZ": "1159150965",  # Astana
    "OKA": "1159149931",  # Naha
    "OTP": "1159151263",  # Bucharest
    "PBH": "1159151151",  # Thimphu
    "PKX": "1159151595",  # Beijing
    "PMW": "1159148771",  # Palmas
    "POS": "1159149307",  # Port of Spain
    "QRO": "1159146811",  # Queretaro
    "QWJ": "1159132033",  # Americana
    "RAO": "1159150309",  # Ribeirao Preto
    "RUN": "1159150179",  # Saint-Denis
    "SAP": "1159146347",  # San Pedro Sula
    "SJK": "1159132019",  # São José dos Campos
    "SJO": "1159150849",  # San José
    "SJP": "1159144383",  # São José do Rio Preto
    "SOD": "1159150307",  # Sorocaba
    "STR": "1159146949",  # Stuttgart
    "TEN": "1159139661",  # Tongren
    "TNA": "1159151379",  # Jinan
    "UDI": "1159150197",  # Uberlandia
    "UDR": "1159147319",  # Udaipur
    "URT": "1159149405",  # Surat Thani
    "WRO": "1159139051",  # Wroclaw
    "WUH": "1159151367",  # Wuhan
    "XAP": "1159147607",  # Chapeco
    "XFN": "1159148459",  # Xiangyang
    "XNH": "1159142645",  # Nasiriyah
    "ZDM": "1159121947",  # Ramallah
}

# GeoNames cities500, rounded city coordinates. HAK is Chengmai (Jinjiang),
# HYN is Taizhou in Zhejiang, not the namesake in Jiangsu.
EXTRA_CITIES = {
    "CNN": (1274987, "IN", 75.358, 11.868, ["Kannur", "坎努尔", "坎努爾", "カンヌール", "칸누르"]),
    "HAK": (1805505, "CN", 110.009, 19.738, ["Chengmai", "澄迈", "澄邁", "澄邁", "청마이"]),
    "HYN": (8400694, "CN", 121.433, 28.663, ["Taizhou", "台州", "台州", "台州", "타이저우"]),
    "LLK": (148445, "AZ", 48.875, 38.456, ["Astara", "阿斯塔拉", "阿斯塔拉", "アスタラ", "아스타라"]),
    "NVT": (3446465, "BR", -49.272, -26.823, ["Timbó", "廷博", "廷博", "チンボー", "팀보"]),
    "TEZ": (1261163, "IN", 92.667, 26.35, ["Nagaon", "瑙冈", "瑙岡", "ナガオン", "나가온"]),
}


def add_colos(points, codes, detailed):
    missing = set(COLO_CITIES.values()) - {city["id"] for city in points}
    for city in cities(detailed):
        if city["id"] in missing:
            points.append(city)
            missing.remove(city["id"])
    if missing:
        raise ValueError(f"Missing Natural Earth cities: {sorted(missing)}")
    codes.update(COLO_CITIES)
    for code, (gid, country, lon, lat, names) in EXTRA_CITIES.items():
        codes[code] = f"geonames-{gid}"
        points.append(dict(id=codes[code], country=country, names=names, lon=lon, lat=lat))


if __name__ == "__main__":
    _, land, populated, air, detailed = sys.argv
    points = list(cities(populated))
    codes = dict(airports(air, points))
    add_colos(points, codes, detailed)
    data = dict(land=list(coastlines(land)), cities=points, airports=codes,
                attribution="Natural Earth; additional city coordinates rounded from GeoNames "
                            "(https://www.geonames.org/, CC BY 4.0 https://creativecommons.org/licenses/by/4.0/)")
    path = Path(__file__).parent / "Resources/RouteAtlas.json"
    path.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")) + "\n", encoding="utf8")
