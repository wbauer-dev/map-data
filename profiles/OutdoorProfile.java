import com.onthegomap.planetiler.FeatureCollector;
import com.onthegomap.planetiler.FeatureMerge;
import com.onthegomap.planetiler.Planetiler;
import com.onthegomap.planetiler.Profile;
import com.onthegomap.planetiler.VectorTile;
import com.onthegomap.planetiler.config.Arguments;
import com.onthegomap.planetiler.geo.GeometryException;
import com.onthegomap.planetiler.reader.SourceFeature;
import com.onthegomap.planetiler.reader.osm.OsmElement;
import com.onthegomap.planetiler.reader.osm.OsmRelationInfo;
import com.onthegomap.planetiler.util.Parse;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;

/**
 * Outdoor overlay for the bike/hike map, rendered on top of the OpenMapTiles base map.
 *
 * <p>Layers:
 * <ul>
 * <li>{@code routes}: ways that are members of bicycle, mtb, hiking or foot route relations</li>
 * <li>{@code trails}: paths and tracks with difficulty and surface attributes</li>
 * <li>{@code outdoor_poi}: points of interest for cyclists and hikers</li>
 * </ul>
 *
 * <p>Build: {@code javac -cp planetiler.jar -d build OutdoorProfile.java}
 * <br>Run: {@code java -cp planetiler.jar:build OutdoorProfile --osm_path=in.osm.pbf --output=outdoor.pmtiles}
 */
public class OutdoorProfile implements Profile {

  // ---- routes ---------------------------------------------------------------------------------

  private record RouteRelation(
    @Override long id, String route, String network, String ref, String name, String colour
  ) implements OsmRelationInfo {}

  @Override
  public List<OsmRelationInfo> preprocessOsmRelation(OsmElement.Relation relation) {
    if (relation.hasTag("type", "route") && relation.hasTag("route", "bicycle", "mtb", "hiking", "foot")) {
      String route = relation.getString("route");
      if ("foot".equals(route)) {
        route = "hiking";
      }
      return List.of(new RouteRelation(
        relation.id(),
        route,
        networkLevel(relation.getString("network", "")),
        relation.getString("ref"),
        relation.getString("name"),
        relation.getString("colour")
      ));
    }
    return null;
  }

  private static String networkLevel(String network) {
    return switch (network) {
      case "icn", "iwn" -> "international";
      case "ncn", "nwn" -> "national";
      case "rcn", "rwn" -> "regional";
      case "lcn", "lwn" -> "local";
      default -> "other";
    };
  }

  private static int routeMinZoom(String level) {
    return switch (level) {
      case "international", "national" -> 6;
      case "regional" -> 9;
      default -> 11;
    };
  }

  // ---- trails ---------------------------------------------------------------------------------

  private static final Map<String, Integer> TRAIL_MIN_ZOOM = Map.of(
    "track", 11,
    "cycleway", 11,
    "path", 12,
    "footway", 13,
    "bridleway", 12,
    "steps", 13
  );

  // ---- POIs -----------------------------------------------------------------------------------

  /** key=value -> min zoom. Order matters: first match wins. */
  private static final List<Poi> POIS = List.of(
    new Poi("natural", "peak", 10),
    new Poi("natural", "volcano", 10),
    new Poi("tourism", "alpine_hut", 11),
    new Poi("tourism", "wilderness_hut", 12),
    new Poi("natural", "saddle", 12),
    new Poi("tourism", "viewpoint", 13),
    new Poi("amenity", "shelter", 13),
    new Poi("amenity", "drinking_water", 13),
    new Poi("natural", "spring", 13),
    new Poi("amenity", "bicycle_repair_station", 13),
    new Poi("amenity", "compressed_air", 14),
    new Poi("shop", "bicycle", 13),
    new Poi("tourism", "camp_site", 12),
    new Poi("leisure", "picnic_table", 14),
    new Poi("tourism", "picnic_site", 14),
    new Poi("amenity", "toilets", 14),
    new Poi("amenity", "bench", 15)
  );

  private record Poi(String key, String value, int minZoom) {}

  // ---- feature processing ---------------------------------------------------------------------

  @Override
  public void processFeature(SourceFeature sf, FeatureCollector features) {
    if (sf.canBeLine() && sf.hasTag("highway")) {
      for (var member : sf.relationInfo(RouteRelation.class, true)) {
        RouteRelation r = member.relation();
        features.line("routes")
          .setAttr("route", r.route())
          .setAttr("network", r.network())
          .setAttr("ref", r.ref())
          .setAttr("name", r.name())
          .setAttr("colour", r.colour())
          .setZoomRange(routeMinZoom(r.network()), 14)
          .setMinPixelSize(0);
      }

      Integer trailZoom = TRAIL_MIN_ZOOM.get(sf.getString("highway"));
      if (trailZoom != null) {
        features.line("trails")
          .setAttr("highway", sf.getString("highway"))
          .setAttr("sac_scale", sf.getString("sac_scale"))
          .setAttr("mtb_scale", sf.getString("mtb:scale"))
          .setAttr("trail_visibility", sf.getString("trail_visibility"))
          .setAttr("surface", sf.getString("surface"))
          .setAttr("tracktype", sf.getString("tracktype"))
          .setAttr("smoothness", sf.getString("smoothness"))
          .setAttr("bicycle", sf.getString("bicycle"))
          .setAttr("foot", sf.getString("foot"))
          .setZoomRange(trailZoom, 14)
          .setMinPixelSize(0);
      }
    }

    // Bus and tram shelters are amenity=shelter too; they only clutter towns.
    boolean transitShelter = sf.hasTag("amenity", "shelter") && sf.hasTag("shelter_type", "public_transport");
    for (Poi poi : POIS) {
      if (!transitShelter && sf.hasTag(poi.key(), poi.value())) {
        var builder = sf.isPoint() ? features.point("outdoor_poi")
          : sf.canBePolygon() ? features.pointOnSurface("outdoor_poi") : null;
        if (builder != null) {
          Double ele = Parse.parseDoubleOrNull(sf.getString("ele"));
          builder
            .setAttr("class", poi.value())
            .setAttr("name", sf.getString("name"))
            .setAttr("ele", ele == null ? null : (int) Math.round(ele))
            .setZoomRange(Math.min(poi.minZoom(), 14), 14)
            .setSortKey(ele == null ? 0 : -(int) Math.round(ele));
        }
        break;
      }
    }
  }

  @Override
  public List<VectorTile.Feature> postProcessLayerFeatures(String layer, int zoom, List<VectorTile.Feature> items)
    throws GeometryException {
    if ("routes".equals(layer) || "trails".equals(layer)) {
      return FeatureMerge.mergeLineStrings(items, 0.5, 0.1, 4);
    }
    return items;
  }

  @Override
  public String name() {
    return "Outdoor overlay";
  }

  @Override
  public String description() {
    return "Cycling and hiking routes, trails and outdoor POIs";
  }

  @Override
  public boolean isOverlay() {
    return true;
  }

  @Override
  public String attribution() {
    return "<a href=\"https://www.openstreetmap.org/copyright\" target=\"_blank\">&copy; OpenStreetMap contributors</a>";
  }

  public static void main(String[] args) throws Exception {
    Planetiler.create(Arguments.fromArgsOrConfigFile(args))
      .setProfile(new OutdoorProfile())
      .addOsmSource("osm", Path.of("data", "input.osm.pbf"))
      .overwriteOutput(Path.of("data", "outdoor.pmtiles"))
      .run();
  }
}
