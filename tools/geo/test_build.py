"""Checks of build.py's city build on a tiny CSV. Run: python3 -I tools/geo/test_build.py"""
import os
import struct
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import build  # noqa: E402

CSV = """0.0.0.0,0.255.255.255,ZZ,ZZ,,,0,0
8.0.0.0,8.0.0.255,NA,US,California,"San Diego",32.7349,-117.097
8.0.1.0,8.0.1.255,NA,US,California,"San Diego",32.7349,-117.097
8.0.2.0,8.0.2.255,NA,US,California,"Los Angeles",34.0522,-118.244
8.0.4.0,8.0.4.255,NA,US,California,"San Diego",32.7349,-117.097
20.0.0.0,20.0.0.255,EU,DE,Hesse,Frankfurt,50.1109,8.6821
30.0.0.0,30.0.0.255,EU,DE,Bavaria,,0,0
2001:db8::,2001:db8:0:ffff:ffff:ffff:ffff:ffff,EU,DE,Hesse,Frankfurt,50.1109,8.6821
2001:db8:1::,2001:db8:1:ffff:ffff:ffff:ffff:ffff,EU,DE,Hesse,Frankfurt,50.1109,8.6821
"""


def parse(blob):
    assert blob[:4] == b"AVGC" and blob[4] == 1
    n_places, pool_size, n4, n6 = struct.unpack(">IIII", blob[13:29])
    at = 29
    places = []
    for _ in range(n_places):
        country, region, city, lat, lon = struct.unpack(">2sIIii", blob[at : at + 18])
        places.append((country.decode(), region, city, lat, lon))
        at += 18
    pool = blob[at : at + pool_size]
    at += pool_size
    s4 = struct.unpack(">%dI" % n4, blob[at : at + 4 * n4])
    at += 4 * n4
    p4 = struct.unpack(">%dI" % n4, blob[at : at + 4 * n4])
    at += 4 * n4
    s6 = struct.unpack(">%dQ" % n6, blob[at : at + 8 * n6])
    at += 8 * n6
    p6 = struct.unpack(">%dI" % n6, blob[at : at + 4 * n6])
    at += 4 * n6
    assert at == len(blob)
    return places, pool, s4, p4, s6, p6


def text(pool, offset):
    return pool[offset + 1 : offset + 1 + pool[offset]].decode()


class CityBuild(unittest.TestCase):
    def test_merges_neighbours_and_stores_strings_once(self):
        with tempfile.TemporaryDirectory() as d:
            src, out = os.path.join(d, "c.csv"), os.path.join(d, "geocity.bin")
            open(src, "w").write(CSV)
            build.build_city(src, out, "2026-12")
            places, pool, s4, p4, s6, p6 = parse(open(out, "rb").read())
        names = [(c, text(pool, r), text(pool, ci)) for c, r, ci, _, _ in places]
        # Place 0 is unknown; San Diego appears once although it has three ranges.
        self.assertEqual(names[0][0], "ZZ")
        self.assertEqual(names.count(("US", "California", "San Diego")), 1)
        # The two neighbouring San Diego ranges are one entry; the third is separate.
        san_diego = names.index(("US", "California", "San Diego"))
        starts = [(s, p) for s, p in zip(s4, p4)]
        self.assertIn((0x08000000, san_diego), starts)
        self.assertNotIn((0x08000100, san_diego), starts)
        self.assertIn((0x08000400, san_diego), starts)
        # The gap after 8.0.2.255 is an unknown entry, not San Diego.
        self.assertIn((0x08000300, 0), starts)
        # Sorted, first starts at 0.
        self.assertEqual(s4[0], 0)
        self.assertEqual(list(s4), sorted(s4))
        # A place with no point keeps no coordinates.
        bavaria = [p for p in places if text(pool, p[1]) == "Bavaria"][0]
        self.assertEqual((bavaria[3], bavaria[4]), (build.NO_COORDINATES,) * 2)
        # IPv6: two neighbouring /48 ranges of one place are one entry; the list starts at 0.
        self.assertEqual(s6[0], 0)
        frankfurt = names.index(("DE", "Hesse", "Frankfurt"))
        self.assertEqual(p6.count(frankfurt), 1)
        self.assertEqual(s6[p6.index(frankfurt)], 0x20010DB800000000)
        self.assertEqual(len(places), len(set(places)))

    def test_clip_never_cuts_a_character(self):
        self.assertEqual(len(build.clip("é" * 200)), 254)
        self.assertEqual(build.clip("abc"), b"abc")


if __name__ == "__main__":
    unittest.main()
