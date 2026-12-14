#!/usr/bin/env bash
# Download all inputs for one region into work/<region>/input.
# Usage: scripts/download.sh regions/austria.env
# Re-runnable: finished files are skipped, partial files are resumed.
# Prints progress every 60 s, so a slow or stalled server is visible in CI logs.
set -euo pipefail
source "$1"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IN="$ROOT/work/$REGION_ID/input"
mkdir -p "$IN/dem" "$IN/rd5"
export IN

fetch() { # url dest
  if [[ -s "$2" ]]; then echo "skip $(basename "$2")"; return; fi
  local t0=$SECONDS
  echo "get  $1"
  # Abort a transfer that stays below 20 KB/s for 2 min, then resume it (-C -) on retry.
  # --retry covers timeouts (incl. that stall abort), 429 and 5xx; a 404 fails at once.
  if curl -fsSL -C - --retry 10 --retry-delay 15 --retry-connrefused \
       --connect-timeout 30 --speed-limit 20000 --speed-time 120 \
       -o "$2.part" "$1"; then
    mv "$2.part" "$2"
    echo "done $(basename "$2") $(( $(stat -c %s "$2") / 1048576 )) MB in $((SECONDS - t0)) s"
  else
    echo "FAIL $1"; return 1
  fi
}
export -f fetch

fetch_first() { # dest url... : try sources in order; a partial file from one source is never resumed from another
  local dest=$1; shift
  for url in "$@"; do
    fetch "$url" "$dest" && return 0
    rm -f "${dest:?}.part"
  done
  return 1
}

progress() { # print size and rate of every partial download once a minute
  declare -A last
  while sleep 60; do
    while IFS= read -r -d '' f; do
      size=$(stat -c %s "$f" 2>/dev/null || echo 0)
      prev=${last[$f]:-$size}
      echo "  ... $(basename "$f" .part): $((size / 1048576)) MB, $(( (size - prev) / 60 / 1024 )) KB/s"
      last[$f]=$size
    done < <(find "$IN" -name '*.part' -print0)
  done
}
progress & PROGRESS=$!
# Killing the loop's `sleep` ends the loop; killing only the loop would leave the sleep running.
trap 'pkill -P $PROGRESS 2>/dev/null; kill $PROGRESS 2>/dev/null || true' EXIT

pids=()

# 1) OpenStreetMap extract and the region's boundary
fetch "$POLY_URL" "$IN/$REGION_ID.poly"
# shellcheck disable=SC2086 # OSM_URLS is a space-separated list
fetch_first "$IN/$REGION_ID.osm.pbf" $OSM_URLS & pids+=($!)

# 2) BRouter routing tiles (one at a time, community server) and the matching lookups.dat
(
  fetch "https://brouter.de/brouter/profiles2/lookups.dat" "$IN/rd5/lookups.dat"
  for t in $RD5_TILES; do fetch "https://brouter.de/brouter/segments4/$t.rd5" "$IN/rd5/$t.rd5"; done
) & pids+=($!)

# 3) Copernicus GLO-30 DEM, 1x1 degree tiles covering the bbox, 4 in parallel
IFS=, read -r W S E N <<<"$BBOX"
for lat in $(seq "${S%.*}" "${N%.*}"); do
  for lon in $(seq "${W%.*}" "${E%.*}"); do
    name=$(printf 'Copernicus_DSM_COG_10_N%02d_00_E%03d_00_DEM' "$lat" "$lon")
    echo "https://copernicus-dem-30m.s3.amazonaws.com/$name/$name.tif $IN/dem/$name.tif"
  done
done | xargs -P 4 -n 2 bash -c 'fetch "$0" "$1"' & pids+=($!)

# Fail if any group failed (plain `wait` would ignore the exit codes).
status=0
for p in "${pids[@]}"; do wait "$p" || status=1; done
echo "inputs: $(du -sh "$IN" | cut -f1) in $IN"
exit $status
