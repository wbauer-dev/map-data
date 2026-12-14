#!/usr/bin/env python3
"""Render terrarium-encoded raster-dem tiles from a DEM into an MBTiles file.

MapLibre computes hillshading (and optionally 3D terrain) from these tiles with a
`raster-dem` source using `"encoding": "terrarium"`.

Runs inside the GDAL container (needs osgeo.gdal + numpy, nothing else).

Usage:
  terrain_tiles.py --dem dem.vrt --bbox W,S,E,N --minzoom 5 --maxzoom 11 \
                   --tile-size 512 --out hillshade.mbtiles
"""
import argparse
import math
import os
import sqlite3
from concurrent.futures import ProcessPoolExecutor

import numpy as np
from osgeo import gdal

gdal.UseExceptions()
gdal.SetConfigOption("GDAL_CACHEMAX", "512")

COPERNICUS_ATTRIBUTION = os.environ.get(
    "COPERNICUS_ATTRIBUTION",
    '<a href="https://dataspace.copernicus.eu/explore-data/data-collections/copernicus-contributing-missions/'
    'collections-description/COP-DEM" target="_blank">&copy; DLR e.V. 2010-2014 and &copy; Airbus Defence and '
    'Space GmbH 2014-2018, Copernicus DEM GLO-30 provided under COPERNICUS by the European Union and ESA</a>',
)

EARTH = 2 * math.pi * 6378137.0
ORIGIN = EARTH / 2


def lonlat_to_tile(lon, lat, z):
    n = 2 ** z
    x = int((lon + 180.0) / 360.0 * n)
    lat_r = math.radians(lat)
    y = int((1.0 - math.asinh(math.tan(lat_r)) / math.pi) / 2.0 * n)
    return min(max(x, 0), n - 1), min(max(y, 0), n - 1)


def tile_bounds(z, x, y):
    size = EARTH / 2 ** z
    minx = -ORIGIN + x * size
    maxy = ORIGIN - y * size
    return minx, maxy - size, minx + size, maxy


def encode_terrarium(h, quantize):
    if quantize > 0:
        # Rounding removes sub-metre noise from the fraction channel, which compresses far better.
        h = np.round(h / quantize) * quantize
    v = np.clip(h, -32768.0, 32767.0) + 32768.0
    r = np.floor(v / 256.0)
    g = np.floor(v) - r * 256.0
    b = np.floor((v - np.floor(v)) * 256.0)
    return np.stack([r, g, b]).astype(np.uint8)


_dem = None


def _init(dem_path):
    global _dem
    _dem = gdal.Open(dem_path)


def render(args):
    z, x, y, tile_size, maxzoom, quantize = args
    minx, miny, maxx, maxy = tile_bounds(z, x, y)
    ds = gdal.Warp(
        "", _dem, format="MEM", dstSRS="EPSG:3857",
        outputBounds=(minx, miny, maxx, maxy), width=tile_size, height=tile_size,
        resampleAlg="bilinear" if z >= maxzoom else "average",
        dstNodata=-9999,
    )
    h = ds.GetRasterBand(1).ReadAsArray().astype(np.float64)
    if np.all(h == -9999):
        return z, x, y, None
    h[h == -9999] = 0.0
    rgb = encode_terrarium(h, quantize)
    mem = gdal.GetDriverByName("MEM").Create("", tile_size, tile_size, 3, gdal.GDT_Byte)
    for i in range(3):
        mem.GetRasterBand(i + 1).WriteArray(rgb[i])
    path = f"/vsimem/t_{os.getpid()}_{z}_{x}_{y}.webp"
    gdal.GetDriverByName("WEBP").CreateCopy(path, mem, options=["LOSSLESS=TRUE"])
    f = gdal.VSIFOpenL(path, "rb")
    gdal.VSIFSeekL(f, 0, 2)
    size = gdal.VSIFTellL(f)
    gdal.VSIFSeekL(f, 0, 0)
    data = gdal.VSIFReadL(1, size, f)
    gdal.VSIFCloseL(f)
    gdal.Unlink(path)
    return z, x, y, data


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--dem", required=True)
    p.add_argument("--bbox", required=True, help="W,S,E,N in degrees")
    p.add_argument("--minzoom", type=int, default=5)
    p.add_argument("--maxzoom", type=int, default=11)
    p.add_argument("--tile-size", type=int, default=512)
    p.add_argument("--out", required=True)
    p.add_argument("--workers", type=int, default=os.cpu_count())
    p.add_argument("--quantize", type=float, default=0.0, help="round heights to this step in metres (0 = off)")
    a = p.parse_args()
    w, s, e, n = (float(v) for v in a.bbox.split(","))

    jobs = []
    for z in range(a.minzoom, a.maxzoom + 1):
        x0, y0 = lonlat_to_tile(w, n, z)
        x1, y1 = lonlat_to_tile(e, s, z)
        jobs += [(z, x, y, a.tile_size, a.maxzoom, a.quantize) for x in range(x0, x1 + 1) for y in range(y0, y1 + 1)]

    if os.path.exists(a.out):
        os.remove(a.out)
    db = sqlite3.connect(a.out)
    db.executescript("""
      CREATE TABLE metadata (name TEXT, value TEXT);
      CREATE TABLE tiles (zoom_level INTEGER, tile_column INTEGER, tile_row INTEGER, tile_data BLOB);
      CREATE UNIQUE INDEX tile_index ON tiles (zoom_level, tile_column, tile_row);
    """)
    meta = {
        "name": "Terrain (terrarium)",
        "format": "webp",
        "type": "baselayer",
        "minzoom": str(a.minzoom),
        "maxzoom": str(a.maxzoom),
        "bounds": f"{w},{s},{e},{n}",
        "center": f"{(w + e) / 2},{(s + n) / 2},{a.minzoom}",
        # MapLibre Android only shows attributions that are HTML links.
        "attribution": COPERNICUS_ATTRIBUTION,
        "encoding": "terrarium",
        "tileSize": str(a.tile_size),
    }
    db.executemany("INSERT INTO metadata VALUES (?, ?)", meta.items())

    written = 0
    with ProcessPoolExecutor(a.workers, initializer=_init, initargs=(a.dem,)) as pool:
        for z, x, y, data in pool.map(render, jobs, chunksize=8):
            if data is None:
                continue
            tms_y = (2 ** z - 1) - y
            db.execute("INSERT INTO tiles VALUES (?, ?, ?, ?)", (z, x, tms_y, sqlite3.Binary(data)))
            written += 1
    db.commit()
    db.close()
    print(f"wrote {written} of {len(jobs)} tiles to {a.out}")


if __name__ == "__main__":
    main()
