#!/usr/bin/env python3
"""Builds the offline map resources of the app from public data sets.

City file: `python3 -I tools/geo/build.py city SRC_CSV OUT_FILE LABEL`, where SRC_CSV is the
unpacked DB-IP City Lite CSV. It writes one file, `geocity.bin` (see README.md); it is not kept
in git, `make geo-data` makes it.

Country files: run it with `python3 -I tools/geo/build.py SRC_DIR OUT_DIR LABEL`, where SRC_DIR holds
`dbip/dbip.csv` (DB-IP Lite country, unpacked) and `ne/ne_110m_land.geojson` and
`ne/ne_110m_admin_0_countries.geojson` (Natural Earth 110m). It writes two data sets into
OUT_DIR, which is an asset catalog of the design system: `GeoIP.dataset/geoip.bin` and
`GeoMap.dataset/geomap.bin`. See README.md for the formats and the licences.
"""
import array
import csv
import ipaddress
import json
import os
import struct
import sys

# Countries and territories that the DB-IP table knows and Natural Earth 110m does not draw.
# Code, name, longitude, latitude (a label point, not a border).
EXTRA = [
    ("AD", "Andorra", 1.52, 42.55), ("AG", "Antigua and Barbuda", -61.8, 17.06),
    ("AI", "Anguilla", -63.07, 18.22), ("AS", "American Samoa", -170.7, -14.3),
    ("AW", "Aruba", -69.97, 12.52), ("AX", "Aland Islands", 19.95, 60.2),
    ("BB", "Barbados", -59.55, 13.19), ("BH", "Bahrain", 50.55, 26.07),
    ("BL", "Saint Barthelemy", -62.85, 17.9), ("BM", "Bermuda", -64.75, 32.3),
    ("BQ", "Caribbean Netherlands", -68.26, 12.18), ("BV", "Bouvet Island", 3.36, -54.42),
    ("CC", "Cocos Islands", 96.83, -12.16), ("CK", "Cook Islands", -159.78, -21.24),
    ("CV", "Cabo Verde", -23.6, 15.1), ("CW", "Curacao", -68.99, 12.17),
    ("CX", "Christmas Island", 105.69, -10.49), ("DM", "Dominica", -61.37, 15.41),
    ("FM", "Micronesia", 158.2, 6.9), ("FO", "Faroe Islands", -6.9, 62.0),
    ("GD", "Grenada", -61.68, 12.12), ("GF", "French Guiana", -53.1, 3.93),
    ("GG", "Guernsey", -2.58, 49.46), ("GI", "Gibraltar", -5.35, 36.14),
    ("GP", "Guadeloupe", -61.55, 16.25), ("GS", "South Georgia", -36.5, -54.4),
    ("GU", "Guam", 144.79, 13.44), ("HK", "Hong Kong", 114.17, 22.32),
    ("HM", "Heard Island and McDonald Islands", 73.5, -53.1), ("IM", "Isle of Man", -4.55, 54.24),
    ("IO", "British Indian Ocean Territory", 72.4, -7.3), ("JE", "Jersey", -2.13, 49.21),
    ("KI", "Kiribati", 173.0, 1.87), ("KM", "Comoros", 43.87, -11.7),
    ("KN", "Saint Kitts and Nevis", -62.78, 17.36), ("KY", "Cayman Islands", -81.25, 19.31),
    ("LC", "Saint Lucia", -60.98, 13.91), ("LI", "Liechtenstein", 9.55, 47.14),
    ("MC", "Monaco", 7.42, 43.74), ("MF", "Saint Martin", -63.05, 18.08),
    ("MH", "Marshall Islands", 171.2, 7.1), ("MO", "Macao", 113.54, 22.2),
    ("MP", "Northern Mariana Islands", 145.75, 15.2), ("MQ", "Martinique", -61.0, 14.64),
    ("MS", "Montserrat", -62.19, 16.74), ("MT", "Malta", 14.38, 35.9),
    ("MU", "Mauritius", 57.55, -20.35), ("MV", "Maldives", 73.5, 3.2),
    ("NF", "Norfolk Island", 167.95, -29.04), ("NR", "Nauru", 166.93, -0.52),
    ("NU", "Niue", -169.87, -19.05), ("PF", "French Polynesia", -149.4, -17.68),
    ("PM", "Saint Pierre and Miquelon", -56.33, 46.83), ("PN", "Pitcairn Islands", -128.32, -24.38),
    ("PW", "Palau", 134.5, 7.5), ("RE", "Reunion", 55.54, -21.12),
    ("SC", "Seychelles", 55.45, -4.68), ("SG", "Singapore", 103.82, 1.35),
    ("SH", "Saint Helena", -5.7, -15.96), ("SJ", "Svalbard and Jan Mayen", 16.0, 77.9),
    ("SM", "San Marino", 12.46, 43.94), ("ST", "Sao Tome and Principe", 6.61, 0.19),
    ("SX", "Sint Maarten", -63.06, 18.04), ("TC", "Turks and Caicos Islands", -71.8, 21.8),
    ("TK", "Tokelau", -171.85, -9.17), ("TO", "Tonga", -175.2, -21.18),
    ("TV", "Tuvalu", 179.2, -8.52), ("UM", "US Minor Outlying Islands", -176.6, 0.2),
    ("VA", "Vatican City", 12.45, 41.9), ("VC", "Saint Vincent and the Grenadines", -61.2, 13.25),
    ("VG", "British Virgin Islands", -64.64, 18.42), ("VI", "US Virgin Islands", -64.9, 18.34),
    ("WF", "Wallis and Futuna", -176.2, -13.77), ("WS", "Samoa", -172.1, -13.76),
    ("YT", "Mayotte", 45.15, -12.83),
]


def be(fmt, *values):
    return struct.pack(">" + fmt, *values)


def build_ip(src, out_dir, label):
    rows = list(csv.reader(open(os.path.join(src, "dbip", "dbip.csv"), encoding="utf-8")))
    codes = ["ZZ"] + sorted({r[2] for r in rows if r[2] != "ZZ"})
    index = {c: i for i, c in enumerate(codes)}
    assert len(codes) < 256, "country index must fit in one byte"

    v4_starts, v4_idx = [], []
    v6_starts, v6_idx = [], []

    def put(starts, idxs, start, idx):
        if idxs and idxs[-1] == idx:
            return  # the same country continues
        starts.append(start)
        idxs.append(idx)

    prev4_end = -1
    prev6_end = -1
    for a, b, c in rows:
        first = ipaddress.ip_address(a)
        last = ipaddress.ip_address(b)
        idx = index.get(c, 0)
        if first.version == 4:
            s, e = int(first), int(last)
            if s > prev4_end + 1:
                put(v4_starts, v4_idx, prev4_end + 1, 0)
            put(v4_starts, v4_idx, s, idx)
            prev4_end = e
        else:
            s, e = int(first) >> 64, int(last) >> 64
            s = max(s, prev6_end + 1)
            if s > e:
                continue
            if s > prev6_end + 1:
                put(v6_starts, v6_idx, prev6_end + 1, 0)
            put(v6_starts, v6_idx, s, idx)
            prev6_end = e
    if prev4_end < 0xFFFFFFFF:
        put(v4_starts, v4_idx, prev4_end + 1, 0)
    if prev6_end < 0xFFFFFFFFFFFFFFFF:
        put(v6_starts, v6_idx, prev6_end + 1, 0)

    data = bytearray(b"AVGI")
    data += be("B", 1)
    data += label.encode("ascii").ljust(8)[:8]
    data += be("H", len(codes))
    for code in codes:
        data += code.encode("ascii")
    data += be("II", len(v4_starts), len(v6_starts))
    data += b"".join(be("I", s) for s in v4_starts)
    data += bytes(v4_idx)
    data += b"".join(be("Q", s) for s in v6_starts)
    data += bytes(v6_idx)
    write(out_dir, "GeoIP", "geoip.bin", bytes(data))
    return codes


def simplify(points, tolerance):
    """Douglas-Peucker on one ring, without the closing point."""
    if len(points) < 4:
        return points

    def dist(p, a, b):
        (x, y), (x1, y1), (x2, y2) = p, a, b
        dx, dy = x2 - x1, y2 - y1
        if dx == 0 and dy == 0:
            return ((x - x1) ** 2 + (y - y1) ** 2) ** 0.5
        t = max(0, min(1, ((x - x1) * dx + (y - y1) * dy) / (dx * dx + dy * dy)))
        return ((x - (x1 + t * dx)) ** 2 + (y - (y1 + t * dy)) ** 2) ** 0.5

    keep = [False] * len(points)
    keep[0] = keep[-1] = True
    stack = [(0, len(points) - 1)]
    while stack:
        lo, hi = stack.pop()
        far, at = 0.0, None
        for i in range(lo + 1, hi):
            d = dist(points[i], points[lo], points[hi])
            if d > far:
                far, at = d, i
        if at is not None and far > tolerance:
            keep[at] = True
            stack += [(lo, at), (at, hi)]
    return [p for p, k in zip(points, keep) if k]


def q(value):
    return max(-32768, min(32767, int(round(value * 100))))


def rings_of(geometry):
    kind, coords = geometry["type"], geometry["coordinates"]
    polygons = [coords] if kind == "Polygon" else coords
    for polygon in polygons:
        for ring in polygon:
            yield ring


def build_map(src, out_dir, ip_codes):
    countries = json.load(open(os.path.join(src, "ne", "ne_110m_admin_0_countries.geojson")))
    places = {}
    for feature in countries["features"]:
        p = feature["properties"]
        code = p.get("ISO_A2_EH") or p.get("ISO_A2")
        if not code or code == "-99":
            continue
        places[code] = (p["NAME"], float(p["LABEL_X"]), float(p["LABEL_Y"]))
    for code, name, lon, lat in EXTRA:
        places.setdefault(code, (name, lon, lat))
    missing = [c for c in ip_codes if c != "ZZ" and c not in places]
    assert not missing, "no place for " + ", ".join(missing)
    listed = sorted(c for c in places if c in ip_codes)

    land = json.load(open(os.path.join(src, "ne", "ne_110m_land.geojson")))
    rings = []
    for feature in land["features"]:
        for ring in rings_of(feature["geometry"]):
            pts = [(x, y) for x, y in ring[:-1]]
            pts = simplify(pts + [pts[0]], 0.12)[:-1]
            if len(pts) >= 3:
                rings.append(pts)

    data = bytearray(b"AVGM")
    data += be("B", 1)
    data += be("H", len(listed))
    for code in listed:
        name, lon, lat = places[code]
        raw = name.encode("utf-8")[:60]
        data += code.encode("ascii") + be("B", len(raw)) + raw + be("hh", q(lon), q(lat))
    data += be("I", len(rings))
    for ring in rings:
        data += be("H", len(ring))
        for x, y in ring:
            data += be("hh", q(x), q(y))
    write(out_dir, "GeoMap", "geomap.bin", bytes(data))


def write(out_dir, name, filename, data):
    folder = os.path.join(out_dir, name + ".dataset")
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, filename), "wb") as f:
        f.write(data)
    contents = {
        "data": [{"filename": filename, "idiom": "universal"}],
        "info": {"author": "xcode", "version": 1},
    }
    with open(os.path.join(folder, "Contents.json"), "w") as f:
        json.dump(contents, f, indent=2)
        f.write("\n")
    print(f"{name}: {len(data):,} bytes")


NO_COORDINATES = -(2**31)


def clip(text, limit=255):
    """At most `limit` UTF-8 bytes, cut at a character boundary."""
    raw = text.encode("utf-8")
    if len(raw) <= limit:
        return raw
    return raw[:limit].decode("utf-8", errors="ignore").encode("utf-8")


def build_city(csv_path, out_file, label):
    """One file: places (country, region, city, coordinates) and sorted address ranges that
    point at them. Equal neighbouring ranges are merged, and every string is stored once."""
    pool = bytearray(b"\x00")  # offset 0 is the empty string
    strings = {b"": 0}

    def intern(raw):
        at = strings.get(raw)
        if at is None:
            at = len(pool)
            pool.append(len(raw))
            pool.extend(raw)
            strings[raw] = at
        return at

    places = [(b"ZZ", 0, 0, NO_COORDINATES, NO_COORDINATES)]  # place 0: unknown
    index = {places[0]: 0}

    def place(country, region, city, lat, lon):
        if country == "ZZ":
            return 0
        try:
            la, lo = float(lat), float(lon)
        except ValueError:
            la = lo = 0.0
        has = not (la == 0 and lo == 0 and not city)
        key = (
            country.encode("ascii")[:2].ljust(2),
            intern(clip(region)),
            intern(clip(city)),
            round(la * 10000) if has else NO_COORDINATES,
            round(lo * 10000) if has else NO_COORDINATES,
        )
        at = index.get(key)
        if at is None:
            at = len(places)
            places.append(key)
            index[key] = at
        return at

    s4, p4 = array.array("I"), array.array("I")
    s6, p6 = array.array("Q"), array.array("I")

    def put(starts, idxs, start, idx):
        if idxs and idxs[-1] == idx:
            return
        starts.append(start)
        idxs.append(idx)

    prev4 = -1
    prev6 = -1
    with open(csv_path, encoding="utf-8", newline="") as f:
        for row in csv.reader(f):
            a, b, _continent, country, region, city, lat, lon = row[:8]
            at = place(country, region, city, lat, lon)
            first = ipaddress.ip_address(a)
            last = ipaddress.ip_address(b)
            if first.version == 4:
                start, end = int(first), int(last)
                if start > prev4 + 1:
                    put(s4, p4, prev4 + 1, 0)
                put(s4, p4, start, at)
                prev4 = end
            else:
                start, end = int(first) >> 64, int(last) >> 64
                start = max(start, prev6 + 1)
                if start > end:
                    continue
                if start > prev6 + 1:
                    put(s6, p6, prev6 + 1, 0)
                put(s6, p6, start, at)
                prev6 = end
    if prev4 < 0xFFFFFFFF:
        put(s4, p4, prev4 + 1, 0)
    if prev6 < 0xFFFFFFFFFFFFFFFF:
        put(s6, p6, prev6 + 1, 0)
    assert len(places) < 2**32 and len(pool) < 2**32

    out = bytearray(b"AVGC")
    out += be("B", 1)
    out += label.encode("ascii").ljust(8)[:8]
    out += be("IIII", len(places), len(pool), len(s4), len(s6))
    for country, region, city, lat, lon in places:
        out += country + be("IIii", region, city, lat, lon)
    out += pool
    for values, width in ((s4, "I"), (p4, "I"), (s6, "Q"), (p6, "I")):
        out += struct.pack(">%d%s" % (len(values), width), *values)
    with open(out_file, "wb") as f:
        f.write(out)
    print(
        f"geocity: {len(out):,} bytes, {len(places):,} places, {len(s4):,} IPv4 and "
        f"{len(s6):,} IPv6 entries, {len(pool):,} bytes of strings"
    )


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "city":
        build_city(sys.argv[2], sys.argv[3], sys.argv[4])
        return
    if len(sys.argv) != 4:
        sys.exit("usage: build.py SRC_DIR OUT_DIR LABEL   (LABEL such as 2026-12)")
    src, out_dir, label = sys.argv[1:4]
    codes = build_ip(src, out_dir, label)
    build_map(src, out_dir, set(codes))


if __name__ == "__main__":
    main()
