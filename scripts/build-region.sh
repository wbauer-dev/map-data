#!/usr/bin/env bash
# Build all map files for one region from work/<region>/input into work/<region>/out.
# Usage: scripts/build-region.sh regions/austria.env [step...]
#   steps: base outdoor contours hillshade routing outline   (default: all)
# Writes timings and sizes to work/<region>/report.txt.
set -euo pipefail
source "$1"; shift
STEPS="${*:-base outdoor contours hillshade routing outline}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$ROOT/work"
IN="$W/$REGION_ID/input"
OUT="$W/$REGION_ID/out"
TMP="$W/$REGION_ID/tmp"
REPORT="$W/$REGION_ID/report.txt"
mkdir -p "$OUT" "$TMP"

PLANETILER="$W/tools/planetiler.jar"
PMTILES="$W/tools/pmtiles"
GDAL_IMAGE="${GDAL_IMAGE:-ghcr.io/osgeo/gdal:ubuntu-small-3.13.1}"
TIPPECANOE_IMAGE="${TIPPECANOE_IMAGE:-map-data/tippecanoe:2.79.0}"
JAVA_MEM="${JAVA_MEM:-8g}"
# Attribution stored in the elevation PMTiles. MapLibre Android only shows attributions that are HTML links.
export COPERNICUS_ATTRIBUTION='<a href="https://dataspace.copernicus.eu/explore-data/data-collections/copernicus-contributing-missions/collections-description/COP-DEM" target="_blank">&copy; DLR e.V. 2010-2014 and &copy; Airbus Defence and Space GmbH 2014-2018, Copernicus DEM GLO-30 provided under COPERNICUS by the European Union and ESA</a>'

gdal() { docker run --rm --user "$(id -u):$(id -g)" -e COPERNICUS_ATTRIBUTION -v "$ROOT:$ROOT" -w "$ROOT" "$GDAL_IMAGE" "$@"; }
tippecanoe() { docker run --rm --user "$(id -u):$(id -g)" -v "$ROOT:$ROOT" -w "$ROOT" "$TIPPECANOE_IMAGE" "$@"; }

# Sample disk usage of work/ every 5 s while a step runs, report the peak.
run_step() { # name command...
  local name=$1; shift
  local peakfile="$TMP/.peak"; echo 0 > "$peakfile"
  ( while sleep 5; do
      cur=$(du -sm "$W" 2>/dev/null | cut -f1)
      [[ $cur -gt $(cat "$peakfile") ]] && echo "$cur" > "$peakfile"
    done ) >/dev/null 2>&1 & SAMPLER=$!
  # stop the sampler even if the step fails (set -e), otherwise it keeps running orphaned
  trap 'kill $SAMPLER 2>/dev/null || true' EXIT
  local t0=$SECONDS
  echo "== $name"
  "$@"
  kill $SAMPLER 2>/dev/null || true
  printf '%-10s %6ss  peak work/ %6s MB\n' "$name" $((SECONDS - t0)) "$(cat "$peakfile")" | tee -a "$REPORT"
}

step_base() {
  java -Xmx"$JAVA_MEM" -jar "$PLANETILER" openmaptiles \
    --osm-path="$IN/$REGION_ID.osm.pbf" --download --download-dir="$W/cache/sources" --download-osm=false \
    --tmpdir="$TMP/planetiler" --languages=de,en --bounds="$BBOX" \
    --output="$OUT/$REGION_ID-base.pmtiles" --force
}

step_outdoor() {
  javac --release 21 -implicit:none -sourcepath /nonexistent -cp "$PLANETILER" \
    -d "$W/build/profiles" "$ROOT/profiles/OutdoorProfile.java"
  java -Xmx"$JAVA_MEM" -cp "$PLANETILER:$W/build/profiles" OutdoorProfile \
    --osm-path="$IN/$REGION_ID.osm.pbf" --tmpdir="$TMP/planetiler" --bounds="$BBOX" \
    --output="$OUT/$REGION_ID-outdoor.pmtiles" --force
}

dem_vrt() {
  [[ -s "$TMP/dem.vrt" ]] || gdal gdalbuildvrt -q "$TMP/dem.vrt" "$IN"/dem/*.tif
}

step_contours() {
  IFS=, read -r w s e n <<<"$BBOX"
  dem_vrt
  # Smooth the surface model a little (2x coarser, average) to calm forest/building noise.
  gdal gdalwarp -q -overwrite -te "$w" "$s" "$e" "$n" -tr 0.000555555 0.000555555 -r average \
    -co COMPRESS=DEFLATE -co TILED=YES "$TMP/dem.vrt" "$TMP/dem-smooth.tif"
  gdal gdal_contour -q -a ele -i 20 -f FlatGeobuf "$TMP/dem-smooth.tif" "$TMP/contours.fgb"
  # idx=1 marks index lines (every 100 m); shown alone below z12.
  gdal ogr2ogr -f FlatGeobuf -nln contours "$TMP/contours-idx.fgb" "$TMP/contours.fgb" -dialect SQLite \
    -sql "SELECT GEOMETRY, CAST(ele AS INTEGER) AS ele, CASE WHEN CAST(ele AS INTEGER) % 100 = 0 THEN 1 ELSE 0 END AS idx FROM contour WHERE ele > 0"
  tippecanoe -q -o "$OUT/$REGION_ID-contours.pmtiles" --force -l contours -Z9 -z14 \
    -T ele:int -T idx:int \
    -j '{"contours":["any",[">=","$zoom",12],["==","idx",1]]}' \
    --attribution "$COPERNICUS_ATTRIBUTION" \
    "$TMP/contours-idx.fgb"
  rm -f "$TMP/contours.fgb" "$TMP/contours-idx.fgb"
}

step_hillshade() {
  dem_vrt
  gdal python3 "$ROOT/scripts/terrain_tiles.py" --dem "$TMP/dem.vrt" --bbox "$BBOX" \
    --minzoom 5 --maxzoom 11 --tile-size 512 --quantize 0.25 --out "$TMP/hillshade.mbtiles"
  "$PMTILES" convert "$TMP/hillshade.mbtiles" "$OUT/$REGION_ID-hillshade.pmtiles"
  rm -f "$TMP/hillshade.mbtiles"
}

step_routing() {
  mkdir -p "$OUT/routing"
  for t in $RD5_TILES lookups; do
    f="$IN/rd5/$t.rd5"; [[ $t == lookups ]] && f="$IN/rd5/lookups.dat"
    cp -f "$f" "$OUT/routing/"
  done
}

step_outline() {
  python3 "$ROOT/scripts/catalog.py" outline "$IN/$REGION_ID.poly" "$OUT/$REGION_ID.geojson"
}

echo "# $REGION_ID build $(date -Iseconds)" >> "$REPORT"
for s in $STEPS; do run_step "$s" "step_$s"; done
echo "-- output sizes" | tee -a "$REPORT"
du -sh "$OUT"/* "$OUT"/routing/* 2>/dev/null | tee -a "$REPORT"
