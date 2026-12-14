# map-data

Builds the offline map and routing data for the bike map app, one region at a time.

Per region the build produces:

| File | Content | Tool |
|---|---|---|
| `<region>-base.pmtiles` | Base map (OpenMapTiles schema, labels in de/en) | Planetiler |
| `<region>-outdoor.pmtiles` | Cycling/hiking routes, trails with `sac_scale`/`mtb:scale`/surface, outdoor POIs | Planetiler + `profiles/OutdoorProfile.java` |
| `<region>-contours.pmtiles` | Contour lines every 20 m (`idx=1` every 100 m) | GDAL + tippecanoe |
| `<region>-hillshade.pmtiles` | Terrarium-encoded elevation tiles (512 px, WebP lossless) for MapLibre `raster-dem` | GDAL + `scripts/terrain_tiles.py` |
| `routing/*.rd5` | BRouter routing tiles (5°×5°) covering the region | mirrored from brouter.de |

## Local build

Requirements: Java 25+ (Planetiler 0.11), Docker, curl, Python 3.

```bash
# one-time tools
mkdir -p work/tools
curl -fsSL -o work/tools/planetiler.jar https://github.com/onthegomap/planetiler/releases/download/v0.11.2/planetiler.jar
curl -fsSL https://github.com/protomaps/go-pmtiles/releases/download/v1.31.2/go-pmtiles_1.31.2_Linux_x86_64.tar.gz | tar xz -C work/tools pmtiles
docker build -t map-data/tippecanoe:2.79.0 docker/tippecanoe
docker pull ghcr.io/osgeo/gdal:ubuntu-small-3.13.1

# inputs (OSM extract, Copernicus DEM tiles, BRouter tiles) and build
scripts/download.sh regions/austria.env
scripts/build-region.sh regions/austria.env            # or: ... base outdoor contours hillshade routing outline
```

Results go to `work/<region>/out/`, timings and sizes to `work/<region>/report.txt`. `work/` is not committed.

## CI (GitHub Actions)

`.github/workflows/build.yml` runs monthly (2nd day, 03:00 UTC) and on demand (*Run workflow*):

1. **prepare**: creates a draft release `data-YYYY-MM-DD-<run>`.
2. **build**: one job per `regions/*.env`, builds the region and uploads its files plus `region-<id>.json`.
3. **publish**: merges the fragments into `regions.json`, publishes the release as *latest*, keeps the newest 2 releases.

If a run fails, its draft release is deleted. The app reads
`https://github.com/wbauer-dev/map-data/releases/latest/download/regions.json`.

## Regions

A region is a small env file in `regions/`: id, name, OSM extract sources (tried in order: Geofabrik, which keeps border-crossing ways complete, then the faster openstreetmap.fr), outline (`.poly`), bounding box and the BRouter tiles it needs.

## Licences and attribution

- Map data © OpenStreetMap contributors, ODbL.
- Base map schema © OpenMapTiles (CC-BY 4.0).
- Elevation: Copernicus DEM GLO-30 © DLR e.V. 2010-2014 and © Airbus Defence and Space GmbH 2014-2018, provided under COPERNICUS by the European Union and ESA.
- Routing data: BRouter segments (from OpenStreetMap data), BRouter is MIT licensed.
- Fonts used by the app: Noto Sans (SIL OFL).
