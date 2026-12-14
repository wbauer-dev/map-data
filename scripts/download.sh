#!/usr/bin/env bash
# Download all inputs for one region into work/<region>/input.
# Usage: scripts/download.sh regions/austria.env
# Re-runnable: finished files are skipped, partial files are resumed.
set -euo pipefail
source "$1"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IN="$ROOT/work/$REGION_ID/input"
mkdir -p "$IN/dem" "$IN/rd5"

fetch() { # url dest
  if [[ -s "$2" ]]; then echo "skip $(basename "$2")"; return; fi
  echo "get  $1"
  if curl -fsSL --retry 5 -C - -o "$2.part" "$1"; then mv "$2.part" "$2"; else echo "FAIL $1"; return 1; fi
}
export -f fetch

# 1) OpenStreetMap extract and the region's boundary
fetch "https://download.geofabrik.de/${GEOFABRIK_PATH}.poly" "$IN/$REGION_ID.poly"
fetch "https://download.geofabrik.de/${GEOFABRIK_PATH}-latest.osm.pbf" "$IN/$REGION_ID.osm.pbf" &

# 2) BRouter routing tiles (one at a time, community server) and the matching lookups.dat
(
  fetch "https://brouter.de/brouter/profiles2/lookups.dat" "$IN/rd5/lookups.dat"
  for t in $RD5_TILES; do fetch "https://brouter.de/brouter/segments4/$t.rd5" "$IN/rd5/$t.rd5"; done
) &

# 3) Copernicus GLO-30 DEM, 1x1 degree tiles covering the bbox, 4 in parallel
IFS=, read -r W S E N <<<"$BBOX"
for lat in $(seq "${S%.*}" "${N%.*}"); do
  for lon in $(seq "${W%.*}" "${E%.*}"); do
    name=$(printf 'Copernicus_DSM_COG_10_N%02d_00_E%03d_00_DEM' "$lat" "$lon")
    echo "https://copernicus-dem-30m.s3.amazonaws.com/$name/$name.tif $IN/dem/$name.tif"
  done
done | xargs -P 4 -n 2 bash -c 'fetch "$0" "$1"' &

wait
echo "done: $(du -sh "$IN" | cut -f1) in $IN"
