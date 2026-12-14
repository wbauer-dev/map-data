#!/usr/bin/env python3
"""Region catalog tools (standard library only).

  catalog.py outline <in.poly> <out.geojson>
      Convert a Geofabrik .poly boundary into a GeoJSON MultiPolygon (shown in the app's region list).

  catalog.py region <region.env> <out-dir> <fragment.json>
      Describe one built region: its files with kind, size and sha256.

  catalog.py merge <data-version> <base-url> <routing-dir> <out regions.json> <fragment.json>...
      Combine region fragments into the catalog the app downloads.
"""
import hashlib
import json
import os
import shlex
import sys
from datetime import datetime, timezone

SCHEMA = 1

KINDS = {
    "-base.pmtiles": "base",
    "-outdoor.pmtiles": "outdoor",
    "-contours.pmtiles": "contours",
    "-hillshade.pmtiles": "hillshade",
}


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def file_entry(path, kind):
    return {"name": os.path.basename(path), "kind": kind, "size": os.path.getsize(path), "sha256": sha256(path)}


def read_env(path):
    env = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            parts = shlex.split(value)
            env[key] = parts[0] if len(parts) == 1 else " ".join(parts)
    return env


def outline(poly_path, out_path):
    """Geofabrik .poly: name line, then rings (name line, 'lon lat' lines, END), final END. '!' marks a hole."""
    with open(poly_path, encoding="utf-8") as f:
        lines = [l.strip() for l in f if l.strip()]
    polygons, i = [], 1
    while i < len(lines) and lines[i] != "END":
        hole = lines[i].startswith("!")
        i += 1
        ring = []
        while lines[i] != "END":
            lon, lat = (float(v) for v in lines[i].split()[:2])
            ring.append([round(lon, 5), round(lat, 5)])
            i += 1
        i += 1
        if ring and ring[0] != ring[-1]:
            ring.append(ring[0])
        if hole and polygons:
            polygons[-1].append(ring)
        else:
            polygons.append([ring])
    geojson = {"type": "Feature", "properties": {}, "geometry": {"type": "MultiPolygon", "coordinates": polygons}}
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(geojson, f, separators=(",", ":"))


def region(env_path, out_dir, fragment_path):
    env = read_env(env_path)
    rid = env["REGION_ID"]
    files = []
    for suffix, kind in KINDS.items():
        p = os.path.join(out_dir, rid + suffix)
        if not os.path.exists(p):
            sys.exit(f"missing {p}")
        files.append(file_entry(p, kind))
    for tile in env["RD5_TILES"].split():
        files.append(file_entry(os.path.join(out_dir, "routing", tile + ".rd5"), "routing"))
    w, s, e, n = (float(v) for v in env["BBOX"].split(","))
    fragment = {
        "id": rid,
        "name": env["REGION_NAME"],
        "bbox": [w, s, e, n],
        "outline": file_entry(os.path.join(out_dir, rid + ".geojson"), "outline"),
        "files": files,
        "downloadSize": sum(f["size"] for f in files),
    }
    with open(fragment_path, "w", encoding="utf-8") as f:
        json.dump(fragment, f, indent=2, ensure_ascii=False)


def merge(data_version, base_url, routing_dir, out_path, fragments):
    regions = []
    for p in fragments:
        with open(p, encoding="utf-8") as f:
            regions.append(json.load(f))
    regions.sort(key=lambda r: r["name"])
    catalog = {
        "schema": SCHEMA,
        "dataVersion": data_version,
        "generated": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "baseUrl": base_url.rstrip("/") + "/",
        # BRouter's lookups.dat must match the rd5 tiles of this release.
        "routing": {"lookups": file_entry(os.path.join(routing_dir, "lookups.dat"), "lookups")},
        "regions": regions,
    }
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(catalog, f, indent=2, ensure_ascii=False)


def main(argv):
    if len(argv) >= 3 and argv[1] == "outline":
        outline(argv[2], argv[3])
    elif len(argv) == 5 and argv[1] == "region":
        region(argv[2], argv[3], argv[4])
    elif len(argv) >= 7 and argv[1] == "merge":
        merge(argv[2], argv[3], argv[4], argv[5], argv[6:])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv)
