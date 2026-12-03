#!/bin/bash
# Downloads the pinned DB-IP City Lite month, checks its SHA-256, and builds geocity.bin.
#
# Usage, from the repository root: tools/geo/fetch.sh MONTH SHA256 OUT_FILE
#   (`make geo-data` calls it with the pinned values.)
#
# The download goes into its own empty folder under .build/geo-src/, is treated as untrusted
# data (hash check before it is opened, Python run with -I from outside the folder), and the
# folder is deleted at the end, also when something fails. Needs about 2 GB of free disk.
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: tools/geo/fetch.sh MONTH SHA256 OUT_FILE" >&2
  exit 2
fi
month="$1"
want="$2"
out="$3"
work=".build/geo-src"

free_kb=$(df -k . | awk 'NR==2 {print $4}')
if [ "$free_kb" -lt 2500000 ]; then
  echo "geo-data: less than 2.5 GB free on this disk; free some space first." >&2
  exit 1
fi

cleanup() { rm -rf "$work"; }
trap cleanup EXIT
rm -rf "$work"
mkdir -p "$work/city"

url="https://download.db-ip.com/free/dbip-city-lite-${month}.csv.gz"
echo "geo-data: downloading $url"
curl -fsSL -o "$work/city/dbip-city.csv.gz" "$url"

got=$(shasum -a 256 "$work/city/dbip-city.csv.gz" | awk '{print $1}')
if [ "$got" != "$want" ]; then
  echo "geo-data: SHA-256 of the download is $got, expected $want. Nothing was built." >&2
  echo "geo-data: DB-IP replaces the files each month; to use a new month, pin its hash in the Makefile." >&2
  exit 1
fi

gunzip "$work/city/dbip-city.csv.gz"
mkdir -p "$(dirname "$out")"
python3 -I tools/geo/build.py city "$work/city/dbip-city.csv" "$out.tmp" "$month"
mv "$out.tmp" "$out"
ls -l "$out"
