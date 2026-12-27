# Map data of the Network tab

The map at the top of a run's Network tab works offline. Two small files come from two public
data sets; the app makes no network call for them.

| Resource | Size | Made from |
|---|---|---|
| `GeoIP.dataset/geoip.bin` | about 4.9 MB | DB-IP Lite country, December 2026 (`dbip-country-lite-2026-12.csv.gz`) |
| `GeoMap.dataset/geomap.bin` | about 19 KB | Natural Earth 110m, `ne_110m_land` and `ne_110m_admin_0_countries` |

Both sit in the design system's asset catalog, `apps/Aviary/DesignSystem/Colors.xcassets`, as
data sets, so Swift Package Manager and Xcode bundle them with no change to `Package.swift`. The
app reads them with `NSDataAsset`.

## The city file (not in git)

`apps/Aviary/Resources/geocity.bin` makes the map's dots cities instead of countries. It is about
89 MB, so it is not in git (`.gitignore`). `make geo-data` makes it: it downloads the pinned
DB-IP City Lite month, checks the SHA-256, builds the file and deletes the download. `make app`
and `make install-preview` bundle it when it exists, because `apps/Aviary/Resources` is a source
folder of the app target (xcodegen takes the file that is there when it runs). Without the file
the app uses the country table above and says so under the map.

| What | Size |
|---|---|
| Download `dbip-city-lite-2026-12.csv.gz` | 85 MB (SHA-256 `2abbd3e236894e0ac2e4c618da9a9eb107409a9a672dc6cdb23537bb08882584`) |
| Unpacked CSV | 666 MB (7,524,275 rows) |
| `geocity.bin` | 88,606,112 bytes: 563,824 places, 3,598,471 IPv4 entries, 3,920,223 IPv6 entries |

DB-IP replaces the monthly files, so an old month may disappear from the server. To move to a
new month, change `GEO_MONTH` and `GEO_CITY_SHA256` in the Makefile (the hash of the new
download is printed by `shasum -a 256`); the script refuses a download whose hash differs.

`geocity.bin` (big endian): `AVGC`, version byte (1), 8 ASCII bytes with the month, `u32` place
count, `u32` string pool size, `u32` IPv4 entry count, `u32` IPv6 entry count (29 bytes); then the
places, 18 bytes each (country, 2 bytes; region and city, each a `u32` offset into the pool;
latitude and longitude, each an `i32` in ten-thousandths of a degree, `-2^31` for none); then the
pool (a length byte and UTF-8 bytes per string, the empty string at offset 0); then the IPv4
starts (`u32`), the IPv4 place numbers (`u32`), the IPv6 starts (the top 64 bits, `u64`) and the
IPv6 place numbers (`u32`). Place 0 is "unknown". An entry holds from its start to the next
start; each list starts at 0; neighbouring ranges of one place are one entry. The app reads it
through a memory map and refuses a file whose size does not match its header.
`python3 -I tools/geo/test_build.py` checks the merging on a tiny CSV.

## Licences

- IP geolocation by DB-IP (https://db-ip.com), licence CC BY 4.0 (the country and the city
  files). The map says so in its
  caption: "IP geolocation by DB-IP (db-ip.com), CC BY 4.0."
- Natural Earth (https://www.naturalearthdata.com): public domain.

## Formats (all numbers big endian)

`geoip.bin`: `AVGI`, version byte (1), 8 ASCII bytes with the DB-IP month (such as `2026-12`),
`u16` country count N, N two-letter codes (code 0 is `ZZ`, "unknown"), `u32` IPv4 entry count,
`u32` IPv6 entry count, then the IPv4 starts (`u32` each, sorted), the IPv4 country indexes (one
byte each), the IPv6 starts (the top 64 bits of the address, `u64` each, sorted) and the IPv6
country indexes. An entry holds from its start to the start of the next. The first entry of each
list starts at 0, and gaps in the source are entries of index 0, so a lookup is one binary
search for the last start that is not above the address.

`geomap.bin`: `AVGM`, version byte (1), `u16` country count, then per country the code (2
bytes), a name length byte, the name (UTF-8), and the label point as two `i16` (longitude and
latitude, in hundredths of a degree); then `u32` ring count and per ring a `u16` point count
and the points as two `i16` each. Rings are the land outline, simplified (Douglas-Peucker,
0.12 degrees); fill them with the even-odd rule.

## Rebuild

```
mkdir -p .build/geo-src/dbip .build/geo-src/ne
curl -fsSL -o .build/geo-src/dbip/dbip.csv.gz \
  https://download.db-ip.com/free/dbip-country-lite-YYYY-MM.csv.gz
gunzip .build/geo-src/dbip/dbip.csv.gz
for f in ne_110m_land ne_110m_admin_0_countries; do
  curl -fsSL -o .build/geo-src/ne/$f.geojson \
    https://raw.githubusercontent.com/nvkelso/natural-earth-vector/master/geojson/$f.geojson
done
python3 -I tools/geo/build.py .build/geo-src apps/Aviary/DesignSystem/Colors.xcassets YYYY-MM
rm -rf .build/geo-src
```

The downloaded files are untrusted data: keep them in their own empty folder and keep the
script outside it. The script refuses a source that has a country with no label point.
Places the DB-IP table has and Natural Earth 110m does not draw (islands and small states) have
a hand-written label point in the `EXTRA` list of `build.py`.
