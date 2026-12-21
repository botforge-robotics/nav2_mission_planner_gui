import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:geometry_msgs/msg.dart' as geometry_msgs;
import 'package:http/http.dart' as http;
import 'package:nav_msgs/msg.dart' as nav_msgs;
import 'package:nav_msgs/srv.dart' as nav_msgs_srv;
import 'package:ros2_api/ros2_api.dart';
import 'package:sensor_msgs/msg.dart' as sensor_msgs;
import 'package:tf2_msgs/msg.dart' as tf2_msgs;

import '../../models/map_zone.dart';
import '../../models/fleet_models.dart';
import '../../providers/fleet_provider.dart';
import 'package:provider/provider.dart';
import '../../models/road_network.dart';
import '../../services/active_map_controller.dart';
import '../../services/map_layers_controller.dart';
import '../../theme/app_theme.dart';
import '../design/fade_in.dart';
import '../design/skeleton.dart';
import 'goal_pose_validator.dart';

/// Converts a map-frame world point to the base map's own pixel space —
/// the coordinate system every overlay in this file (robot, dock, saved
/// locations, costmaps, path) is drawn in, regardless of the overlay's own
/// resolution/origin (costmaps in particular are a different footprint than
/// the base map). Assumes an unrotated origin — true for every map this app
/// will ever see in practice.
Offset worldToPixel(nav_msgs.OccupancyGrid baseGrid, double x, double y) {
  final resolution = baseGrid.info.resolution;
  final originX = baseGrid.info.origin.position.x;
  final originY = baseGrid.info.origin.position.y;
  final colFromLeft = (x - originX) / resolution;
  final rowFromBottom = (y - originY) / resolution;
  return Offset(colFromLeft, baseGrid.info.height - rowFromBottom);
}

Offset _worldToPixel(nav_msgs.OccupancyGrid baseGrid, double x, double y) =>
    worldToPixel(baseGrid, x, y);

Offset pixelToWorld(nav_msgs.OccupancyGrid baseGrid, Offset px) {
  final resolution = baseGrid.info.resolution;
  final originX = baseGrid.info.origin.position.x;
  final originY = baseGrid.info.origin.position.y;
  final x = originX + px.dx * resolution;
  final y = originY + (baseGrid.info.height - px.dy) * resolution;
  return Offset(x, y);
}

Offset _pixelToWorld(nav_msgs.OccupancyGrid baseGrid, Offset px) =>
    pixelToWorld(baseGrid, px);

double _yawOf(geometry_msgs.Quaternion q) =>
    atan2(2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.y * q.y + q.z * q.z));

geometry_msgs.Quaternion _quaternionFromYaw(double yaw) {
  final half = yaw / 2;
  return geometry_msgs.Quaternion()
    ..x = 0
    ..y = 0
    ..z = sin(half)
    ..w = cos(half);
}

/// A rigid 2D transform (rotation + translation, no scale) — used here for
/// the live `map` -> `odom` transform (see [OccupancyGridView]'s class doc
/// on why the local costmap specifically needs it).
typedef _RigidTransform2D = ({double x, double y, double theta});

/// The marker's dot+cone size, before [OccupancyGridView]'s zoom
/// counter-scale — [_drawRobotMarker]'s own default, so the live robot and
/// the draft marker shown while picking a pose/location are guaranteed the
/// same size instead of two numbers that happen to match today. Also used
/// by the picking State to anchor the heading handle to the draft marker's
/// own cone tip (see [_OccupancyGridViewState]'s posePicking branch), so
/// that stays in lock-step with whatever size is drawn too.
///
/// Previously the draft marker used its own, smaller pair (7/20 vs the live
/// marker's 9/26) — on a screen that opens straight into picking mode with
/// no prior zoom (Add Position, and Map View's own pose-picking before the
/// operator has zoomed at all), the counter-scale hasn't shrunk anything
/// yet, so the marker draws at this raw size directly — and 9/26 read as
/// oversized against the map at that point. Unified on the smaller pair.
const _draftDotRadius = 7.0;
const _draftConeRadius = 20.0;

/// Live occupancy-grid renderer, shared by the Dashboard's small preview and
/// the full Map View screen — same rendering, different size/interactivity.
///
/// `/map` can be millions of cells; per-cell Canvas draws would be far too
/// slow, so the grid is converted once into an RGBA pixel buffer and decoded
/// into a single `ui.Image` (via decodeImageFromPixels) that's then just
/// drawn as one image per frame — cost independent of grid size. Rebuilt
/// only when `/map` actually republishes (TRANSIENT_LOCAL — it doesn't
/// republish on a timer), not every frame. The two costmaps use the exact
/// same pixel-buffer technique, just with a translucent color ramp instead
/// of grayscale, and are positioned via [_worldToPixel] rather than assumed
/// to share the base map's footprint — the local costmap in particular is a
/// small window around the robot, not the whole map.
///
/// The two costmaps also don't share a *frame*: the global costmap is
/// published in `map`, same as the base grid, but Nav2's local costmap is
/// deliberately published in `odom` (standard practice — it keeps local
/// planning smooth across AMCL's discrete pose corrections instead of
/// jumping with them). Nav2's rolling-window costmap never rotates its own
/// cells, so the local costmap's `info.origin` carries no rotation of its
/// own — but `odom` and `map` themselves can differ by a rotation (AMCL
/// corrects heading drift, not just position), which was previously just
/// dropped: the local costmap was drawn as if `odom` and `map` were always
/// identical, which is only ever exactly true the instant they happen to
/// agree. Subscribing to `/tf` and tracking the live `map`->`odom` edge
/// (see `_onTf`/`_mapOdomTransform`) fixes this — see `_drawCostmapLayer`.
///
/// Draws several other real, live overlays when asked: the robot's own pose
/// (`/amcl_pose`), its saved dock pose (`/dock_pose`, TRANSIENT_LOCAL — same
/// ROS-native subscription pattern as `/map`, not routed through the SDK),
/// the planner's current path (`/plan`), both costmaps
/// (`/global_costmap/costmap`, `/local_costmap/costmap` — both plain
/// `nav_msgs/OccupancyGrid`, same type as `/map` itself), and saved
/// locations (passed in by the caller, since those are genuinely
/// SDK-exclusive data with no ROS-native equivalent — see
/// navpromini-sdk-is-optional-not-gateway in project memory). All of the
/// non-essential ones are gated by [showOverlays] plus their own individual
/// `show*` flag, so a "Layers" panel can hide/show each independently
/// without tearing down subscriptions.
///
/// [posePicking] keeps the normal pan/zoom InteractiveViewer live — a
/// picker that can't be zoomed or panned to line a pin up precisely isn't
/// usable on anything but a small map. What it can't do is reuse
/// InteractiveViewer's own single tap+drag gesture for placing a pose:
/// nesting a second pan recognizer inside InteractiveViewer risks a
/// gesture-arena conflict (Flutter still runs InteractiveViewer's own
/// recognizer even with panEnabled/scaleEnabled false — its own doc
/// comment says so). So picking is split into two gestures instead of one:
/// a plain tap places the draft position (coexists with InteractiveViewer
/// the same way the non-picking branch's location/dock tap already does —
/// see [_handleMapTap]), then a small dedicated heading handle appears at
/// that position; dragging *it* sets the heading. The handle is a
/// `HitTestBehavior.opaque` hit target positioned as a *sibling* of
/// InteractiveViewer (via `CompositedTransformTarget`/`Follower` — see
/// [_handleLink] — tracking the marker through Center + InteractiveViewer's
/// transform, without itself being nested inside either), which blocks
/// hit-testing to whatever's behind it within its own small bounds — so a
/// drag starting on the handle never reaches InteractiveViewer's pan
/// recognizer at all, and there's no arena race to resolve. A widget
/// nested *inside* InteractiveViewer's own transformed child wouldn't get
/// that protection — ancestor gesture recognizers still see every pointer
/// that lands within their bounds regardless of what a descendant claims,
/// hit-test opacity only prunes *siblings* — which is why the handle lives
/// outside it despite needing to visually track something inside it.
/// Everywhere else on the map, hits fall through to InteractiveViewer
/// exactly as normal.
///
/// When not [interactive] (the Dashboard's live preview, Maps List's
/// thumbnail), the zoom level always fits the map's width to the
/// container — a small "here's the floor, and there's the robot" thumbnail,
/// not a variable zoom — but the vertical pan follows the robot (clamped to
/// the map's own bounds) so a tall map doesn't just show its top edge with
/// the robot cropped out of frame. When [interactive] (the full Map View /
/// Create Map's live view), the
/// robot marker counter-scales against the InteractiveViewer's current zoom
/// so it stays a constant, legible on-screen size instead of growing right
/// along with the map as the operator zooms in.
class OccupancyGridView extends StatefulWidget {
  const OccupancyGridView({
    super.key,
    this.ros2,
    this.interactive = false,
    this.showRobot = true,
    this.showDock = false,
    this.showPath = false,
    this.showGlobalCostmap = false,
    this.showLocalCostmap = false,
    this.locations = const [],
    this.showWaypointRoute = false,
    this.showOverlays = true,
    this.transformationController,
    this.posePicking = false,
    this.onDraftPose,
    this.onLocationTap,
    this.onDockTap,
    this.showLocalizationBadge = true,
    this.isMapping = false,
    this.dockPoseOverride,
    this.standoffPoseOverride,
    this.fitWholeMap = false,
    this.initialPose,
    this.initialPath,
    this.showLaserScan = false,
    this.laserScanTopic = '/scan_filtered',
    this.draftPoseOverride,
    this.dockEditorMode = false,
    this.dockEditorDockPoint,
    this.dockEditorStandoffPoint,
    this.dockEditorActiveIndex = 0,
    this.onDockEditorTap,
    this.onMapLoaded,
    this.zones = const [],
    this.showZones = true,
    this.zoneEditorMode = false,
    this.selectedZoneId,
    this.activeZoneVertexIndex,
    this.onZoneTap,
    this.onZoneVertexMoved,
    this.onZoneVertexAdded,
    this.onZoneVertexSelected,
    this.onZoneVertexMoveEnd,
    this.drawingLaneMode = false,
    this.laneDraftPoints = const [],
    this.laneDraftWidth = 1.2,
    this.mouseHoverWorld,
    this.onMapHoverWorld,
    this.onMapClickWorld,
    this.onMapSecondaryClickWorld,
    this.onFinishLane,
    this.fleetRobots,
    this.fleetRobotTrails = const {},
    this.activeFleetRobotNames = const {},
    this.selectedFleetRobotId,
    this.fleetDoors = const [],
    this.fleetLifts = const [],
    this.deviceStatuses = const {},
    this.currentLevelName,
    this.onFleetRobotTap,
    this.roadNetwork,
    this.showRoadNetwork = true,
    this.roadNetworkEditorMode = false,
    this.isPlacingRoadNode = false,
    this.selectedRoadNodeId,
    this.selectedRoadEdgeId,
    this.onRoadNodeTap,
    this.onRoadEdgeTap,
    this.onRoadNodeMoved,
    this.onRoadNodeMoveEnd,
    this.onMapLongPressWorld,
    this.onGridChanged,
    this.onGlobalCostmapChanged,
    this.draftMarkerColor,
    this.overrideGrid,
    this.mapName,
    this.robotRadius = GoalPoseValidator.robotRadiusMeters,
    this.newsCompassAlignment = Alignment.bottomRight,
    this.newsCompassMargin = const EdgeInsets.all(10),
    this.slamAnchorYawRad,
    this.northYawRad,
    this.showLabels,
  });

  /// The active map name to display, or null to track [ActiveMapController.instance.activeMap].
  final String? mapName;

  /// Physical circular footprint radius of the robot in meters (default 0.15m = 30cm diameter).
  final double robotRadius;
  final Alignment newsCompassAlignment;
  final EdgeInsets newsCompassMargin;

  /// Initial compass ENU yaw captured when SLAM mapping started, used to keep
  /// live SLAM view North-up (matching the post-save compass-aligned map).
  final double? slamAnchorYawRad;

  /// Direction of True North in the map frame (ENU radians, default `pi/2` = straight up).
  final double? northYawRad;

  static final Set<_OccupancyGridViewState> _activeInstances = {};

  /// Clears the static grid cache across all OccupancyGridView widgets.
  /// If [newMapName] is provided, sets [_cachedMapName] to expect that map.
  static void clearMapCache({String? newMapName}) {
    _OccupancyGridViewState._cachedGrid = null;
    _OccupancyGridViewState._cachedImage = null;
    _OccupancyGridViewState._cachedMapName = newMapName;
    for (final state in List<_OccupancyGridViewState>.from(_activeInstances)) {
      state.clearAndReload(targetMapName: newMapName);
    }
  }

  /// Instructs all active OccupancyGridView widgets to re-fetch the active map.
  static void reloadActiveMap({String? targetMapName}) {
    for (final state in List<_OccupancyGridViewState>.from(_activeInstances)) {
      state.reloadMap(force: true, targetMapName: targetMapName);
    }
  }


  final Ros2? ros2;
  final bool interactive;
  final bool showRobot;

  /// Thumbnail mode ([interactive] false) only. Default behaviour fits the
  /// map's width and, if it's still taller than the container, crops and
  /// pans vertically to keep the robot centred (the Dashboard mini-map:
  /// "where is the robot right now"). Set true to fit the WHOLE map inside
  /// the container instead — never crops, letterboxes on whichever axis has
  /// slack — for previews where every pin/waypoint needs to stay visible
  /// regardless of where the robot happens to be (a mission's route).
  final bool fitWholeMap;

  /// Subscribe to and draw the robot's saved dock pose.
  final bool showDock;

  /// Subscribe to and draw the planner's current path (`/plan`).
  final bool showPath;

  /// Subscribe to and draw `/global_costmap/costmap`.
  final bool showGlobalCostmap;

  /// Subscribe to and draw `/local_costmap/costmap`.
  final bool showLocalCostmap;

  /// Saved locations to draw as pins — each a map with `name`, `x`, `y`
  /// (the same shape SdkApiService.listWaypoints() returns).
  final List<Map<String, dynamic>> locations;

  /// Also connect [locations] with the dashed "visited in this order" line
  /// (see [_OccupancyGridPainter._drawWaypointRoute]). Off by default:
  /// [locations] is used both for a mission's own ordered route (where the
  /// dashes are meaningful — ask mission_detail_screen's route card, the
  /// one caller that sets this true) and for the general "Saved Locations"
  /// map layer (teleop/map screens), whose storage order is arbitrary and
  /// was previously getting the same dashed connector by accident — every
  /// pin joined to every other regardless of any mission, including after
  /// a plain single-pose goal that never involved a mission at all.
  final bool showWaypointRoute;

  /// Whether the optional overlays are currently visible — a "Layers" panel
  /// flips this rather than re-subscribing. Each overlay still needs its
  /// own `show*` flag true to be subscribed to at all.
  final bool showOverlays;

  /// Lets a parent screen drive zoom (+/- buttons) on the InteractiveViewer.
  /// Only meaningful when [interactive] is true and [posePicking] is false.
  final TransformationController? transformationController;

  /// When true, tap+drag on the map picks a position+heading instead of
  /// panning/zooming — see the class doc for why this swaps the whole
  /// interaction mode rather than layering on top of InteractiveViewer.
  final bool posePicking;

  /// Called once when a position is tapped (heading defaults to 0), and
  /// again on every update while the heading handle is being dragged, with
  /// the map-frame pose implied so far. Never called with a stale value —
  /// the parent always has the latest draft to submit when the operator
  /// confirms.
  final void Function(double x, double y, double theta)? onDraftPose;

  /// Called with a saved location's own map (same shape as [locations]'
  /// entries) when the operator taps within a small radius of its pin —
  /// only meaningful when [interactive] and not [posePicking]. Lets a
  /// parent screen (Map View) offer "go here" straight from the map,
  /// matching the same tap-a-location-to-navigate affordance Teleop's own
  /// quick-nav list already has.
  final void Function(Map<String, dynamic> location)? onLocationTap;

  /// Called when the operator taps within a small radius of the dock pin —
  /// only meaningful when [showDock], [interactive], and not [posePicking].
  /// Lets a parent screen (Map View) offer "go to dock" / "Dock" / "Undock"
  /// straight from the map.
  final VoidCallback? onDockTap;

  /// Called when an occupancy grid map is successfully received and decoded
  /// (either from `/map` topic or `/map_server/map` service call).
  final void Function(nav_msgs.OccupancyGrid grid)? onMapLoaded;

  /// Whether the small built-in "Not localized" badge shows itself when
  /// [showRobot] is on but there's no pose yet. Screens that show their own
  /// bigger, actionable not-localized banner (with a dock-confirm flow) set
  /// this false so the two don't stack.
  final bool showLocalizationBadge;

  /// Whether this view is rendering a SLAM mapping session.
  /// Suppresses AMCL-specific localization badges and prefers SLAM/odom poses.
  final bool isMapping;

  /// A fallback dock position, used to draw the dock pin when [showDock] is
  /// on but the live `/dock_pose` ROS topic hasn't delivered anything (it's
  /// only republished when the dockwatch node freshly (re)detects the dock,
  /// not latched-forever the way `/map` is — a robot that hasn't docked or
  /// undocked recently in this run can have a perfectly real, known dock
  /// pose with nothing currently on the topic for a new subscriber to
  /// catch). Callers that already have SdkApiService fetch this via
  /// `fetchDockPose` and pass it in, the same "genuinely SDK-exclusive data,
  /// passed in by the caller" treatment [locations] already gets. Ignored
  /// once the topic itself delivers a message — that's always fresher.
  final ({double x, double y, double theta})? dockPoseOverride;
  final ({double x, double y, double theta})? standoffPoseOverride;
  final geometry_msgs.PoseWithCovarianceStamped? initialPose;
  final nav_msgs.Path? initialPath;
  final bool showLaserScan;
  final String laserScanTopic;
  final ({double x, double y, double theta})? draftPoseOverride;
  final bool dockEditorMode;
  final ({double x, double y})? dockEditorDockPoint;
  final ({double x, double y})? dockEditorStandoffPoint;
  final int dockEditorActiveIndex;
  final void Function(double x, double y)? onDockEditorTap;
  final List<MapZone> zones;
  final bool showZones;
  final bool zoneEditorMode;
  final String? selectedZoneId;
  final int? activeZoneVertexIndex;
  final void Function(MapZone zone)? onZoneTap;
  final void Function(int vertexIndex, double x, double y)? onZoneVertexMoved;
  final void Function(int insertAfterIndex, double x, double y)? onZoneVertexAdded;
  final void Function(int vertexIndex)? onZoneVertexSelected;
  final VoidCallback? onZoneVertexMoveEnd;
  final bool drawingLaneMode;
  final List<Offset> laneDraftPoints;
  final double laneDraftWidth;
  final Offset? mouseHoverWorld;
  final ValueChanged<Offset?>? onMapHoverWorld;
  final ValueChanged<Offset>? onMapClickWorld;
  final ValueChanged<Offset>? onMapSecondaryClickWorld;
  final VoidCallback? onFinishLane;
  final List<FleetRobotInfo>? fleetRobots;
  final Map<String, List<Offset>> fleetRobotTrails;
  final Set<String> activeFleetRobotNames;
  final String? selectedFleetRobotId;
  final List<Map<String, dynamic>> fleetDoors;
  final List<Map<String, dynamic>> fleetLifts;
  final Map<String, Map<String, dynamic>> deviceStatuses;
  final String? currentLevelName;
  final ValueChanged<FleetRobotInfo>? onFleetRobotTap;

  static nav_msgs.OccupancyGrid? get cachedGrid => _OccupancyGridViewState._cachedGrid;

  final RoadNetwork? roadNetwork;
  final bool showRoadNetwork;
  final bool roadNetworkEditorMode;
  final bool isPlacingRoadNode;
  final int? selectedRoadNodeId;
  final int? selectedRoadEdgeId;
  final void Function(RoadNode node)? onRoadNodeTap;
  final void Function(RoadEdge edge)? onRoadEdgeTap;
  final void Function(int nodeId, double x, double y)? onRoadNodeMoved;
  final VoidCallback? onRoadNodeMoveEnd;
  final void Function(Offset worldPoint)? onMapLongPressWorld;
  final void Function(nav_msgs.OccupancyGrid grid)? onGridChanged;
  final void Function(nav_msgs.OccupancyGrid costmap)? onGlobalCostmapChanged;
  final Color? draftMarkerColor;
  final bool? showLabels;
  final nav_msgs.OccupancyGrid? overrideGrid;

  @override

  State<OccupancyGridView> createState() => _OccupancyGridViewState();
}

class _OccupancyGridViewState extends State<OccupancyGridView> {
  Subscriber<nav_msgs.OccupancyGrid>? _mapSub;
  Subscriber<geometry_msgs.PoseWithCovarianceStamped>? _poseSub;
  Subscriber<geometry_msgs.PoseStamped>? _dockSub;
  Subscriber<nav_msgs.Path>? _pathSub;
  Subscriber<nav_msgs.OccupancyGrid>? _globalCostmapSub;
  Subscriber<nav_msgs.OccupancyGrid>? _localCostmapSub;
  Subscriber<tf2_msgs.TFMessage>? _tfSub;
  Subscriber<sensor_msgs.LaserScan>? _scanSub;
  sensor_msgs.LaserScan? _scan;
  Subscriber<nav_msgs.Odometry>? _odomSub;
  geometry_msgs.PoseWithCovarianceStamped? _odomPose;
  int? _draggingVertexIndex;
  int? _draggingRoadNodeId;
  double? _fetchedNorthYawRad;
  double _viewRotationRad = 0.0;
  double _gestureStartRotationRad = 0.0;

  Future<void> _loadNorthYaw() async {
    if (widget.isMapping || widget.northYawRad != null) return;
    final rawUrl = widget.ros2?.url?.toString();
    if (rawUrl == null || rawUrl.isEmpty) return;
    final host = Uri.tryParse(rawUrl)?.host;
    if (host == null || host.isEmpty) return;
    try {
      final resp = await http
          .get(Uri.parse('http://$host:8090/api/v1/maps/current/info'))
          .timeout(const Duration(seconds: 2));
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body);
        if (data is Map && data['north_yaw'] is num && mounted) {
          setState(() => _fetchedNorthYawRad = (data['north_yaw'] as num).toDouble());
        }
      }
    } catch (_) {}
  }


  /// The live `map` -> `odom` transform, tracked only while the local
  /// costmap is shown (it's the only thing here that needs it — see the
  /// class doc). Null until the first `/tf` message carrying that specific
  /// edge arrives (e.g. before AMCL has published one at all), in which
  /// case the local costmap falls back to the old odom==map assumption
  /// rather than not drawing at all.
  _RigidTransform2D? _mapOdomTransform;

  Subscriber<geometry_msgs.PoseWithCovarianceStamped>? _slamPoseSub;
  static String? _cachedMapName;
  static nav_msgs.OccupancyGrid? _cachedGrid;
  static ui.Image? _cachedImage;
  static bool? _cachedIsDark;
  bool? _lastIsDark;

  nav_msgs.OccupancyGrid? _grid;
  ui.Image? _image;
  geometry_msgs.PoseWithCovarianceStamped? _pose;
  geometry_msgs.PoseStamped? _dockPose;
  final Map<String, List<Offset>> _fleetRobotTrails = {};
  String? _lastTrailLevelId;

  void _updateFleetRobotTrails(
    List<FleetRobotInfo>? robots,
    String? levelId,
    Set<String> activeTaskRobotNames,
  ) {
    if (_lastTrailLevelId != levelId) {
      _fleetRobotTrails.clear();
      _lastTrailLevelId = levelId;
    }
    if (robots == null || robots.isEmpty) return;
    for (final r in robots) {
      if (!activeTaskRobotNames.contains(r.name) &&
          !activeTaskRobotNames.contains(r.id)) {
        _fleetRobotTrails.remove(r.id);
        continue;
      }
      if (r.x == null || r.y == null) continue;
      final pt = Offset(r.x!, r.y!);
      final trail = _fleetRobotTrails.putIfAbsent(r.id, () => <Offset>[]);
      if (trail.isEmpty) {
        trail.add(pt);
      } else {
        final d = (pt - trail.last).distance;
        if (d >= 0.08) {
          trail.add(pt);
          if (trail.length > 60) {
            trail.removeAt(0);
          }
        }
      }
    }
  }

  /// Effective pose: uses /amcl_pose when available in navigation mode,
  /// otherwise uses /odom transformed by map->odom from SLAM / EKF,
  /// ensuring the robot marker and lidar track smoothly at 50Hz.
  geometry_msgs.PoseWithCovarianceStamped? get _effectivePose {
    if (!widget.isMapping) {
      final amcl = _pose;
      if (amcl != null) return amcl;
    }
    final odom = _odomPose ?? (widget.isMapping ? null : widget.initialPose);
    if (odom == null) return widget.isMapping ? null : _pose;
    final tf = _mapOdomTransform;
    if (tf != null) {
      final ox = odom.pose.pose.position.x;
      final oy = odom.pose.pose.position.y;
      final c = cos(tf.theta), s = sin(tf.theta);
      final mapX = tf.x + c * ox - s * oy;
      final mapY = tf.y + s * ox + c * oy;
      final odomYaw = _yawOf(odom.pose.pose.orientation);
      final mapYaw = tf.theta + odomYaw;
      final transformed = geometry_msgs.PoseWithCovarianceStamped()
        ..header = odom.header
        ..pose.pose.position.x = mapX
        ..pose.pose.position.y = mapY
        ..pose.pose.position.z = odom.pose.pose.position.z
        ..pose.pose.orientation = _quaternionFromYaw(mapYaw);
      return transformed;
    }
    return odom;
  }

  /// The live topic value when it has one, else [widget.dockPoseOverride]
  /// (only its position is used — the pin doesn't draw orientation) —
  /// see the class doc on [OccupancyGridView.dockPoseOverride] for why the
  /// topic alone isn't reliable enough on its own.
  /// The resolved dock pose: uses dockPoseOverride if provided (crucial for
  /// mapping mode where the old /dock_pose topic is from a different map),
  /// otherwise live /dock_pose topic in navigation mode.
  geometry_msgs.PoseStamped? get _resolvedDockPose {
    if (widget.dockPoseOverride != null) {
      final override = widget.dockPoseOverride!;
      return geometry_msgs.PoseStamped(
        pose: geometry_msgs.Pose(
          position: geometry_msgs.Point(x: override.x, y: override.y),
          orientation: _quaternionFromYaw(override.theta),
        ),
      );
    }
    if (widget.isMapping) return null;
    return _dockPose;
  }

  bool _isPlaceholderGrid = false;

  void _initMappingPlaceholderGrid() {
    if (!widget.isMapping || _grid != null) return;
    const width = 240;
    const height = 240;
    const resolution = 0.05;
    final initialX = _odomPose?.pose.pose.position.x ??
        widget.dockPoseOverride?.x ??
        0.0;
    final initialY = _odomPose?.pose.pose.position.y ??
        widget.dockPoseOverride?.y ??
        0.0;
    final grid = nav_msgs.OccupancyGrid(
      data: List<int>.filled(width * height, -1),
    )
      ..header.frame_id = 'map'
      ..info.resolution = resolution
      ..info.width = width
      ..info.height = height
      ..info.origin.position.x = initialX - (width * resolution) / 2.0
      ..info.origin.position.y = initialY - (height * resolution) / 2.0
      ..info.origin.position.z = 0.0
      ..info.origin.orientation.w = 1.0;

    final isDark = AppThemeController.instance.isDarkMode;
    final pixels = Uint8List(width * height * 4);
    final unkR = isDark ? 20 : 200;
    final unkG = isDark ? 26 : 200;
    final unkB = isDark ? 38 : 200;
    for (var i = 0; i < width * height; i++) {
      final pi = i * 4;
      pixels[pi] = unkR;
      pixels[pi + 1] = unkG;
      pixels[pi + 2] = unkB;
      pixels[pi + 3] = 255;
    }

    _isPlaceholderGrid = true;
    ui.decodeImageFromPixels(
      pixels,
      width,
      height,
      ui.PixelFormat.rgba8888,
      (image) {
        if (mounted && (_grid == null || _isPlaceholderGrid)) {
          setState(() {
            _grid = grid;
            _image = image;
          });
        }
      },
    );
  }

  nav_msgs.Path? _path;
  bool _building = false;

  _CostmapLayer? _globalCostmap;
  _CostmapLayer? _localCostmap;
  bool _buildingGlobalCostmap = false;
  bool _buildingLocalCostmap = false;

  static final Uint8List _globalCostmapLut = _createCostmapLut(isGlobal: true);
  static final Uint8List _localCostmapLut = _createCostmapLut(isGlobal: false);

  static Uint8List _createCostmapLut({required bool isGlobal}) {
    final lut = Uint8List(256 * 4);
    for (int v = 0; v < 256; v++) {
      final offset = v * 4;
      // In Nav2:
      // 0: free space -> fully transparent
      // 1..3: near-zero inflation noise -> transparent to keep dark floors deep and clean
      // 4..98: inflation gradient
      // 99..100: inscribed and lethal obstacles
      // 254: lethal obstacle
      // 255: unknown -> transparent
      if (v <= 3 || v == 255) {
        lut[offset] = 0;
        lut[offset + 1] = 0;
        lut[offset + 2] = 0;
        lut[offset + 3] = 0;
        continue;
      }

      int r, g, b, a;
      if (isGlobal) {
        // Global Costmap (Planner & Static potential field)
        // High-contrast scientific palette: Electric Cyan -> Tech Violet -> Neon Fuchsia (lethal)
        if (v >= 99) {
          // Lethal obstacle / inscribed radius: vibrant neon fuchsia/rose
          r = 255;
          g = 0;
          b = 90;
          a = 210;
        } else {
          // Inflation decay gradient (4 to 98)
          final t = ((v - 4) / (98 - 4)).clamp(0.0, 1.0);
          if (t < 0.5) {
            // Cyan (#06B6D4: 6, 182, 212) -> Violet (#8B5CF6: 139, 92, 246)
            final segmentT = t * 2.0;
            r = (6 + (139 - 6) * segmentT).round();
            g = (182 + (92 - 182) * segmentT).round();
            b = (212 + (246 - 212) * segmentT).round();
          } else {
            // Violet (#8B5CF6) -> Magenta (#D946EF: 217, 70, 239)
            final segmentT = (t - 0.5) * 2.0;
            r = (139 + (217 - 139) * segmentT).round();
            g = (92 + (70 - 92) * segmentT).round();
            b = (246 + (239 - 246) * segmentT).round();
          }
          // Smooth progressive alpha: subtle glow at edge (30), solidifying near obstacles (160)
          a = (30 + 130 * pow(t, 1.2)).round().clamp(0, 255);
        }
      } else {
        // Local Costmap (Dynamic Obstacles from LiDAR sensor)
        // High-visibility safety palette: Amber Gold -> Safety Orange -> Radiant Laser Red (lethal)
        if (v >= 99) {
          // Dynamic Lethal Obstacle: High-intensity laser red
          r = 255;
          g = 30;
          b = 40;
          a = 225;
        } else {
          // Dynamic obstacle inflation (4 to 98)
          final t = ((v - 4) / (98 - 4)).clamp(0.0, 1.0);
          if (t < 0.5) {
            // Amber (#FBBF24: 251, 191, 36) -> Safety Orange (#F97316: 249, 115, 22)
            final segmentT = t * 2.0;
            r = (251 + (249 - 251) * segmentT).round();
            g = (191 + (115 - 191) * segmentT).round();
            b = (36 + (22 - 36) * segmentT).round();
          } else {
            // Safety Orange (#F97316) -> Vermillion (#EA580C: 234, 88, 12)
            final segmentT = (t - 0.5) * 2.0;
            r = (249 + (234 - 249) * segmentT).round();
            g = (115 + (88 - 115) * segmentT).round();
            b = (22 + (12 - 22) * segmentT).round();
          }
          // Dynamic obstacle alpha: punchy presence without washing out background
          a = (35 + 140 * pow(t, 1.2)).round().clamp(0, 255);
        }
      }

      lut[offset] = r;
      lut[offset + 1] = g;
      lut[offset + 2] = b;
      lut[offset + 3] = a;
    }
    return lut;
  }

  Offset? _draftPixel;
  double _draftYaw = 0;

  /// Marks the actual painted map image (the `CustomPaint` built by
  /// `contentFor`) so [_globalToContent] can convert a raw pointer position
  /// into content-pixel space via its real `RenderBox`, rather than
  /// re-deriving the transform from [_controller.value] by hand — that
  /// hand-rolled version ignored the `Center` this content is wrapped in
  /// (needed so a map smaller than the viewport starts centred, not pinned
  /// to the top-left), silently placing every picked position off by
  /// however far `Center` had shifted the image — confirmed live: on a map
  /// smaller than the viewport, enough to land the picked position outside
  /// the map entirely. Going through the real `RenderBox` is correct
  /// regardless of `Center`, `InteractiveViewer`'s transform, or anything
  /// else in between, since it reflects however the tree actually laid out
  /// and painted, not a re-derivation of it. Reused by both [posePicking]
  /// and the plain [interactive] branch's own [_handleMapTap].
  RenderBox? _contentRenderBox;

  /// Anchors the heading handle (see [posePicking]'s picking branch) to the
  /// draft marker's actual painted position via Flutter's compositing layer
  /// (`CompositedTransformTarget`/`Follower`) instead of computing that
  /// position by hand — the same class of bug [_contentRenderBox] fixes for
  /// taps applied to *where the handle itself ends up drawn*: get it from
  /// Flutter's own transform pipeline, don't re-derive it.
  final _handleLink = LayerLink();
  final _roadNodeLink = LayerLink();

  TransformationController? _ownedController;
  TransformationController get _controller =>
      widget.transformationController ??
      (_ownedController ??= TransformationController());

  Timer? _mapRetryTimer;

  @override
  void initState() {
    super.initState();
    OccupancyGridView._activeInstances.add(this);
    ActiveMapController.instance.addListener(_onActiveMapChanged);
    _loadNorthYaw();
    _pose = widget.initialPose;
    _path = widget.initialPath;
    final activeIsDark = AppThemeController.instance.isDarkMode;
    if (_cachedIsDark != null && _cachedIsDark != activeIsDark) {
      _cachedImage = null;
    }

    final expectedMap = widget.mapName ?? ActiveMapController.instance.activeMap;
    if (_cachedMapName != null && expectedMap != null && _cachedMapName != expectedMap) {
      // Invalidate stale cache from previous map session
      _cachedGrid = null;
      _cachedImage = null;
      _cachedMapName = expectedMap;
    }

    if (widget.overrideGrid != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.overrideGrid != null) {
          _onGrid(widget.overrideGrid!);
        }
      });
    } else if (widget.isMapping) {
      _cachedGrid = null;
      _cachedImage = null;
      _cachedMapName = null;
      _initMappingPlaceholderGrid();
    } else if (_cachedGrid != null && _cachedImage != null) {
      _grid = _cachedGrid;
      _image = _cachedImage;
      if (widget.onMapLoaded != null || widget.onGridChanged != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _grid != null) {
            widget.onMapLoaded?.call(_grid!);
            widget.onGridChanged?.call(_grid!);
          }
        });
      }
    }
    // Listened to so the robot marker can counter-scale against the current
    // zoom (see _onViewTransformChanged) — a marker drawn at a fixed size in
    // the image's own pixel space would otherwise grow right along with the
    // map under InteractiveViewer's zoom, quickly overwhelming the view at
    // high zoom instead of staying a legible, constant-size "you are here".
    _controller.addListener(_onViewTransformChanged);
    _subscribeAll();
    if (widget.overrideGrid != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.overrideGrid != null) {
          _onGrid(widget.overrideGrid!);
        }
      });
    } else if (widget.isMapping) {
      // slam_toolbox takes 2-4s to boot after entering mapping mode; if /map
      // was subscribed before slam_toolbox advertised it, re-subscribe so
      // rosbridge binds to the new publisher without reopening the GUI.
      _mapRetryTimer?.cancel();
      int tries = 0;
      _mapRetryTimer = Timer.periodic(const Duration(seconds: 2), (t) {
        if (!mounted || !widget.isMapping || (_grid != null && !_isPlaceholderGrid)) {
          t.cancel();
          return;
        }
        tries++;
        _resubscribeMap();
        if (tries >= 6) t.cancel();
      });
    }
  }

  void _onActiveMapChanged() {
    if (!mounted || widget.isMapping) return;
    final current = widget.mapName ?? ActiveMapController.instance.activeMap;
    if (current != null && current != _cachedMapName) {
      clearAndReload(targetMapName: current);
    }
  }

  /// Wipes active and cached map pixels and triggers fresh map re-fetch.
  void clearAndReload({String? targetMapName}) {
    if (!mounted || widget.isMapping) return;
    setState(() {
      _grid = null;
      _image = null;
      _path = null;
      _globalCostmap = null;
      _localCostmap = null;
    });
    _resubscribeMap();
    _loadNorthYaw();
    reloadMap(force: true, targetMapName: targetMapName);
  }

  /// Re-fetches the occupancy grid map from both ROS2 service and SDK HTTP fallback.
  void reloadMap({bool force = false, String? targetMapName}) {
    if (!mounted || widget.isMapping) return;
    _fetchMapViaService(force: force);
    _fetchMapViaHttp(force: force, targetMapName: targetMapName);

    _mapRetryTimer?.cancel();
    int retryCount = 0;
    _mapRetryTimer = Timer.periodic(const Duration(milliseconds: 900), (timer) {
      if (!mounted || (_grid != null && !_isPlaceholderGrid && !force)) {
        timer.cancel();
        return;
      }
      retryCount++;
      _fetchMapViaService(force: force);
      _fetchMapViaHttp(force: force, targetMapName: targetMapName);
      if (retryCount >= 6) {
        timer.cancel();
      }
    });
  }

  void _resubscribeMap() {
    _mapSub?.unsubscribe();
    _mapSub = null;
    _subscribeMap();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    if (_lastIsDark != null && _lastIsDark != isDark) {
      _lastIsDark = isDark;
      if (_cachedIsDark != isDark) {
        _cachedImage = null;
      }
      final currentGrid = _grid;
      if (currentGrid != null && !_building) {
        _onGrid(currentGrid);
      }
    } else {
      _lastIsDark = isDark;
    }
  }

  void _subscribeMap() {
    final ros2 = widget.ros2;
    if (ros2 == null) return;
    _mapSub = Subscriber<nav_msgs.OccupancyGrid>(
      name: '/map',
      type: nav_msgs.OccupancyGrid().fullType,
      ros2: ros2,
      prototype: nav_msgs.OccupancyGrid(),
      // map_server/slam_toolbox latch /map as TRANSIENT_LOCAL — without this
      // a subscriber that (re)joins after the one-time publish never gets it.
      qos: const {'durability': 'transient_local'},
      callback: _onGrid,
    );

    // Actively query the Nav2 map service and SDK HTTP API fallback immediately.
    // This solves the common rosbridge issue where late-connecting WebSocket
    // clients do not receive latched transient_local DDS topics after cold restart.
    _fetchMapViaService();
    _fetchMapViaHttp();

    // Secondary safety retry in case rosbridge/network was still establishing connection
    Future.delayed(const Duration(milliseconds: 1400), () {
      if (mounted && (_grid == null || _isPlaceholderGrid)) {
        _fetchMapViaService();
        _fetchMapViaHttp();
      }
    });
  }

  Future<void> _fetchMapViaHttp({bool force = false, String? targetMapName}) async {
    if (widget.isMapping) return; // In live mapping, ROS2 /map topic is the source of truth; avoid stale HTTP map cache
    if (!force && _grid != null && !_isPlaceholderGrid) return;
    try {
      final ros2Url = widget.ros2?.url?.toString();
      if (ros2Url == null || ros2Url.isEmpty) return;
      final uri = Uri.tryParse(ros2Url);
      final host = uri?.host;
      if (host == null || host.isEmpty) return;

      final httpUri = Uri.parse('http://$host:8090/api/v1/maps/current/info?include_data=1');
      final resp = await http.get(httpUri).timeout(const Duration(seconds: 4));
      if (resp.statusCode != 200 || !mounted) return;
      if (!force && _grid != null && !_isPlaceholderGrid) return;

      final dynamic data = jsonDecode(resp.body);
      if (data is! Map || data['loaded'] != true) return;
      final currentLoaded = data['current'] as String?;
      if (targetMapName != null && currentLoaded != null && currentLoaded != targetMapName) {
        // Robot is still in the middle of activating the target map; wait for subsequent retry
        return;
      }
      final width = (data['width'] as num?)?.toInt() ?? 0;
      final height = (data['height'] as num?)?.toInt() ?? 0;
      final resolution = (data['resolution'] as num?)?.toDouble() ?? 0.05;
      final originMap = data['origin'] as Map?;
      final originX = (originMap?['x'] as num?)?.toDouble() ?? 0.0;
      final originY = (originMap?['y'] as num?)?.toDouble() ?? 0.0;
      final gridDataRaw = data['data'];
      if (width <= 0 || height <= 0 || gridDataRaw is! List || gridDataRaw.isEmpty) return;

      final gridData = <int>[];
      for (final e in gridDataRaw) {
        if (e is int) {
          gridData.add(e);
        } else if (e is num) {
          gridData.add(e.toInt());
        }
      }

      final grid = nav_msgs.OccupancyGrid(
        info: nav_msgs.MapMetaData(
          width: width,
          height: height,
          resolution: resolution,
          origin: geometry_msgs.Pose(
            position: geometry_msgs.Point(x: originX, y: originY, z: 0.0),
          ),
        ),
        data: gridData,
      );

      _cachedMapName = currentLoaded ?? targetMapName ?? _cachedMapName;
      if (mounted) {
        await _onGrid(grid);
      }
    } catch (e) {
      debugPrint('HTTP map fetch skipped/failed: $e');
    }
  }

  Future<void> _fetchMapViaService({bool force = false}) async {
    final ros2 = widget.ros2;
    if (ros2 == null) return;
    if (!force && _grid != null && !_isPlaceholderGrid) return;
    try {
      // 1. First query standard Nav2 map server service /map_server/map
      var client = ServiceClient<nav_msgs_srv.GetMap, nav_msgs_srv.GetMapRequest,
          nav_msgs_srv.GetMapResponse>(
        ros2: ros2,
        name: '/map_server/map',
        type: nav_msgs_srv.GetMap().fullType,
        serviceType: nav_msgs_srv.GetMap(),
        timeout: 5,
      );
      nav_msgs_srv.GetMapResponse? resp;
      try {
        resp = await client.call(nav_msgs_srv.GetMapRequest());
      } catch (_) {
        // Fallback to /map service if /map_server/map was unavailable
        client.dispose();
        client = ServiceClient<nav_msgs_srv.GetMap, nav_msgs_srv.GetMapRequest,
            nav_msgs_srv.GetMapResponse>(
          ros2: ros2,
          name: '/map',
          type: nav_msgs_srv.GetMap().fullType,
          serviceType: nav_msgs_srv.GetMap(),
          timeout: 5,
        );
        try {
          resp = await client.call(nav_msgs_srv.GetMapRequest());
        } catch (_) {}
      } finally {
        client.dispose();
      }

      if (resp != null && mounted) {
        if (!force && _grid != null && !_isPlaceholderGrid) return;
        if (resp.map.info.width > 0 &&
            resp.map.info.height > 0 &&
            resp.map.data.isNotEmpty) {
          await _onGrid(resp.map);
        }
      }
    } catch (e) {
      debugPrint('GetMap service call skipped/failed: $e');
    }
  }

  void _subscribeAll() {
    _subscribeMap();
    if (widget.showRobot) _subscribeRobot();
    if (widget.showDock) _subscribeDock();
    if (widget.showPath) _subscribePath();
    if (widget.showGlobalCostmap) _subscribeGlobalCostmap();
    if (widget.showLocalCostmap) _subscribeLocalCostmap();
    if (widget.showLaserScan) _subscribeScan();
    _subscribeTf();
  }

  void _unsubscribeAll() {
    _building = false;
    _buildingGlobalCostmap = false;
    _buildingLocalCostmap = false;
    _mapSub?.unsubscribe();
    _mapSub = null;
    _poseSub?.unsubscribe();
    _poseSub = null;
    _slamPoseSub?.unsubscribe();
    _slamPoseSub = null;
    _odomSub?.unsubscribe();
    _odomSub = null;
    _odomPose = null;
    _dockSub?.unsubscribe();
    _dockSub = null;
    _pathSub?.unsubscribe();
    _pathSub = null;
    _globalCostmapSub?.unsubscribe();
    _globalCostmapSub = null;
    _localCostmapSub?.unsubscribe();
    _localCostmapSub = null;
    _scanSub?.unsubscribe();
    _scanSub = null;
    _scan = null;
    _tfSub?.unsubscribe();
    _tfSub = null;
    _mapOdomTransform = null;
  }

  // Each show* flag can flip after this widget is already mounted — a
  // Layers panel toggling a checkbox rebuilds the same State object rather
  // than remounting it, so subscribing only in initState() would leave a
  // freshly-checked layer subscribed to nothing. didUpdateWidget (below)
  // calls these the same way initState() does, just reacting to a flag
  // that changed rather than one that started true.
  void _checkGoalArrival(geometry_msgs.PoseWithCovarianceStamped msg) {
    final currentPath = _path;
    if (currentPath == null || currentPath.poses.isEmpty) return;
    final lastPose = currentPath.poses.last.pose.position;
    final rx = msg.pose.pose.position.x;
    final ry = msg.pose.pose.position.y;
    final dx = lastPose.x - rx;
    final dy = lastPose.y - ry;
    if (dx * dx + dy * dy < 0.05) {
      _path = null;
    }
  }

  void _subscribeRobot() {
    final ros2 = widget.ros2;
    if (ros2 == null) return;
    _poseSub = Subscriber<geometry_msgs.PoseWithCovarianceStamped>(
      name: '/amcl_pose',
      type: geometry_msgs.PoseWithCovarianceStamped().fullType,
      ros2: ros2,
      prototype: geometry_msgs.PoseWithCovarianceStamped(),
      // AMCL publishes /amcl_pose with TRANSIENT_LOCAL durability — without
      // matching durability, a reconnecting or stationary subscriber never
      // receives the latched pose until the robot physically moves.
      qos: const {'durability': 'transient_local'},
      callback: (msg) {
        if (!mounted) return;
        _checkGoalArrival(msg);
        setState(() => _pose = msg);
      },
    );
    _slamPoseSub = Subscriber<geometry_msgs.PoseWithCovarianceStamped>(
      name: '/pose',
      type: geometry_msgs.PoseWithCovarianceStamped().fullType,
      ros2: ros2,
      prototype: geometry_msgs.PoseWithCovarianceStamped(),
      callback: (msg) {
        if (!mounted) return;
        _checkGoalArrival(msg);
        setState(() => _pose = msg);
      },
    );
    _odomSub = Subscriber<nav_msgs.Odometry>(
      name: '/odom',
      type: nav_msgs.Odometry().fullType,
      ros2: ros2,
      prototype: nav_msgs.Odometry(),
      qos: const {'reliability': 'best_effort'},
      callback: (msg) {
        if (mounted) {
          final converted = geometry_msgs.PoseWithCovarianceStamped()
            ..header = msg.header
            ..pose = msg.pose;
          if (widget.isMapping && _isPlaceholderGrid && _grid != null) {
            final ox = converted.pose.pose.position.x;
            final oy = converted.pose.pose.position.y;
            _grid!.info.origin.position.x =
                ox - (_grid!.info.width * _grid!.info.resolution) / 2.0;
            _grid!.info.origin.position.y =
                oy - (_grid!.info.height * _grid!.info.resolution) / 2.0;
          }
          setState(() => _odomPose = converted);
        }
      },
    );
    _subscribeTf();
  }

  void _subscribeDock() {
    final ros2 = widget.ros2;
    if (ros2 == null) return;
    _dockSub = Subscriber<geometry_msgs.PoseStamped>(
      name: '/dock_pose',
      type: geometry_msgs.PoseStamped().fullType,
      ros2: ros2,
      prototype: geometry_msgs.PoseStamped(),
      qos: const {'durability': 'transient_local'},
      callback: (msg) {
        if (mounted) setState(() => _dockPose = msg);
      },
    );
  }

  void _subscribePath() {
    final ros2 = widget.ros2;
    if (ros2 == null) return;
    _pathSub = Subscriber<nav_msgs.Path>(
      name: '/plan',
      type: nav_msgs.Path().fullType,
      ros2: ros2,
      prototype: nav_msgs.Path(),
      callback: (msg) {
        if (!mounted) return;
        if (msg.poses.isEmpty) {
          setState(() => _path = null);
        } else {
          setState(() => _path = msg);
        }
      },
    );
  }

  void _subscribeGlobalCostmap() {
    final ros2 = widget.ros2;
    if (ros2 == null) return;
    _globalCostmapSub = Subscriber<nav_msgs.OccupancyGrid>(
      name: '/global_costmap/costmap',
      type: nav_msgs.OccupancyGrid().fullType,
      ros2: ros2,
      prototype: nav_msgs.OccupancyGrid(),
      callback: (grid) => _onCostmap(grid, isGlobal: true),
    );
  }

  void _subscribeLocalCostmap() {
    final ros2 = widget.ros2;
    if (ros2 == null) return;
    _localCostmapSub = Subscriber<nav_msgs.OccupancyGrid>(
      name: '/local_costmap/costmap',
      type: nav_msgs.OccupancyGrid().fullType,
      ros2: ros2,
      prototype: nav_msgs.OccupancyGrid(),
      callback: (grid) => _onCostmap(grid, isGlobal: false),
    );
  }

  void _subscribeScan() {
    final ros2 = widget.ros2;
    if (ros2 == null) return;
    _scanSub?.unsubscribe();
    _scanSub = Subscriber<sensor_msgs.LaserScan>(
      name: widget.laserScanTopic,
      type: sensor_msgs.LaserScan().fullType,
      ros2: ros2,
      prototype: sensor_msgs.LaserScan(),
      callback: (msg) {
        if (mounted) setState(() => _scan = msg);
      },
    );
  }

  void _subscribeTf() {
    // See the class doc: the local costmap is in `odom`, not `map` — this
    // is what lets _drawCostmapLayer place it correctly instead of
    // assuming the two frames are always identical.
    final ros2 = widget.ros2;
    if (ros2 == null) return;
    _tfSub?.unsubscribe();
    _tfSub = Subscriber<tf2_msgs.TFMessage>(
      name: '/tf',
      type: tf2_msgs.TFMessage().fullType,
      ros2: ros2,
      prototype: tf2_msgs.TFMessage(),
      callback: _onTf,
    );
  }

  void _onTf(tf2_msgs.TFMessage msg) {
    for (final t in msg.transforms) {
      final parent = t.header.frame_id.replaceAll('/', '');
      final child = t.child_frame_id.replaceAll('/', '');
      if (parent == 'map' && child == 'odom') {
        final tr = t.transform;
        _mapOdomTransform = (
          x: tr.translation.x,
          y: tr.translation.y,
          theta: _yawOf(tr.rotation),
        );
        if (mounted && (widget.isMapping || widget.showLocalCostmap)) {
          setState(() {});
        }
        return; // /tf carries many other edges; map->odom is the key transform
      }
    }
  }

  @override
  void didUpdateWidget(covariant OccupancyGridView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.overrideGrid != oldWidget.overrideGrid &&
        widget.overrideGrid != null) {
      _onGrid(widget.overrideGrid!);
    }
    if (widget.isMapping != oldWidget.isMapping) {
      _cachedGrid = null;
      _cachedImage = null;
      _grid = null;
      _image = null;
      _isPlaceholderGrid = false;
      if (widget.overrideGrid != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.overrideGrid != null) {
          _onGrid(widget.overrideGrid!);
        }
      });
    } else if (widget.isMapping) {
        _initMappingPlaceholderGrid();
      }
      _resubscribeMap();
      if (!widget.isMapping) {
        reloadMap(force: true, targetMapName: widget.mapName);
      }
    }
    if (widget.mapName != oldWidget.mapName && widget.mapName != null) {
      if (widget.mapName != _cachedMapName) {
        clearAndReload(targetMapName: widget.mapName);
      }
    }
    if (widget.ros2 != oldWidget.ros2) {
      // ConnectionProvider.reconnect() (the app's "Retry" affordance) closes
      // the old Ros2 and swaps in a brand new instance — but this State
      // object survives that rebuild, and every Subscriber above was bound
      // to the *old* one at initState() time. Left alone, they're
      // permanently dead: the map/robot/dock/path/costmaps here would never
      // update again, even though the new connection is live and every
      // other (freshly-mounted) screen using it works fine. Tear down and
      // resubscribe fresh, and drop cached data from the old connection so
      // a stale frame doesn't linger on screen while the new one is still
      // catching up.
      _unsubscribeAll();
      setState(() {
        _grid = null;
        _image = null;
        _pose = null;
        _dockPose = null;
        _path = null;
        _globalCostmap = null;
        _localCostmap = null;
      });
      _subscribeAll();
      return; // the show*-flag diffing below is redundant with the fresh
      // subscribeAll() above, and would just be reasoning about
      // subscriptions that no longer exist.
    }
    if (widget.initialPose != null &&
        (_pose == null || widget.initialPose != oldWidget.initialPose)) {
      _pose = widget.initialPose;
    }
    if (widget.isMapping != oldWidget.isMapping && widget.isMapping) {
      // Switching into live mapping mode: wipe any previous grid, image, or dock
      setState(() {
        _grid = null;
        _image = null;
        _dockPose = null;
        _path = null;
        _scan = null;
        _isPlaceholderGrid = false;
      });
      _initMappingPlaceholderGrid();
    }
    if (widget.initialPath != oldWidget.initialPath) {
      if (!widget.showPath) {
        _path = null;
      } else if (widget.initialPath != null) {
        _path = widget.initialPath;
      }
    }
    if (widget.showRobot != oldWidget.showRobot) {
      if (widget.showRobot) {
        _subscribeRobot();
      } else {
        _poseSub?.unsubscribe();
        _poseSub = null;
        _slamPoseSub?.unsubscribe();
        _slamPoseSub = null;
        _odomSub?.unsubscribe();
        _odomSub = null;
        _pose = null;
        _odomPose = null;
      }
    }
    if (widget.showDock != oldWidget.showDock) {
      if (widget.showDock) {
        _subscribeDock();
      } else {
        _dockSub?.unsubscribe();
        _dockSub = null;
        _dockPose = null;
      }
    }
    if (widget.showPath != oldWidget.showPath) {
      if (widget.showPath) {
        _subscribePath();
      } else {
        _pathSub?.unsubscribe();
        _pathSub = null;
        _path = null;
      }
    }
    if (widget.showGlobalCostmap != oldWidget.showGlobalCostmap) {
      if (widget.showGlobalCostmap) {
        _subscribeGlobalCostmap();
      } else {
        _globalCostmapSub?.unsubscribe();
        _globalCostmapSub = null;
        _globalCostmap = null;
      }
    }
    if (widget.showLocalCostmap != oldWidget.showLocalCostmap) {
      if (widget.showLocalCostmap) {
        _subscribeLocalCostmap();
        _subscribeTf();
      } else {
        _localCostmapSub?.unsubscribe();
        _localCostmapSub = null;
        _localCostmap = null;
        if (!widget.showRobot && !widget.isMapping) {
          _tfSub?.unsubscribe();
          _tfSub = null;
          _mapOdomTransform = null;
        }
      }
    }
    if ((widget.showRobot != oldWidget.showRobot) ||
        (widget.isMapping != oldWidget.isMapping)) {
      if (widget.showRobot || widget.isMapping) {
        _subscribeTf();
      } else if (!widget.showLocalCostmap) {
        _tfSub?.unsubscribe();
        _tfSub = null;
        _mapOdomTransform = null;
      }
    }
    if (widget.isMapping && _grid == null) {
      _initMappingPlaceholderGrid();
    }
    if (widget.showLaserScan != oldWidget.showLaserScan ||
        widget.laserScanTopic != oldWidget.laserScanTopic) {
      if (widget.showLaserScan) {
        _subscribeScan();
      } else {
        _scanSub?.unsubscribe();
        _scanSub = null;
        _scan = null;
      }
    }
  }

  Future<void> _onGrid(nav_msgs.OccupancyGrid grid) async {
    if (_building) return; // drop an overlapping rebuild rather than queue it
    _building = true;
    try {
      final width = grid.info.width;
      final height = grid.info.height;
      if (width <= 0 || height <= 0) return;

      final isDark = AppThemeController.instance.isDarkMode;
      final pixels = Uint8List(width * height * 4);
      final unkR = isDark ? 20 : 200;
      final unkG = isDark ? 26 : 200;
      final unkB = isDark ? 38 : 200;

      final freeR = isDark ? 30 : 255;
      final freeG = isDark ? 39 : 255;
      final freeB = isDark ? 54 : 255;

      final occR = isDark ? 240 : 0;
      final occG = isDark ? 245 : 0;
      final occB = isDark ? 250 : 0;

      for (var row = 0; row < height; row++) {
        // Grid row 0 is the world-bottom row (increasing row = increasing map
        // Y); image row 0 is conventionally the top. Flip here so the
        // rendered map isn't upside down relative to the world frame.
        final destRow = height - 1 - row;
        for (var col = 0; col < width; col++) {
          final value = grid.data[row * width + col];
          final i = (destRow * width + col) * 4;
          if (value < 0) {
            pixels[i] = unkR;
            pixels[i + 1] = unkG;
            pixels[i + 2] = unkB;
            pixels[i + 3] = 255;
          } else {
            final t = (value / 100.0).clamp(0.0, 1.0);
            pixels[i] = (freeR + (occR - freeR) * t).round().clamp(0, 255);
            pixels[i + 1] = (freeG + (occG - freeG) * t).round().clamp(0, 255);
            pixels[i + 2] = (freeB + (occB - freeB) * t).round().clamp(0, 255);
            pixels[i + 3] = 255;
          }
        }
      }

      final completer = Completer<ui.Image>();
      ui.decodeImageFromPixels(
          pixels, width, height, ui.PixelFormat.rgba8888, completer.complete);
      final image = await completer.future;
      if (!mounted) return;
      _isPlaceholderGrid = false;
      final oldGrid = _grid;
      final oldImage = _image;
      if (oldGrid != null &&
          oldImage != null &&
          (widget.interactive || widget.isMapping)) {
        final sizeOrOriginChanged = oldGrid.info.width != width ||
            oldGrid.info.height != height ||
            oldGrid.info.origin.position.x != grid.info.origin.position.x ||
            oldGrid.info.origin.position.y != grid.info.origin.position.y;
        if (sizeOrOriginChanged) {
          // Anchor the dock position or robot starting position so exploring and
          // expanding unknown areas does not cause the map or robot to jump around on screen.
          final anchorX = widget.dockPoseOverride?.x ??
              (oldGrid.info.origin.position.x +
                  oldGrid.info.width * oldGrid.info.resolution / 2.0);
          final anchorY = widget.dockPoseOverride?.y ??
              (oldGrid.info.origin.position.y +
                  oldGrid.info.height * oldGrid.info.resolution / 2.0);
          final oldPx = _worldToPixel(oldGrid, anchorX, anchorY);
          final newPx = _worldToPixel(grid, anchorX, anchorY);

          final oldCenterX = oldGrid.info.width / 2.0;
          final oldCenterY = oldGrid.info.height / 2.0;
          final newCenterX = width / 2.0;
          final newCenterY = height / 2.0;

          final oldRelX = oldPx.dx - oldCenterX;
          final oldRelY = oldPx.dy - oldCenterY;
          final newRelX = newPx.dx - newCenterX;
          final newRelY = newPx.dy - newCenterY;

          final deltaX = newRelX - oldRelX;
          final deltaY = newRelY - oldRelY;

          final matrix = _controller.value.clone();
          matrix.translateByDouble(-deltaX, -deltaY, 0.0, 1.0);
          _controller.value = matrix;
        }
      }

      if (!widget.isMapping) {
        _cachedGrid = grid;
        _cachedImage = image;
        _cachedIsDark = isDark;
        if (widget.mapName != null) {
          _cachedMapName = widget.mapName;
        } else if (ActiveMapController.instance.activeMap != null) {
          _cachedMapName = ActiveMapController.instance.activeMap;
        }
      }

      setState(() {
        _grid = grid;
        _image = image;
      });
      if (widget.onMapLoaded != null || widget.onGridChanged != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            widget.onMapLoaded?.call(grid);
            widget.onGridChanged?.call(grid);
          }
        });
      }
    } catch (e) {
      debugPrint('Error decoding map grid: $e');
    } finally {
      _building = false;
    }
  }

  /// Costmap cells become a translucent color ramp (transparent at cost 0,
  /// rising to a capped opacity at cost 100) rather than an opaque image —
  /// the base map underneath needs to stay legible through it. Unknown
  /// cells (-1, common at the edges of the local costmap's rolling window)
  /// are fully transparent rather than drawn as anything.
  Future<void> _onCostmap(nav_msgs.OccupancyGrid grid,
      {required bool isGlobal}) async {
    if (isGlobal ? _buildingGlobalCostmap : _buildingLocalCostmap) return;
    if (isGlobal) {
      _buildingGlobalCostmap = true;
    } else {
      _buildingLocalCostmap = true;
    }
    try {
      final width = grid.info.width;
      final height = grid.info.height;
      if (width <= 0 || height <= 0) return;

      final lut = isGlobal ? _globalCostmapLut : _localCostmapLut;
      final pixels = Uint8List(width * height * 4);
      for (var row = 0; row < height; row++) {
        final destRow = height - 1 - row;
        final rowOffset = row * width;
        final destRowOffset = destRow * width;
        for (var col = 0; col < width; col++) {
          final rawVal = grid.data[rowOffset + col];
          if (rawVal <= 0) continue; // transparent
          final lutIdx = (rawVal & 0xFF) * 4;
          final alpha = lut[lutIdx + 3];
          if (alpha == 0) continue;
          final i = (destRowOffset + col) * 4;
          pixels[i] = lut[lutIdx];
          pixels[i + 1] = lut[lutIdx + 1];
          pixels[i + 2] = lut[lutIdx + 2];
          pixels[i + 3] = alpha;
        }
      }

      final completer = Completer<ui.Image>();
      ui.decodeImageFromPixels(
          pixels, width, height, ui.PixelFormat.rgba8888, completer.complete);
      final image = await completer.future;
      if (!mounted) return;
      setState(() {
        final layer = _CostmapLayer(grid: grid, image: image);
        if (isGlobal) {
          _globalCostmap = layer;
        } else {
          _localCostmap = layer;
        }
      });
      if (isGlobal && widget.onGlobalCostmapChanged != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            widget.onGlobalCostmapChanged?.call(grid);
          }
        });
      }
    } catch (e) {
      debugPrint('Error decoding costmap: $e');
    } finally {
      if (isGlobal) {
        _buildingGlobalCostmap = false;
      } else {
        _buildingLocalCostmap = false;
      }
    }
  }

  /// Converts a raw global pointer position into the base map's own
  /// content-pixel space — the space [_draftPixel], [_pixelToWorld], and
  /// the painted image itself all already share — via [_contentRenderBox].
  /// See that field's doc for why this replaced hand
  /// rolled matrix math against [_controller.value].
  Offset? _globalToContent(Offset globalPosition) {
    final box = _contentRenderBox;
    if (box == null || !box.attached || !box.hasSize) return null;
    return box.globalToLocal(globalPosition);
  }

  /// Places (or re-places) the draft pose — a plain tap, so it coexists
  /// with InteractiveViewer's own pan/zoom recognizer instead of competing
  /// with it (see the class doc on [posePicking]).
  void _placeDraft(Offset globalPosition) {
    final content = _globalToContent(globalPosition);
    if (content == null) return;
    final grid = _grid;
    final currentYaw = widget.draftPoseOverride?.theta ?? _draftYaw;
    setState(() {
      _draftPixel = content;
      _draftYaw = currentYaw;
    });
    if (grid != null && widget.onDraftPose != null) {
      final world = _pixelToWorld(grid, content);
      widget.onDraftPose!(world.dx, world.dy, currentYaw);
    }
  }

  /// Drags the heading handle around the draft marker to set its heading.
  /// Both the marker's position ([_draftPixel] or [draftPoseOverride]) and the drag pointer's
  /// current position are converted into the same content-pixel space (via
  /// [_globalToContent]) and compared directly there.
  void _updateDraftYaw(Offset globalPosition) {
    final grid = _grid;
    if (grid == null) return;
    final origin = (widget.draftPoseOverride != null)
        ? _worldToPixel(grid, widget.draftPoseOverride!.x, widget.draftPoseOverride!.y)
        : _draftPixel;
    final content = _globalToContent(globalPosition);
    if (origin == null || content == null) return;
    final v = content - origin;
    final viewScale = _controller.value.getMaxScaleOnAxis();
    final deadZone = 6.0 / (viewScale > 0 ? viewScale : 1.0);
    if (v.distance < deadZone) return;
    final newYaw = atan2(-v.dy, v.dx);
    setState(() => _draftYaw = newYaw);
    final world = _pixelToWorld(grid, origin);
    widget.onDraftPose?.call(world.dx, world.dy, newYaw);
  }

  void _showInteractiveDoorDialog(
      Map<String, dynamic> door, FleetProvider fleet) {
    final doorName = door['name']?.toString() ?? 'door';
    final dev = fleet.devices.cast<Map<String, dynamic>?>().firstWhere(
          (d) => d?['type'] == 'door' && d?['name']?.toString() == doorName,
          orElse: () => null,
        );
    final devId = dev?['id']?.toString() ?? '';
    final st = fleet.deviceStatuses[doorName];
    final stateStr = (st?['state'] ?? 'open').toString().toLowerCase();
    final isOpen = stateStr == 'open';
    final nextCmd = isOpen ? 'close' : 'open';

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.sensor_door_outlined, size: 20),
            const SizedBox(width: 8),
            Text(doorName),
          ],
        ),
        content: Text('Current Status: ${isOpen ? "Opened" : "Closed"}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: devId.isEmpty
                ? null
                : () async {
                    Navigator.of(ctx).pop();
                    final messenger = ScaffoldMessenger.of(context);
                    try {
                      await fleet.api?.commandDevice(devId, nextCmd);
                      await fleet.refreshRobotsOnly();
                      messenger.showSnackBar(SnackBar(
                          content: Text(
                              '${isOpen ? "Closed" : "Opened"} $doorName')));
                    } catch (e) {
                      messenger.showSnackBar(
                          SnackBar(content: Text('Door command failed: $e')));
                    }
                  },
            child: Text(isOpen ? 'Close Door' : 'Open Door'),
          ),
        ],
      ),
    );
  }

  void _showInteractiveLiftDialog(
      Map<String, dynamic> lift, FleetProvider fleet) {
    final liftName = lift['name']?.toString() ?? 'lift_E1';
    final dev = fleet.devices.cast<Map<String, dynamic>?>().firstWhere(
          (d) => d?['type'] == 'lift' && d?['name']?.toString() == liftName,
          orElse: () => null,
        );
    final devId = dev?['id']?.toString() ?? '';
    final st = fleet.deviceStatuses[liftName];
    final detail = st?['detail'] is Map
        ? Map<String, dynamic>.from(st!['detail'] as Map)
        : const <String, dynamic>{};
    final curFloor = detail['currentFloor']?.toString() ?? '?';
    final doorSt = detail['doorState']?.toString() ?? 'unknown';
    final levels =
        (lift['levels'] as List?)?.map((e) => e.toString()).toList() ??
            ['L1', 'L2'];

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.elevator_rounded, size: 20),
            const SizedBox(width: 8),
            Text(liftName),
          ],
        ),
        content: Text('Floor: $curFloor · Door: $doorSt'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
          ...levels.map(
            (lvl) => FilledButton.tonal(
              onPressed: devId.isEmpty
                  ? null
                  : () async {
                      Navigator.of(ctx).pop();
                      final messenger = ScaffoldMessenger.of(context);
                      try {
                        await fleet.api?.commandDevice(devId, 'call',
                            args: {'destination': lvl});
                        await fleet.refreshRobotsOnly();
                        messenger.showSnackBar(SnackBar(
                            content: Text('Called $liftName to $lvl')));
                      } catch (e) {
                        messenger.showSnackBar(
                            SnackBar(content: Text('Lift call failed: $e')));
                      }
                    },
              child: Text('Call $lvl'),
            ),
          ),
        ],
      ),
    );
  }

  void _showInteractiveRobotDialog(FleetRobotInfo robot, FleetProvider fleet) {
    final destinations = widget.locations
        .map((l) => l['name']?.toString() ?? '')
        .where((n) => n.isNotEmpty && !n.startsWith('door_v_'))
        .toList();
    String selectedTarget =
        destinations.isNotEmpty ? destinations.first : 'L1_north_room';

    showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.smart_toy_outlined, size: 20),
              const SizedBox(width: 8),
              Text(robot.name),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                  'Status: ${robot.status} · Floor: ${robot.levelName ?? "-"} · Battery: ${robot.batteryPercent?.toStringAsFixed(0) ?? "-"}%'),
              const SizedBox(height: 12),
              if (destinations.isNotEmpty)
                DropdownButtonFormField<String>(
                  initialValue: selectedTarget,
                  isDense: true,
                  decoration: const InputDecoration(
                    labelText: 'Send To Waypoint',
                    border: OutlineInputBorder(),
                  ),
                  items: destinations
                      .map((d) => DropdownMenuItem(value: d, child: Text(d)))
                      .toList(),
                  onChanged: (v) {
                    if (v != null) setDlgState(() => selectedTarget = v);
                  },
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            OutlinedButton(
              onPressed: () async {
                Navigator.of(ctx).pop();
                final messenger = ScaffoldMessenger.of(context);
                try {
                  await fleet.api?.dispatchRmfTask(
                    category: 'patrol',
                    description: {
                      'places': ['dock_${robot.name}'],
                      'rounds': 1,
                    },
                    robotName: robot.name,
                  );
                  await fleet.refreshRobotsOnly();
                  messenger.showSnackBar(SnackBar(
                      content: Text('Dispatched ${robot.name} to dock')));
                } catch (e) {
                  messenger.showSnackBar(
                      SnackBar(content: Text('Dock dispatch failed: $e')));
                }
              },
              child: const Text('Dock'),
            ),
            FilledButton(
              onPressed: () async {
                Navigator.of(ctx).pop();
                final messenger = ScaffoldMessenger.of(context);
                try {
                  await fleet.api?.dispatchRmfTask(
                    category: 'patrol',
                    description: {
                      'places': [selectedTarget],
                      'rounds': 1,
                    },
                    robotName: robot.name,
                  );
                  await fleet.refreshRobotsOnly();
                  messenger.showSnackBar(SnackBar(
                      content:
                          Text('Dispatched ${robot.name} → $selectedTarget')));
                } catch (e) {
                  messenger.showSnackBar(
                      SnackBar(content: Text('Dispatch failed: $e')));
                }
              },
              child: const Text('Dispatch Go-To'),
            ),
          ],
        ),
      ),
    );
  }

  void _handleMapLongPress(Offset globalPosition) {
    final grid = _grid;
    final contentPoint = _globalToContent(globalPosition);
    if (grid == null || contentPoint == null) return;
    final tapWorld = _pixelToWorld(grid, contentPoint);
    widget.onMapLongPressWorld?.call(tapWorld);
  }

  void _onViewTransformChanged() {
    if (mounted) setState(() {});
  }

  /// When [showRobot] is on but there's genuinely no pose yet (AMCL hasn't
  /// converged — `/amcl_pose` has never published), the marker/centering
  /// logic both correctly draw nothing rather than fabricate a position —
  /// but "nothing drawn" alone reads as a rendering bug, not "the robot
  /// isn't localized". This small badge says so explicitly. Gated on
  /// [showRobot] specifically (not just "pose is null") so it never appears
  /// on views that never asked for a robot marker in the first place (e.g.
  /// Maps List's thumbnail, which passes showRobot: false).
  Widget _withNewsCompass(Widget child) {
    final baseNorthYaw = widget.northYawRad ?? _fetchedNorthYawRad ?? (pi / 2);
    final effectiveNorthYaw = baseNorthYaw - _viewRotationRad;
    final rotatedDeg = (_viewRotationRad * 180 / pi) % 360;
    final isRotated = _viewRotationRad.abs() > 0.02;
    return Stack(
      children: [
        child,
        Align(
          alignment: widget.newsCompassAlignment,
          child: Padding(
            padding: widget.newsCompassMargin,
            child: Tooltip(
              message: widget.interactive
                  ? 'Drag compass or right-drag map to rotate • Tap to reset North'
                  : 'Compass directions',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.interactive && isRotated
                    ? () => setState(() => _viewRotationRad = 0.0)
                    : null,
                onPanUpdate: widget.interactive
                    ? (d) => setState(() {
                          _viewRotationRad += d.delta.dx * 0.02;
                        })
                    : null,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    NewsCompassBadge(northYawRad: effectiveNorthYaw),
                    if (widget.interactive && isRotated)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: AppColors.of(context)
                                .surface
                                .withValues(alpha: 0.9),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: AppColors.of(context).border,
                            ),
                          ),
                          child: Text(
                            '${rotatedDeg.round()}° ↺',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: AppColors.of(context).textPrimary,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _withLocalizationBadge(Widget child) {
    final withCompass = _withNewsCompass(child);
    if (!widget.showRobot ||
        !widget.showLocalizationBadge ||
        widget.isMapping ||
        _effectivePose != null) {
      return withCompass;
    }
    final colors = AppColors.of(context);
    return Stack(
      children: [
        withCompass,
        Positioned(
          left: AppSpacing.sm,
          top: AppSpacing.sm,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: colors.surface.withValues(alpha: 0.92),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: colors.border),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.location_off_rounded,
                    size: 12, color: colors.textSecondary),
                const SizedBox(width: 4),
                Text('Not localized',
                    style: TextStyle(
                        fontSize: 11,
                        color: colors.textSecondary,
                        fontWeight: FontWeight.w600)),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// Hit-tests a tap against every saved location's pin, plus the dock pin.
  /// Converts the raw global tap position into content-pixel space via
  /// [_globalToContent] — the same space [_worldToPixel] positions pins in
  /// — so the comparison is correct at any zoom level, then checks
  /// world-space distance against a tolerance sized in real meters (not
  /// pixels), so the tap target's effective on-screen size shrinks/grows
  /// sensibly with zoom the same way the pin itself visually does. The
  /// dock wins ties — it's a single, deliberately-placed pin, so a tap
  /// equidistant from it and a location pin is more likely aimed at the
  /// dock.
  void _handleMapTap(Offset globalPosition) {
    final grid = _grid;
    final contentPoint = _globalToContent(globalPosition);
    if (grid == null || contentPoint == null) return;
    final tapWorld = _pixelToWorld(grid, contentPoint);
    if (widget.dockEditorMode) {
      widget.onDockEditorTap?.call(tapWorld.dx, tapWorld.dy);
      return;
    }
    if (widget.zoneEditorMode) {
      final selectedZone = widget.zones
          .where((z) => z.id == widget.selectedZoneId)
          .firstOrNull;
      if (selectedZone != null && selectedZone.points.isNotEmpty) {
        final viewScale = _controller.value.getMaxScaleOnAxis();
        final effectiveScale = viewScale > 0 ? viewScale : 1.0;

        if (selectedZone.isCorridorLane) {
          // Preferred Lane: hit test against centerline turn nodes and segments!
          final cl = selectedZone.laneCenterline;
          final clPx = cl.map((p) => _worldToPixel(grid, p.dx, p.dy)).toList();

          // 1. Check if tap is on an existing centerline vertex (tolerance ~26px)
          int? tappedVertexIdx;
          double minVertexDist = double.infinity;
          for (int i = 0; i < clPx.length; i++) {
            final screenDist = (clPx[i] - contentPoint).distance * effectiveScale;
            if (screenDist <= 26.0 && screenDist < minVertexDist) {
              minVertexDist = screenDist;
              tappedVertexIdx = i;
            }
          }
          if (tappedVertexIdx != null) {
            widget.onZoneVertexSelected?.call(tappedVertexIdx);
            return;
          }

          // 2. Check if tap is on or near a centerline segment or midpoint "+" handle
          int? bestSegIdx;
          Offset? bestSegProjPx;
          double minSegDist = double.infinity;

          for (int i = 0; i < clPx.length - 1; i++) {
            final p1 = clPx[i];
            final p2 = clPx[i + 1];
            final midPx = (p1 + p2) / 2;

            // Check midpoint "+" handle
            final midDist = (midPx - contentPoint).distance * effectiveScale;
            if (midDist <= 24.0 && midDist < minSegDist) {
              minSegDist = midDist;
              bestSegIdx = i;
              bestSegProjPx = midPx;
            }

            // Check segment projection
            final seg = p2 - p1;
            final lenSq = seg.dx * seg.dx + seg.dy * seg.dy;
            if (lenSq > 0) {
              final t = ((contentPoint.dx - p1.dx) * seg.dx + (contentPoint.dy - p1.dy) * seg.dy) / lenSq;
              if (t >= 0.02 && t <= 0.98) {
                final proj = p1 + seg * t;
                final segDist = (proj - contentPoint).distance * effectiveScale;
                if (segDist <= 22.0 && segDist < minSegDist) {
                  minSegDist = segDist;
                  bestSegIdx = i;
                  bestSegProjPx = proj;
                }
              }
            }
          }

          if (bestSegIdx != null && bestSegProjPx != null) {
            final projWorld = _pixelToWorld(grid, bestSegProjPx);
            widget.onZoneVertexAdded?.call(bestSegIdx, projWorld.dx, projWorld.dy);
            return;
          }

          // Deselect active vertex
          widget.onZoneVertexSelected?.call(-1);
        } else {
          // Regular polygon zone hit-testing
          final ptsPx = selectedZone.points
              .map((p) => _worldToPixel(grid, p.dx, p.dy))
              .toList();

          // 1. Check if tap is on/near an existing vertex handle (screen tolerance ~24px)
          int? tappedVertexIdx;
          double minVertexDist = double.infinity;
          for (int i = 0; i < ptsPx.length; i++) {
            final screenDist = (ptsPx[i] - contentPoint).distance * effectiveScale;
            if (screenDist <= 24.0 && screenDist < minVertexDist) {
              minVertexDist = screenDist;
              tappedVertexIdx = i;
            }
          }
          if (tappedVertexIdx != null) {
            widget.onZoneVertexSelected?.call(tappedVertexIdx);
            return;
          }

          // 2. Check if tap is on or near an edge or midpoint "+" handle
          int? bestEdgeIdx;
          Offset? bestEdgeProjPx;
          double minEdgeDist = double.infinity;

          for (int i = 0; i < ptsPx.length; i++) {
            final nextIdx = (i + 1) % ptsPx.length;
            final p1 = ptsPx[i];
            final p2 = ptsPx[nextIdx];
            final midPx = (p1 + p2) / 2;

            // Check distance to the midpoint "+" handle
            final midDist = (midPx - contentPoint).distance * effectiveScale;
            if (midDist <= 24.0 && midDist < minEdgeDist) {
              minEdgeDist = midDist;
              bestEdgeIdx = i;
              bestEdgeProjPx = midPx;
            }

            // Check distance to edge segment (allows tapping along the edge to insert exactly there)
            final seg = p2 - p1;
            final lenSq = seg.dx * seg.dx + seg.dy * seg.dy;
            if (lenSq > 0) {
              final t = ((contentPoint.dx - p1.dx) * seg.dx + (contentPoint.dy - p1.dy) * seg.dy) / lenSq;
              if (t >= 0.05 && t <= 0.95) {
                final proj = p1 + seg * t;
                final segDist = (proj - contentPoint).distance * effectiveScale;
                if (segDist <= 20.0 && segDist < minEdgeDist) {
                  minEdgeDist = segDist;
                  bestEdgeIdx = i;
                  bestEdgeProjPx = proj;
                }
              }
            }
          }

          if (bestEdgeIdx != null && bestEdgeProjPx != null) {
            final projWorld = _pixelToWorld(grid, bestEdgeProjPx);
            widget.onZoneVertexAdded?.call(bestEdgeIdx, projWorld.dx, projWorld.dy);
            return;
          }

          // 3. Tapping elsewhere in the zone editor deselects active vertex (prevents accidental jumps)
          widget.onZoneVertexSelected?.call(-1);
        }
      }

      // 4. Check if tap selects another zone
      for (final z in widget.zones) {
        if (z.contains(Offset(tapWorld.dx, tapWorld.dy))) {
          widget.onZoneTap?.call(z);
          return;
        }
      }
      return;
    } else if (widget.onZoneTap != null && widget.zones.isNotEmpty) {
      for (final z in widget.zones) {
        if (z.contains(Offset(tapWorld.dx, tapWorld.dy))) {
          widget.onZoneTap?.call(z);
          return;
        }
      }
    }

    final rn = widget.roadNetwork;
    if (rn != null && (widget.roadNetworkEditorMode || widget.onRoadNodeTap != null || widget.onRoadEdgeTap != null)) {
      final viewScale = _controller.value.getMaxScaleOnAxis();
      final effectiveScale = viewScale > 0 ? viewScale : 1.0;

      // 1. Check if tap hit a node (tolerance ~26px screen)
      RoadNode? tappedNode;
      double minNodeDist = double.infinity;
      for (final node in rn.nodes) {
        final nodePx = _worldToPixel(grid, node.x, node.y);
        final dist = (nodePx - contentPoint).distance * effectiveScale;
        if (dist <= 26.0 && dist < minNodeDist) {
          minNodeDist = dist;
          tappedNode = node;
        }
      }
      if (tappedNode != null) {
        widget.onRoadNodeTap?.call(tappedNode);
        return;
      }

      // 2. Check if tap hit an edge (tolerance ~22px screen)
      final nMap = rn.nodeMap;
      RoadEdge? tappedEdge;
      double minEdgeDist = double.infinity;
      for (final edge in rn.edges) {
        final start = nMap[edge.startId];
        final end = nMap[edge.endId];
        if (start == null || end == null) continue;
        final p1 = _worldToPixel(grid, start.x, start.y);
        final p2 = _worldToPixel(grid, end.x, end.y);
        final seg = p2 - p1;
        final lenSq = seg.dx * seg.dx + seg.dy * seg.dy;
        if (lenSq > 0) {
          final t = ((contentPoint.dx - p1.dx) * seg.dx + (contentPoint.dy - p1.dy) * seg.dy) / lenSq;
          if (t >= 0.05 && t <= 0.95) {
            final proj = p1 + seg * t;
            final edgeDist = (proj - contentPoint).distance * effectiveScale;
            if (edgeDist <= 22.0 && edgeDist < minEdgeDist) {
              minEdgeDist = edgeDist;
              tappedEdge = edge;
            }
          }
        }
      }
      if (tappedEdge != null) {
        widget.onRoadEdgeTap?.call(tappedEdge);
        return;
      }
    }

    const toleranceMeters = 0.6;


    double? dockDist;
    if (widget.onDockTap != null) {
      final dock = _resolvedDockPose;
      if (dock != null) {
        final dx = dock.pose.position.x - tapWorld.dx;
        final dy = dock.pose.position.y - tapWorld.dy;
        dockDist = sqrt(dx * dx + dy * dy);
      }
    }

    // In road network editor mode, do NOT trigger location navigation or dock popups.
    // Road network actions (placing nodes, selecting, connecting) take strict priority.
    if (!widget.roadNetworkEditorMode && !widget.isPlacingRoadNode) {
      Map<String, dynamic>? nearestLocation;
      double? locDist;
      if (widget.onLocationTap != null) {
        for (final loc in widget.locations) {
          if (loc['x'] is! num || loc['y'] is! num) continue;
          final dx = (loc['x'] as num).toDouble() - tapWorld.dx;
          final dy = (loc['y'] as num).toDouble() - tapWorld.dy;
          final dist = sqrt(dx * dx + dy * dy);
          if (dist < toleranceMeters && (locDist == null || dist < locDist)) {
            locDist = dist;
            nearestLocation = loc;
          }
        }
      }

    FleetProvider? fleet;
    try {
      fleet = context.read<FleetProvider>();
    } catch (_) {}
    final rawRobots = widget.fleetRobots ?? (fleet != null && fleet.isFleetMode ? fleet.robots : null);
    final selectedLvlId = fleet?.selectedLevelId;
    final selectedLvlName = fleet?.selectedLevel?.name;
    final activeRobots = rawRobots?.where((r) {
      if (selectedLvlId == null && selectedLvlName == null) return true;
      if (r.levelId != null) return r.levelId == selectedLvlId;
      if (r.levelName != null) return r.levelName == selectedLvlName;
      return true;
    }).toList();
    if (activeRobots != null && activeRobots.isNotEmpty) {
      for (final r in activeRobots) {
        if (r.x == null || r.y == null) continue;
        final dx = r.x! - tapWorld.dx;
        final dy = r.y! - tapWorld.dy;
        final dist = sqrt(dx * dx + dy * dy);
        final hitTol = max(0.5, r.footprintRadius * 2.5);
        if (dist < hitTol) {
          fleet?.selectRobot(r.id);
          if (widget.onFleetRobotTap != null) {
            widget.onFleetRobotTap!.call(r);
          } else if (fleet != null && fleet.isFleetMode) {
            _showInteractiveRobotDialog(r, fleet);
          }
          return;
        }
      }
    }

    if (fleet != null && fleet.isFleetMode) {
      final lvl = selectedLvlName ?? 'L1';
      // Hit-test doors on current level
      for (final door in fleet.buildingDoors) {
        if ((door['levelName'] ?? 'L1').toString() != lvl) continue;
        final mx = (((door['startX'] as num?)?.toDouble() ?? 0.0) +
                ((door['endX'] as num?)?.toDouble() ?? 0.0)) /
            2.0;
        final my = (((door['startY'] as num?)?.toDouble() ?? 0.0) +
                ((door['endY'] as num?)?.toDouble() ?? 0.0)) /
            2.0;
        final d = sqrt(pow(mx - tapWorld.dx, 2) + pow(my - tapWorld.dy, 2));
        if (d <= 0.95) {
          _showInteractiveDoorDialog(door, fleet);
          return;
        }
      }
      // Hit-test lifts on current level
      for (final lift in fleet.buildingLifts) {
        final levels = (lift['levels'] as List?)?.map((e) => e.toString()).toList() ?? const [];
        if (levels.isNotEmpty && !levels.contains(lvl)) continue;
        final lx = (lift['x'] as num?)?.toDouble() ?? 0.0;
        final ly = (lift['y'] as num?)?.toDouble() ?? 0.0;
        final w = (lift['width'] as num?)?.toDouble() ?? 2.2;
        final d = (lift['depth'] as num?)?.toDouble() ?? 2.2;
        if ((tapWorld.dx - lx).abs() <= w * 0.6 &&
            (tapWorld.dy - ly).abs() <= d * 0.6) {
          _showInteractiveLiftDialog(lift, fleet);
          return;
        }
      }
    }

    if (dockDist != null &&
        dockDist < toleranceMeters &&
        (locDist == null || dockDist <= locDist)) {
      widget.onDockTap!();
      return;
    }
    if (nearestLocation != null) {
      widget.onLocationTap!(nearestLocation);
      return;
    }
    }
    widget.onMapClickWorld?.call(tapWorld);
  }

  @override
  void dispose() {
    OccupancyGridView._activeInstances.remove(this);
    ActiveMapController.instance.removeListener(_onActiveMapChanged);
    _mapRetryTimer?.cancel();
    _mapSub?.unsubscribe();
    _poseSub?.unsubscribe();
    _dockSub?.unsubscribe();
    _pathSub?.unsubscribe();
    _globalCostmapSub?.unsubscribe();
    _localCostmapSub?.unsubscribe();
    _tfSub?.unsubscribe();
    _controller.removeListener(_onViewTransformChanged);
    _ownedController?.dispose();
    _contentRenderBox = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    final grid = _grid;
    if (image == null || grid == null) {
      return const Padding(
        padding: EdgeInsets.all(4),
        child: SkeletonBox(
            width: double.infinity, height: double.infinity, radius: 8),
      );
    }

    final showOverlays = widget.showOverlays;

    Offset? effectiveDraftPixel = _draftPixel;
    double effectiveDraftYaw = _draftYaw;
    if (widget.draftPoseOverride != null) {
      effectiveDraftPixel = _worldToPixel(grid, widget.draftPoseOverride!.x, widget.draftPoseOverride!.y);
      effectiveDraftYaw = widget.draftPoseOverride!.theta;
    }

    FleetProvider? fleet;
    try {
      fleet = context.watch<FleetProvider>();
    } catch (_) {}
    final rawFleetRobots = widget.fleetRobots ?? (fleet != null && fleet.isFleetMode ? fleet.robots : null);
    final curLvlId = fleet?.selectedLevelId;
    final curLvlName = fleet?.selectedLevel?.name;
    final effectiveFleetRobots = rawFleetRobots?.where((r) {
      if (curLvlId == null && curLvlName == null) return true;
      if (r.levelId != null) return r.levelId == curLvlId;
      if (r.levelName != null) return r.levelName == curLvlName;
      return true;
    }).toList();
    final activeTaskRobotNames = <String>{};
    for (final m in fleet?.activeMissions ?? const <Map<String, dynamic>>[]) {
      final s = (m['status'] ?? m['state'] ?? '').toString().toLowerCase();
      if (s == 'underway' ||
          s == 'active' ||
          s == 'running' ||
          s == 'executing') {
        final rName = (m['robot'] ?? m['robotId'])?.toString();
        if (rName != null && rName.isNotEmpty) activeTaskRobotNames.add(rName);
      }
    }
    final effectiveSelectedRobotId = widget.selectedFleetRobotId ?? fleet?.selectedRobotId;
    _updateFleetRobotTrails(
      effectiveFleetRobots,
      curLvlId ?? curLvlName,
      activeTaskRobotNames,
    );
    final trailsSnapshot = {
      for (final e in _fleetRobotTrails.entries) e.key: List<Offset>.unmodifiable(e.value),
    };
    final colors = AppColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    // Builds the painted map for a given marker counter-scale — a function
    // rather than a single built-once widget, because the right
    // counter-scale differs per branch below and, for the thumbnail branch,
    // isn't known until its LayoutBuilder resolves the viewport size.
    // [trackRenderBox] wraps the CustomPaint in [_RenderBoxReporter] so
    // [_contentRenderBox] can capture the real RenderBox for [_globalToContent].
    Widget contentFor(double markerScale, {bool trackRenderBox = false}) {
      final paint = RepaintBoundary(
        child: CustomPaint(
          isComplex: true,
          willChange: true,
          size: Size(image.width.toDouble(), image.height.toDouble()),
          painter: _OccupancyGridPainter(
            image: image,
            grid: grid,
            isDark: isDark,
            pose: widget.showRobot ? (_effectivePose ?? widget.initialPose) : null,
            fleetRobots: effectiveFleetRobots,
            fleetRobotTrails: trailsSnapshot,
            activeFleetRobotNames: activeTaskRobotNames,
            selectedFleetRobotId: effectiveSelectedRobotId,
            fleetDoors: showOverlays ? (fleet?.buildingDoors ?? const []) : const [],
            fleetLifts: showOverlays ? (fleet?.buildingLifts ?? const []) : const [],
            deviceStatuses: fleet?.deviceStatuses ?? const {},
            currentLevelName: curLvlName,
            dockPose:
                (widget.showDock && showOverlays && !widget.dockEditorMode) ? _resolvedDockPose : null,
            standoffPose:
                (widget.showDock && showOverlays && !widget.dockEditorMode) ? widget.standoffPoseOverride : null,
            path: (widget.showPath && showOverlays)
                ? (_path ?? widget.initialPath)
                : null,
            globalCostmap: (widget.showGlobalCostmap && showOverlays)
                ? _globalCostmap
                : null,
            localCostmap: (widget.showLocalCostmap && showOverlays)
                ? _localCostmap
                : null,
            mapOdomTransform: _mapOdomTransform,
            locations: showOverlays ? widget.locations : const [],
            showWaypointRoute: widget.showWaypointRoute,
            draftPixel: widget.posePicking ? effectiveDraftPixel : null,
            draftYaw: effectiveDraftYaw,
            markerScale: markerScale,
            scan: (widget.showLaserScan && showOverlays) ? _scan : null,
            dockEditorMode: widget.dockEditorMode,
            dockEditorDockPoint: widget.dockEditorDockPoint,
            dockEditorStandoffPoint: widget.dockEditorStandoffPoint,
            dockEditorActiveIndex: widget.dockEditorActiveIndex,
            zones: (widget.showZones && showOverlays) ? widget.zones : const [],
            zoneEditorMode: widget.zoneEditorMode,
            selectedZoneId: widget.selectedZoneId,
            activeZoneVertexIndex:
                widget.activeZoneVertexIndex ?? _draggingVertexIndex,
            drawingLaneMode: widget.drawingLaneMode,
            laneDraftPoints: widget.laneDraftPoints,
            laneDraftWidth: widget.laneDraftWidth,
            mouseHoverWorld: widget.mouseHoverWorld,
            roadNetwork: (widget.showRoadNetwork && showOverlays) ? widget.roadNetwork : null,
            showRoadNetwork: widget.showRoadNetwork && showOverlays,
            roadNetworkEditorMode: widget.roadNetworkEditorMode,
            selectedRoadNodeId: widget.selectedRoadNodeId ?? _draggingRoadNodeId,
            selectedRoadEdgeId: widget.selectedRoadEdgeId,
            draftMarkerColor: widget.draftMarkerColor,
            showLabels: widget.showLabels ??
                MapLayersController.instance.value.contains(MapLayer.labels),
            showLocationLabels: widget.showLabels ??
                (MapLayersController.instance.value.contains(MapLayer.labels) &&
                    MapLayersController.instance.value
                        .contains(MapLayer.locationLabels)),
            showDockZoneLabels: widget.showLabels ??
                (MapLayersController.instance.value.contains(MapLayer.labels) &&
                    MapLayersController.instance.value
                        .contains(MapLayer.dockZoneLabels)),
            showRobotLabels: widget.showLabels ??
                (MapLayersController.instance.value.contains(MapLayer.labels) &&
                    MapLayersController.instance.value
                        .contains(MapLayer.robotLabels)),
            robotRadius: widget.robotRadius,
            canvasRotationRad: -(widget.isMapping
                    ? (widget.slamAnchorYawRad ?? 0.0)
                    : 0.0) +
                _viewRotationRad,
          ),
        ),
      );
      if (trackRenderBox) {
        return _RenderBoxReporter(
          onRenderBox: (box) => _contentRenderBox = box,
          child: paint,
        );
      }
      return paint;
    }

    if (widget.posePicking) {
      // Counter-scaled against the live zoom the same way the interactive
      // branch below does, so the marker stays a constant, legible size
      // instead of growing with the map as the operator zooms in to place
      // it precisely.
      final viewScale = _controller.value.getMaxScaleOnAxis();
      final markerScale = 1 / (viewScale <= 0 ? 1.0 : viewScale);

      // Where the heading handle's anchor point sits, in *content*-pixel
      // space (not screen space — see [_handleLink]'s doc: positioning it
      // is Flutter's job via CompositedTransformTarget/Follower, not ours).
      // Anchored right at the draft marker's own cone tip — _draftConeRadius
      // is exactly how far out the painter draws it — plus a couple of
      // screen px of breathing room, so the handle reads as the marker's
      // own nose rather than an unrelated control floating nearby.
      // markerScale keeps that distance a constant on-screen size
      // regardless of zoom, the same reasoning as the painter's own
      // markerScale keeps drawn marker sizes constant.
      final draft = effectiveDraftPixel;
      const handleScreenDistance = 58.0;
      final handleContentPos = draft == null
          ? null
          : draft +
              Offset(
                handleScreenDistance * markerScale * cos(effectiveDraftYaw),
                -handleScreenDistance * markerScale * sin(effectiveDraftYaw),
              );

      return ColoredBox(
        color: colors.background,
        child: SizedBox.expand(
        child: _withNewsCompass(Stack(
          children: [
            // Wraps (rather than nests inside) InteractiveViewer so the tap
            // recognizer doesn't compete with its own pan/zoom recognizer —
            // see the class doc on [posePicking].
            Listener(
              onPointerMove: (ev) {
                if ((ev.buttons & kSecondaryMouseButton) != 0) {
                  setState(() => _viewRotationRad += ev.delta.dx * 0.008);
                }
              },
              child: GestureDetector(
                onTapUp: (details) => _placeDraft(details.globalPosition),
                onLongPressStart: widget.onMapLongPressWorld != null
                    ? (details) => _handleMapLongPress(details.globalPosition)
                    : null,
                child: InteractiveViewer(
                  transformationController: _controller,
                  minScale: 0.02,
                  maxScale: 10,
                  trackpadScrollCausesScale: true,
                  boundaryMargin: const EdgeInsets.all(double.infinity),
                  constrained: false,
                  onInteractionStart: (_) =>
                      _gestureStartRotationRad = _viewRotationRad,
                  onInteractionUpdate: (details) {
                    if (details.pointerCount >= 2 && details.rotation != 0.0) {
                      setState(() => _viewRotationRad =
                          _gestureStartRotationRad + details.rotation);
                    }
                  },
                  child: Transform.rotate(
                    angle: -(widget.isMapping ? (widget.slamAnchorYawRad ?? 0.0) : 0.0) +
                        _viewRotationRad,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        contentFor(markerScale, trackRenderBox: true),
                        if (handleContentPos != null)
                          Positioned(
                            left: handleContentPos.dx,
                            top: handleContentPos.dy,
                            child: CompositedTransformTarget(
                              link: _handleLink,
                              child: const SizedBox.shrink(),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (handleContentPos != null)
              CompositedTransformFollower(
                link: _handleLink,
                targetAnchor: Alignment.center,
                followerAnchor: Alignment.center,
                showWhenUnlinked: false,
                child: GestureDetector(
                  // Opaque so this small hit target blocks InteractiveViewer
                  // underneath it — a drag starting here never reaches its
                  // pan recognizer, so there's no gesture-arena race. Safe
                  // to rely on here specifically because this widget is a
                  // sibling of (not nested inside) InteractiveViewer — see
                  // the class doc on [posePicking].
                  behavior: HitTestBehavior.opaque,
                  onPanStart: (d) => _updateDraftYaw(d.globalPosition),
                  onPanUpdate: (d) => _updateDraftYaw(d.globalPosition),
                  // A generous 36px hit area for touch/mouse accuracy, with
                  // a sleek, compact rotation grab thumb.
                  child: Container(
                    width: 36,
                    height: 36,
                    color: Colors.transparent,
                    alignment: Alignment.center,
                    child: Container(
                      width: 12,
                      height: 12,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppColors.accent,
                        border: Border.all(color: Colors.white, width: 1.2),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.3),
                            blurRadius: 2.5,
                            spreadRadius: 0.5,
                          ),
                        ],
                      ),
                      child: const Center(
                        child: Icon(Icons.sync_rounded,
                            size: 7, color: Colors.white),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        )),
      ));
    }

    // Fades in once, the moment the first grid decodes — the map "arrives"
    // rather than snapping in over the skeleton.
    Widget revealedFor(double markerScale, {bool trackRenderBox = false}) {
      final child = contentFor(markerScale, trackRenderBox: trackRenderBox);
      if (widget.isMapping) return child;
      return FadeSlideIn(offset: 0, child: child);
    }

    if (widget.interactive) {
      // The InteractiveViewer branch has a live, user-driven zoom worth
      // counter-scaling the marker against, so it stays a constant,
      // legible on-screen size instead of growing with the map.
      final viewScale = _controller.value.getMaxScaleOnAxis();
      final markerScale = 1 / (viewScale <= 0 ? 1.0 : viewScale);

      final selectedRoadNode = (widget.roadNetworkEditorMode && widget.selectedRoadNodeId != null)
          ? widget.roadNetwork?.nodeMap[widget.selectedRoadNodeId]
          : null;
      final roadNodeContentPos = (selectedRoadNode != null && _grid != null)
          ? _worldToPixel(_grid!, selectedRoadNode.x, selectedRoadNode.y)
          : null;

      final viewer = Listener(
        onPointerMove: (ev) {
          if ((ev.buttons & kSecondaryMouseButton) != 0) {
            setState(() => _viewRotationRad += ev.delta.dx * 0.008);
          }
        },
        child: InteractiveViewer(
          transformationController: _controller,
          panEnabled: _draggingVertexIndex == null && _draggingRoadNodeId == null,
          scaleEnabled: _draggingVertexIndex == null && _draggingRoadNodeId == null,
          minScale: 0.02,
          maxScale: 10,
          boundaryMargin: const EdgeInsets.all(double.infinity),
          constrained: false,
          onInteractionStart: (_) => _gestureStartRotationRad = _viewRotationRad,
          onInteractionUpdate: (details) {
            if (details.pointerCount >= 2 && details.rotation != 0.0) {
              setState(() => _viewRotationRad =
                  _gestureStartRotationRad + details.rotation);
            }
          },
          child: Transform.rotate(
            angle: -(widget.isMapping ? (widget.slamAnchorYawRad ?? 0.0) : 0.0) +
                _viewRotationRad,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                revealedFor(markerScale, trackRenderBox: true),
                if (roadNodeContentPos != null)
                  Positioned(
                    left: roadNodeContentPos.dx,
                    top: roadNodeContentPos.dy,
                    child: CompositedTransformTarget(
                      link: _roadNodeLink,
                      child: const SizedBox.shrink(),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );

      Widget activeChild = viewer;
      if (widget.zoneEditorMode) {
        activeChild = Listener(
          onPointerDown: (event) {
            if (!widget.zoneEditorMode || widget.selectedZoneId == null) return;
            final contentPoint = _globalToContent(event.position);
            if (contentPoint == null || _grid == null) return;
            final selZone = widget.zones
                .where((z) => z.id == widget.selectedZoneId)
                .firstOrNull;
            if (selZone == null) return;
            final viewScale = _controller.value.getMaxScaleOnAxis();
            final effectiveScale = viewScale > 0 ? viewScale : 1.0;
            int? hitIdx;
            double minDist = double.infinity;
            final targetPoints = selZone.isCorridorLane ? selZone.laneCenterline : selZone.points;
            for (int i = 0; i < targetPoints.length; i++) {
              final ptPx = _worldToPixel(_grid!, targetPoints[i].dx, targetPoints[i].dy);
              final screenDist = (ptPx - contentPoint).distance * effectiveScale;
              if (screenDist <= 26.0 && screenDist < minDist) {
                minDist = screenDist;
                hitIdx = i;
              }
            }
            if (hitIdx != null) {
              setState(() => _draggingVertexIndex = hitIdx);
              widget.onZoneVertexSelected?.call(hitIdx);
            }
          },
          onPointerMove: (event) {
            if (_draggingVertexIndex == null || _grid == null) return;
            final contentPoint = _globalToContent(event.position);
            if (contentPoint == null) return;
            final world = _pixelToWorld(_grid!, contentPoint);
            widget.onZoneVertexMoved?.call(_draggingVertexIndex!, world.dx, world.dy);
          },
          onPointerUp: (event) {
            if (_draggingVertexIndex != null) {
              setState(() => _draggingVertexIndex = null);
              widget.onZoneVertexMoveEnd?.call();
            }
          },
          onPointerCancel: (event) {
            if (_draggingVertexIndex != null) {
              setState(() => _draggingVertexIndex = null);
              widget.onZoneVertexMoveEnd?.call();
            }
          },
          child: activeChild,
        );
      }

      if (roadNodeContentPos != null && selectedRoadNode != null) {
        activeChild = Stack(
          children: [
            activeChild,
            CompositedTransformFollower(
              link: _roadNodeLink,
              targetAnchor: Alignment.center,
              followerAnchor: Alignment.center,
              showWhenUnlinked: false,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => widget.onRoadNodeTap?.call(selectedRoadNode),
                onPanStart: (details) {
                  setState(() => _draggingRoadNodeId = selectedRoadNode.id);
                },
                onPanUpdate: (details) {
                  if (_grid == null) return;
                  final contentPoint = _globalToContent(details.globalPosition);
                  if (contentPoint == null) return;
                  final world = _pixelToWorld(_grid!, contentPoint);
                  widget.onRoadNodeMoved?.call(selectedRoadNode.id, world.dx, world.dy);
                },
                onPanEnd: (_) {
                  setState(() => _draggingRoadNodeId = null);
                  widget.onRoadNodeMoveEnd?.call();
                },
                onPanCancel: () {
                  setState(() => _draggingRoadNodeId = null);
                  widget.onRoadNodeMoveEnd?.call();
                },
                child: MouseRegion(
                  cursor: _draggingRoadNodeId != null
                      ? SystemMouseCursors.grabbing
                      : SystemMouseCursors.grab,
                  child: Container(
                    width: 44,
                    height: 44,
                    color: Colors.transparent,
                  ),
                ),
              ),
            ),
          ],
        );
      }

      if (widget.drawingLaneMode || widget.onMapClickWorld != null) {
        activeChild = MouseRegion(
          cursor: SystemMouseCursors.precise,
          onHover: (event) {
            if (_grid == null) return;
            final contentPoint = _globalToContent(event.position);
            if (contentPoint != null) {
              final world = _pixelToWorld(_grid!, contentPoint);
              widget.onMapHoverWorld?.call(world);
            }
          },
          onExit: (_) {
            widget.onMapHoverWorld?.call(null);
          },
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTapUp: (details) {
              if (_grid == null) return;
              final contentPoint = _globalToContent(details.globalPosition);
              if (contentPoint != null) {
                final world = _pixelToWorld(_grid!, contentPoint);
                widget.onMapClickWorld?.call(world);
              }
            },
            onSecondaryTapUp: (details) {
              if (_grid == null) return;
              final contentPoint = _globalToContent(details.globalPosition);
              if (contentPoint != null) {
                final world = _pixelToWorld(_grid!, contentPoint);
                widget.onMapSecondaryClickWorld?.call(world);
              }
            },
            onDoubleTap: () {
              widget.onFinishLane?.call();
            },
            child: activeChild,
          ),
        );
      }

      Widget activeWidget = activeChild;
      if (widget.drawingLaneMode || widget.onMapClickWorld != null) {
        activeWidget = activeChild;
      } else if (widget.interactive ||
          widget.onLocationTap != null ||
          widget.onDockTap != null ||
          widget.dockEditorMode ||
          widget.zoneEditorMode ||
          widget.onZoneTap != null ||
          widget.roadNetworkEditorMode ||
          widget.onRoadNodeTap != null ||
          widget.onRoadEdgeTap != null ||
          widget.onMapClickWorld != null ||
          widget.onMapLongPressWorld != null) {
        activeWidget = GestureDetector(
          onTapUp: (details) => _handleMapTap(details.globalPosition),
          onLongPressStart: widget.onMapLongPressWorld != null
              ? (details) => _handleMapLongPress(details.globalPosition)
              : null,
          child: activeChild,
        );
      }

      if (widget.roadNetworkEditorMode && widget.isPlacingRoadNode) {
        activeWidget = MouseRegion(
          cursor: SystemMouseCursors.precise,
          child: activeWidget,
        );
      }

      return ColoredBox(
        color: colors.background,
        child: _withLocalizationBadge(LayoutBuilder(
        builder: (context, constraints) {
          final viewport = constraints.biggest;
          if (viewport.isFinite &&
              !viewport.isEmpty &&
              _controller.value.isIdentity() &&
              image.width > 0 &&
              image.height > 0) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted || !_controller.value.isIdentity()) return;
              const pad = 36.0;
              final availW = max(50.0, viewport.width - pad * 2);
              final availH = max(50.0, viewport.height - pad * 2);
              final s = min(availW / image.width, availH / image.height)
                  .clamp(0.02, 8.0);
              final tx = (viewport.width - image.width * s) / 2;
              final ty = (viewport.height - image.height * s) / 2;
              _controller.value = Matrix4.identity()
                ..translateByDouble(tx, ty, 0, 1)
                ..scaleByDouble(s, s, s, 1.0);
            });
          }
          return activeWidget;
        },
      )));
    }


    // Thumbnail views (Dashboard's live preview, Maps List's card): the
    // zoom level is always "fit the map's width to the container" — a
    // resolution-independent, predictable scale, not a variable zoom — but
    // for a portrait-shaped map that overflows the container's height,
    // *which* horizontal slice of the map is visible still matters. Rather
    // than defaulting to the top of the map (plain FittedBox's behavior),
    // pan vertically so the robot stays centered in view, clamped so the
    // window never scrolls past the map's own top/bottom edge into blank
    // space. Falls back to vertically centering the whole map when it's not
    // localized yet (nothing to center on) or when the map is short enough
    // to fit without any cropping at all.
    //
    // fitWholeMap (a mission's route preview, _RouteMapCard) skips all of
    // that: it fits both axes and never crops, because the thing that has
    // to stay visible there is every pin along the route, not the robot —
    // which may not even be near any of them.
    return ColoredBox(
      color: colors.background,
      child: _withLocalizationBadge(LayoutBuilder(
      builder: (context, constraints) {
        final viewport = constraints.biggest;
        if (!viewport.isFinite || grid.info.width <= 0) {
          return FittedBox(
              fit: BoxFit.fitWidth,
              clipBehavior: Clip.hardEdge,
              child: revealedFor(1.0));
        }
        final scaleW = viewport.width / grid.info.width;
        // fitWholeMap additionally caps scale to the height ratio, so a
        // portrait-shaped map never exceeds the viewport's height either —
        // the whole map fits with no cropping, letterboxed on whichever
        // axis has slack, instead of fitting width and cropping/panning
        // vertically to the robot.
        final scale = widget.fitWholeMap
            ? min(scaleW, viewport.height / grid.info.height)
            : scaleW;
        // Counter-scales the marker against this thumbnail's own fit-width
        // factor — without it, a map with many pixels per meter (a
        // fine-resolution map, scaled down a lot to fit a small preview)
        // draws the marker at its full native size and it reads as
        // oversized; this keeps it the same constant, legible size the
        // interactive view uses at 1x zoom, regardless of the map's
        // resolution or the preview's own size.
        final markerScale = 1 / (scale <= 0 ? 1.0 : scale);
        final mapWidthScaled = grid.info.width * scale;
        final mapHeightScaled = grid.info.height * scale;
        final offsetX =
            widget.fitWholeMap ? (viewport.width - mapWidthScaled) / 2 : 0.0;
        double offsetY;
        final pose = _effectivePose;
        if (widget.fitWholeMap || mapHeightScaled <= viewport.height) {
          offsetY = (viewport.height - mapHeightScaled) / 2;
        } else if (widget.showRobot && pose != null) {
          final robotPixel = _worldToPixel(
              grid, pose.pose.pose.position.x, pose.pose.pose.position.y);
          final desired = viewport.height / 2 - robotPixel.dy * scale;
          offsetY = desired.clamp(viewport.height - mapHeightScaled, 0.0);
        } else {
          offsetY = 0;
        }
        return ClipRect(
          child: OverflowBox(
            minWidth: 0,
            minHeight: 0,
            maxWidth: double.infinity,
            maxHeight: double.infinity,
            // OverflowBox's default alignment (center) would pre-center the
            // CustomPaint's natural (unscaled) size within the viewport at
            // layout time, and the Transform below would then stack its own
            // translate/scale on top of that — double positioning (the same
            // bug this exact fix addressed for the old center-on-robot
            // preview). topLeft keeps this Transform's local origin
            // coincident with the viewport's, so translate/scale below is
            // the sole source of positioning.
            alignment: Alignment.topLeft,
            child: Transform(
              transform: Matrix4.identity()
                ..translateByDouble(offsetX, offsetY, 0, 1)
                ..scaleByDouble(scale, scale, scale, 1.0),
              child: revealedFor(markerScale),
            ),
          ),
        );
      },
    )));
  }
}

/// A decoded costmap image paired with the grid it came from — needed
/// alongside the image because the costmap's own resolution/origin/size
/// (its footprint in the world) is what positions it, via [_worldToPixel]
/// applied to its corners, not just where the base map happens to be.
class _CostmapLayer {
  const _CostmapLayer({required this.grid, required this.image});

  final nav_msgs.OccupancyGrid grid;
  final ui.Image image;
}

class _OccupancyGridPainter extends CustomPainter {
  _OccupancyGridPainter({
    required this.image,
    required this.grid,
    required this.pose,
    this.fleetRobots,
    this.fleetRobotTrails = const {},
    this.activeFleetRobotNames = const {},
    this.selectedFleetRobotId,
    this.fleetDoors = const [],
    this.fleetLifts = const [],
    this.deviceStatuses = const {},
    this.currentLevelName,
    required this.dockPose,
    this.standoffPose,
    required this.path,
    required this.globalCostmap,
    required this.localCostmap,
    required this.mapOdomTransform,
    required this.locations,
    required this.showWaypointRoute,
    required this.draftPixel,
    required this.draftYaw,
    this.markerScale = 1.0,
    this.scan,
    this.dockEditorMode = false,
    this.dockEditorDockPoint,
    this.dockEditorStandoffPoint,
    this.dockEditorActiveIndex = 0,
    this.zones = const [],
    this.zoneEditorMode = false,
    this.selectedZoneId,
    this.activeZoneVertexIndex,
    this.drawingLaneMode = false,
    this.laneDraftPoints = const [],
    this.laneDraftWidth = 1.2,
    this.mouseHoverWorld,
    this.isDark = false,
    this.roadNetwork,
    this.showRoadNetwork = true,
    this.roadNetworkEditorMode = false,
    this.selectedRoadNodeId,
    this.selectedRoadEdgeId,
    this.draftMarkerColor,
    this.showLabels = true,
    this.showLocationLabels = true,
    this.showDockZoneLabels = true,
    this.showRobotLabels = true,
    this.robotRadius = GoalPoseValidator.robotRadiusMeters,
    this.canvasRotationRad = 0.0,
  });

  final ui.Image image;
  final nav_msgs.OccupancyGrid grid;
  final bool isDark;
  final double robotRadius;
  final double canvasRotationRad;

  void _paintUpright(Canvas canvas, Offset pivot, VoidCallback draw) {
    if (canvasRotationRad.abs() > 1e-6) {
      canvas.save();
      canvas.translate(pivot.dx, pivot.dy);
      canvas.rotate(-canvasRotationRad);
      canvas.translate(-pivot.dx, -pivot.dy);
      draw();
      canvas.restore();
    } else {
      draw();
    }
  }
  final geometry_msgs.PoseWithCovarianceStamped? pose;
  final List<FleetRobotInfo>? fleetRobots;
  final Map<String, List<Offset>> fleetRobotTrails;
  final Set<String> activeFleetRobotNames;
  final String? selectedFleetRobotId;
  final List<Map<String, dynamic>> fleetDoors;
  final List<Map<String, dynamic>> fleetLifts;
  final Map<String, Map<String, dynamic>> deviceStatuses;
  final String? currentLevelName;
  final geometry_msgs.PoseStamped? dockPose;
  final ({double x, double y, double theta})? standoffPose;
  final nav_msgs.Path? path;
  final _CostmapLayer? globalCostmap;
  final _CostmapLayer? localCostmap;
  final _RigidTransform2D? mapOdomTransform;
  final List<Map<String, dynamic>> locations;
  final bool showWaypointRoute;
  final Offset? draftPixel;
  final double draftYaw;
  final double markerScale;
  final sensor_msgs.LaserScan? scan;
  final bool dockEditorMode;
  final ({double x, double y})? dockEditorDockPoint;
  final ({double x, double y})? dockEditorStandoffPoint;
  final int dockEditorActiveIndex;
  final List<MapZone> zones;
  final bool zoneEditorMode;
  final String? selectedZoneId;
  final int? activeZoneVertexIndex;
  final bool drawingLaneMode;
  final List<Offset> laneDraftPoints;
  final double laneDraftWidth;
  final Offset? mouseHoverWorld;
  final RoadNetwork? roadNetwork;
  final bool showRoadNetwork;
  final bool roadNetworkEditorMode;
  final int? selectedRoadNodeId;
  final int? selectedRoadEdgeId;
  final Color? draftMarkerColor;
  final bool showLabels;
  final bool showLocationLabels;
  final bool showDockZoneLabels;
  final bool showRobotLabels;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawImage(image, Offset.zero, Paint());
    final resolution = grid.info.resolution;
    if (resolution <= 0) return;

    final global = globalCostmap;
    if (global != null) _drawCostmapLayer(canvas, global);
    final local = localCostmap;
    if (local != null) {
      _drawCostmapLayer(canvas, local, frameTransform: mapOdomTransform);
    }

    _drawPath(canvas);
    if (showWaypointRoute) _drawWaypointRoute(canvas);
    if (zones.isNotEmpty) _drawZones(canvas);
    if (drawingLaneMode) _drawLaneDraft(canvas);
    if (showRoadNetwork && roadNetwork != null) _drawRoadNetwork(canvas);
    if (fleetLifts.isNotEmpty || fleetDoors.isNotEmpty) {
      _drawBuildingLiftsAndDoors(canvas);
    }


    for (final loc in locations) {
      if (loc['x'] is! num || loc['y'] is! num) continue;
      final type = loc['type'] as String?;
      final name = loc['name'] as String? ?? '';
      if ((dockPose != null || dockEditorMode) &&
          (type == 'dock' || name == 'Charging Dock' || name == 'Dock Standoff')) {
        continue;
      }
      final lowerName = name.toLowerCase();
      final isStandoff = type == 'standoff' ||
          name.endsWith('_standoff') ||
          (lowerName.contains('standoff') && lowerName.contains('dock')) ||
          name == 'Dock Standoff';
      final isCharger = !isStandoff && (loc['isCharger'] == true || type == 'charger');
      final isParking = !isStandoff && (loc['isParking'] == true || type == 'parking');
      final isHolding = loc['isHolding'] == true || type == 'holding';

      // Do NOT show structural wall or door vertices as waypoints on the 2D map cockpit view
      final isStructural = name.startsWith('wall_v_') ||
          name.startsWith('door_v_') ||
          type == 'wall' ||
          type == 'door' ||
          (name.toLowerCase().startsWith('wall_') && !isCharger && !isParking && !isHolding) ||
          (name.toLowerCase().startsWith('door_') && !isCharger && !isParking && !isHolding);
      if (isStructural || (name.isEmpty && !isCharger && !isParking && !isHolding)) {
        continue;
      }

      final center = _worldToPixel(
          grid, (loc['x'] as num).toDouble(), (loc['y'] as num).toDouble());

      // Open-RMF Site styling for location pins
      final Color pinColor;
      final IconData pinIcon;
      if (isCharger) {
        pinColor = const Color(0xFFF59E0B); // Amber for Charger
        pinIcon = Icons.bolt_rounded;
      } else if (isParking) {
        pinColor = const Color(0xFF10B981); // Emerald for Parking
        pinIcon = Icons.local_parking_rounded;
      } else if (isHolding) {
        pinColor = const Color(0xFF8B5CF6); // Violet for Holding
        pinIcon = Icons.pan_tool_rounded;
      } else if (isStandoff) {
        pinColor = const Color(0xFF06B6D4); // Cyan for Standoff
        pinIcon = Icons.adjust_rounded;
      } else {
        pinColor = const Color(0xFF0284C7); // Sky Blue for general waypoint
        pinIcon = Icons.place_rounded;
      }

      String displayLabel = name;
      if (isCharger && fleetRobots != null && fleetRobots!.isNotEmpty) {
        final dockKey = (loc['dockName'] as String?)?.trim();
        final assigned = fleetRobots!.where((r) {
          final dw = r.dockWaypoint?.trim();
          if (dw == null || dw.isEmpty) return false;
          return dw == name || (dockKey != null && dockKey.isNotEmpty && dw == dockKey);
        }).toList();
        if (assigned.isNotEmpty) {
          final names = assigned.map((r) => r.name).join(', ');
          displayLabel = name.isNotEmpty ? '$name [$names]' : '[$names]';
          final lx = (loc['x'] as num).toDouble();
          final ly = (loc['y'] as num).toDouble();
          final anyDocked = assigned.any((r) {
            if (r.isCharging) return true;
            if (r.x == null || r.y == null) return false;
            final dx = r.x! - lx;
            final dy = r.y! - ly;
            return (dx * dx + dy * dy) <= (0.65 * 0.65);
          });
          if (anyDocked) {
            canvas.drawCircle(
              center,
              15.0 * markerScale,
              Paint()
                ..color = const Color(0xFF10B981)
                ..style = PaintingStyle.stroke
                ..strokeWidth = 2.5 * markerScale,
            );
          }
        }
      }

      // Skip generic pin for isCharger / isStandoff because drawDockAndZone draws
      // dedicated Dock Station + Standoff markers at these exact coordinates.
      if (isStandoff) {
        continue;
      }
      if (!isCharger) {
        _drawPin(canvas, center, pinColor, pinIcon, sizeScale: markerScale);
      }
      final roadNodeNames = (showRoadNetwork && roadNetwork != null)
          ? roadNetwork!.nodes.map((n) => n.name.trim()).toSet()
          : const <String>{};
      if (showLocationLabels &&
          displayLabel.isNotEmpty &&
          !roadNodeNames.contains(name.trim())) {
        _drawPinLabel(canvas, center, displayLabel, sizeScale: markerScale);
      }
    }

    void drawDockAndZone(
      ({double x, double y}) dockPt,
      ({double x, double y}) standoffPt,
    ) {
      final dockPixel = _worldToPixel(grid, dockPt.x, dockPt.y);
      final standoffPixel = _worldToPixel(grid, standoffPt.x, standoffPt.y);
      final dx = standoffPt.x - dockPt.x;
      final dy = standoffPt.y - dockPt.y;
      final dockHeading = atan2(dy, dx);
      final standoffHeading = atan2(-dy, -dx);

      // Draw Dock Safety Lock Zone ([-0.35, 0.60] x [-0.70, 0.70] around dock)
      if (!dockEditorMode) {
        final cH = cos(dockHeading);
        final sH = sin(dockHeading);
        Offset relToPx(double xr, double yr) => _worldToPixel(
              grid,
              dockPt.x + xr * cH - yr * sH,
              dockPt.y + xr * sH + yr * cH,
            );
        final zonePath = Path()
          ..moveTo(relToPx(-0.35, -0.70).dx, relToPx(-0.35, -0.70).dy)
          ..lineTo(relToPx(0.60, -0.70).dx, relToPx(0.60, -0.70).dy)
          ..lineTo(relToPx(0.60, 0.70).dx, relToPx(0.60, 0.70).dy)
          ..lineTo(relToPx(-0.35, 0.70).dx, relToPx(-0.35, 0.70).dy)
          ..close();
        canvas.drawPath(
          zonePath,
          Paint()
            ..color = const Color(0xFFF97316).withValues(alpha: 0.14)
            ..style = PaintingStyle.fill,
        );
        canvas.drawPath(
          zonePath,
          Paint()
            ..color = const Color(0xFFEA580C).withValues(alpha: 0.80)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6 * markerScale,
        );
        if (showDockZoneLabels) {
          final labelCenter = relToPx(0.125, 0.0);
          final tp = TextPainter(
            text: TextSpan(
              text: 'DOCK ZONE',
              style: TextStyle(
                color: const Color(0xFFEA580C),
                fontSize: 8.5 * markerScale,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.4,
              ),
            ),
            textDirection: TextDirection.ltr,
          )..layout();
          _paintUpright(canvas, labelCenter, () {
            tp.paint(
              canvas,
              labelCenter - Offset(tp.width / 2, tp.height / 2),
            );
          });
        }
      }

      // Connecting guide line
      final linePaint = Paint()
        ..color = AppColors.stateDocking.withValues(alpha: 0.70)
        ..strokeWidth = 2.0 * markerScale
        ..style = PaintingStyle.stroke;
      canvas.drawLine(dockPixel, standoffPixel, linePaint);

      // Dock Marker (⚡) with orientation pointing towards standoff
      _drawDockStationMarker(canvas, dockPixel, dockHeading,
          isSelected: false, sizeScale: markerScale, showLabel: false);

      // Standoff Marker (🎯) with orientation pointing towards dock
      _drawStandoffPointMarker(canvas, standoffPixel, standoffHeading,
          isSelected: false, sizeScale: markerScale, showLabel: false);
    }

    // In Fleet Mode (or whenever locations list defines charger docks), render a
    // Dock Zone + Dock + Standoff for every unique charger on the active floor.
    final rawChargerLocs = locations.where((loc) {
      final t = (loc['type'] as String? ?? '').toLowerCase();
      final n = (loc['name'] as String? ?? '').toLowerCase();
      if (t == 'standoff' || n.contains('standoff')) return false;
      return loc['isCharger'] == true || t == 'charger';
    }).toList();

    final chargerLocs = <Map<String, dynamic>>[];
    for (final loc in rawChargerLocs) {
      final lx = (loc['x'] as num?)?.toDouble();
      final ly = (loc['y'] as num?)?.toDouble();
      if (lx == null || ly == null) continue;
      final duplicate = chargerLocs.any((existing) {
        final ex = (existing['x'] as num).toDouble();
        final ey = (existing['y'] as num).toDouble();
        final dx = ex - lx;
        final dy = ey - ly;
        return (dx * dx + dy * dy) < (0.15 * 0.15);
      });
      if (!duplicate) chargerLocs.add(loc);
    }

    if (chargerLocs.isNotEmpty) {
      for (final loc in chargerLocs) {
        final lx = (loc['x'] as num?)?.toDouble();
        final ly = (loc['y'] as num?)?.toDouble();
        if (lx == null || ly == null) continue;
        final name = (loc['name'] as String? ?? '').trim();
        var sx = (loc['standoffX'] as num?)?.toDouble();
        var sy = (loc['standoffY'] as num?)?.toDouble();
        if (sx == null || sy == null) {
          // Try matching "<name>_standoff" or nearest dock standoff within 1.5m.
          final expectedSo = '${name.toLowerCase()}_standoff';
          double bestD2 = 1.5 * 1.5;
          for (final other in locations) {
            final oname = (other['name'] as String? ?? '').trim().toLowerCase();
            final otype = (other['type'] as String? ?? '').toLowerCase();
            final isSo = otype == 'standoff' ||
                oname.endsWith('_standoff') ||
                (oname.contains('standoff') && oname.contains('dock'));
            if (!isSo) continue;
            final ox = (other['x'] as num?)?.toDouble();
            final oy = (other['y'] as num?)?.toDouble();
            if (ox == null || oy == null) continue;
            if (name.isNotEmpty && oname == expectedSo) {
              sx = ox;
              sy = oy;
              break;
            }
            final dx = ox - lx;
            final dy = oy - ly;
            final d2 = dx * dx + dy * dy;
            if (d2 < bestD2) {
              bestD2 = d2;
              sx = ox;
              sy = oy;
            }
          }
        }
        final yaw = (loc['theta'] as num?)?.toDouble() ?? 0.0;
        final standoffPt = (sx != null && sy != null)
            ? (x: sx, y: sy)
            : (x: lx + 0.70 * cos(yaw), y: ly + 0.70 * sin(yaw));
        drawDockAndZone((x: lx, y: ly), standoffPt);
      }
    } else if (dockPose != null) {
      final dock = dockPose!;
      // Resolve standoff pose: either explicit override, or from "Dock Standoff" location, or 0.70m forward along dock heading
      ({double x, double y, double theta})? effectiveStandoff = standoffPose;
      if (effectiveStandoff == null) {
        for (final loc in locations) {
          final name = loc['name'] as String?;
          if (name == 'Dock Standoff') {
            final x = (loc['x'] as num?)?.toDouble();
            final y = (loc['y'] as num?)?.toDouble();
            final theta = (loc['theta'] as num?)?.toDouble() ?? 0.0;
            if (x != null && y != null) {
              effectiveStandoff = (x: x, y: y, theta: theta);
              break;
            }
          }
        }
      }
      if (effectiveStandoff == null) {
        final dockYaw = _yawOf(dock.pose.orientation);
        effectiveStandoff = (
          x: dock.pose.position.x + 0.70 * cos(dockYaw),
          y: dock.pose.position.y + 0.70 * sin(dockYaw),
          theta: dockYaw,
        );
      }
      drawDockAndZone(
        (x: dock.pose.position.x, y: dock.pose.position.y),
        (x: effectiveStandoff.x, y: effectiveStandoff.y),
      );
    }

    final p = pose;
    if (fleetRobots != null && fleetRobots!.isNotEmpty) {
      for (final robot in fleetRobots!) {
        if (robot.x == null || robot.y == null) continue;
        final center = _worldToPixel(grid, robot.x!, robot.y!);
        final yaw = robot.yaw ?? 0.0;
        final isSelected = robot.id == selectedFleetRobotId;
        final Color color = isSelected
            ? const Color(0xFF2563EB) // Bright Indigo / Blue
            : (robot.isCharging
                ? const Color(0xFF10B981) // Emerald Green
                : (robot.isActive
                    ? const Color(0xFF0284C7) // Sky Blue
                    : const Color(0xFF64748B))); // Slate Gray

        _drawRobotFootprint(
          canvas,
          center,
          yaw,
          grid.info.resolution,
          color: color,
          radiusMeters: robot.footprintRadius,
          polygon: robot.footprintPolygon,
        );
        _drawRobotMarker(
          canvas,
          center,
          yaw,
          color,
          sizeScale: markerScale * (isSelected ? 1.25 : 1.0),
        );

        // Draw robot name label with battery percentage above marker
        if (showRobotLabels) {
          final label = robot.batteryPercent != null
              ? '${robot.name} (${robot.batteryPercent!.toInt()}%)'
              : robot.name;
          _drawPinLabel(canvas, center, label, sizeScale: markerScale);
        }
      }
    } else if (p != null) {
      final center =
          _worldToPixel(grid, p.pose.pose.position.x, p.pose.pose.position.y);
      final yaw = _yawOf(p.pose.pose.orientation);
      _drawRobotFootprint(canvas, center, yaw, grid.info.resolution);
      _drawRobotMarker(canvas, center, yaw, AppColors.primary,
          sizeScale: markerScale);
    }

    final draft = draftPixel;
    if (draft != null) {
      _drawRobotFootprint(canvas, draft, draftYaw, grid.info.resolution,
          color: draftMarkerColor ?? AppColors.accent);
      _drawPickerMarker(
          canvas, draft, draftYaw, draftMarkerColor ?? AppColors.accent,
          sizeScale: markerScale);
    }

    final s = scan;
    if (s != null) _drawLaserScan(canvas, s);

    if (dockEditorMode) {
      _drawDockEditor(canvas);
    }
  }

  void _drawZones(Canvas canvas) {
    final resolution = grid.info.resolution;
    if (resolution <= 0) return;

    // Deduplicate: if both a traffic_lane_ zone and a non-prefixed preferred
    // lane zone exist with the same name, keep only the traffic_lane_ version.
    final trafficLaneNames = <String>{};
    for (final z in zones) {
      if (z.id.startsWith('traffic_lane_') && z.type == ZoneType.preferredLane) {
        trafficLaneNames.add(z.name);
      }
    }
    final deduped = zones.where((z) {
      if (z.type == ZoneType.preferredLane &&
          !z.id.startsWith('traffic_lane_') &&
          trafficLaneNames.contains(z.name)) {
        return false; // skip duplicate non-prefixed version
      }
      return true;
    }).toList();

    for (final zone in deduped) {
      if (zone.points.length < 3) continue;
      final isSelected = zone.id == selectedZoneId;
      final pts =
          zone.points.map((p) => _worldToPixel(grid, p.dx, p.dy)).toList();

      final path = Path()..moveTo(pts[0].dx, pts[0].dy);
      for (int i = 1; i < pts.length; i++) {
        path.lineTo(pts[i].dx, pts[i].dy);
      }
      path.close();

      // Preferred lanes render as traffic-lane lines only (no filled polygon zone)
      final isPreferredLane = zone.type == ZoneType.preferredLane;

      if (!isPreferredLane) {
        // Translucent fill (non-lane zones only)
        final fillPaint = Paint()
          ..color = zone.color.withValues(alpha: isSelected ? 0.32 : 0.18)
          ..style = PaintingStyle.fill;
        canvas.drawPath(path, fillPaint);

        // Striped diagonal lines for restricted / keep-out areas (hazard safety pattern)
        if (zone.type == ZoneType.restricted) {
          canvas.save();
          canvas.clipPath(path);
          final bounds = path.getBounds();
          final stripePaint = Paint()
            ..color = zone.color.withValues(alpha: isSelected ? 0.55 : 0.35)
            ..style = PaintingStyle.stroke
            ..strokeWidth = (isSelected ? 2.2 : 1.6) * markerScale;
          final step = (14.0 * markerScale).clamp(4.0, 50.0);
          final h = bounds.height > 0 ? bounds.height : 1.0;
          for (double d = -h; d <= bounds.width + h; d += step) {
            canvas.drawLine(
              Offset(bounds.left + d, bounds.bottom),
              Offset(bounds.left + d + h, bounds.top),
              stripePaint,
            );
          }
          canvas.restore();
        }

        // Boundary stroke (non-lane zones only)
        final strokePaint = Paint()
          ..color = zone.color.withValues(alpha: isSelected ? 0.95 : 0.75)
          ..strokeWidth = (isSelected ? 2.5 : 1.5) * markerScale
          ..style = PaintingStyle.stroke;
        canvas.drawPath(path, strokePaint);
      }

      // Directional centerline & guide markings for Preferred Lane (Open-RMF Site style)
      if (isPreferredLane && zone.isCorridorLane) {
        final cl = zone.laneCenterline;
        final clPx = cl.map((p) => _worldToPixel(grid, p.dx, p.dy)).toList();

        final centerLinePaint = Paint()
          ..color = const Color(0xFF10B981).withValues(alpha: isSelected ? 0.95 : 0.85) // Open-RMF Emerald Green
          ..strokeWidth = 2.4 * markerScale
          ..style = PaintingStyle.stroke;

        // Draw dashed centerline along each segment
        final dashLen = 8.0 * markerScale;
        final gapLen = 6.0 * markerScale;

        for (int i = 0; i < clPx.length - 1; i++) {
          final p1 = clPx[i];
          final p2 = clPx[i + 1];
          final diff = p2 - p1;
          final totalDist = diff.distance;
          if (totalDist > 6.0 * markerScale) {
            final dir = diff / totalDist;
            double dist = 0.0;
            while (dist < totalDist - 8.0 * markerScale) {
              final startD = p1 + dir * dist;
              final endD = p1 +
                  dir * (dist + dashLen).clamp(0.0, totalDist - 8.0 * markerScale);
              canvas.drawLine(startD, endD, centerLinePaint);
              dist += dashLen + gapLen;
            }

            // Draw Open-RMF chevron arrow head on each segment
            final arrowLen = 9.0 * markerScale;
            final norm = Offset(-dir.dy, dir.dx) * (4.5 * markerScale);
            final arrowTip = p1 + dir * (totalDist * 0.7);
            final arrowBase = arrowTip - dir * arrowLen;
            final arrowPath = Path()
              ..moveTo(arrowTip.dx, arrowTip.dy)
              ..lineTo(arrowBase.dx + norm.dx, arrowBase.dy + norm.dy)
              ..lineTo(arrowTip.dx - dir.dx * (arrowLen * 0.6), arrowTip.dy - dir.dy * (arrowLen * 0.6))
              ..lineTo(arrowBase.dx - norm.dx, arrowBase.dy - norm.dy)
              ..close();
            canvas.drawPath(
              arrowPath,
              Paint()
                ..color = const Color(0xFF10B981).withValues(alpha: isSelected ? 0.95 : 0.85)
                ..style = PaintingStyle.fill,
            );
          }
        }
      } else if (isPreferredLane && !zone.isCorridorLane) {
        // Preferred lane without centerline data: draw thin lane-style outline
        final laneStrokePaint = Paint()
          ..color = const Color(0xFF10B981).withValues(alpha: isSelected ? 0.90 : 0.70)
          ..strokeWidth = (isSelected ? 2.2 : 1.5) * markerScale
          ..style = PaintingStyle.stroke;
        canvas.drawPath(path, laneStrokePaint);
      }

      // Centroid label badge
      final centroidWorld = zone.centroid;
      final centroidPx =
          _worldToPixel(grid, centroidWorld.dx, centroidWorld.dy);
      final labelText = switch (zone.type) {
        ZoneType.speedLimit =>
          '${zone.name} (${zone.speedLimitMps?.toStringAsFixed(2) ?? '0.3'} m/s)',
        ZoneType.preferredLane when zone.isCorridorLane =>
          '${zone.name} (${zone.laneWidth.toStringAsFixed(1)}m)',
        _ => zone.name,
      };
      _drawPillLabel(canvas, centroidPx, labelText, zone.color,
          sizeScale: markerScale);

      // If in zoneEditorMode and isSelected: draw vertices & edge midpoints
      if (zoneEditorMode && isSelected) {
        if (zone.isCorridorLane) {
          // Preferred Lane: draw handles along the centerline turns!
          final cl = zone.laneCenterline;
          final clPx = cl.map((p) => _worldToPixel(grid, p.dx, p.dy)).toList();

          // Edge midpoint "+" handles on centerline
          for (int i = 0; i < clPx.length - 1; i++) {
            final mid = (clPx[i] + clPx[i + 1]) / 2;
            final radius = 7.0 * markerScale;
            canvas.drawCircle(
                mid, radius, Paint()..color = const Color(0xFF1E293B));
            canvas.drawCircle(
              mid,
              radius,
              Paint()
                ..color = zone.color
                ..style = PaintingStyle.stroke
                ..strokeWidth = 1.4 * markerScale,
            );
            final crossLen = 3.6 * markerScale;
            final crossPaint = Paint()
              ..color = Colors.white
              ..strokeWidth = 1.4 * markerScale
              ..strokeCap = StrokeCap.round;
            canvas.drawLine(
                mid - Offset(crossLen, 0), mid + Offset(crossLen, 0), crossPaint);
            canvas.drawLine(
                mid - Offset(0, crossLen), mid + Offset(0, crossLen), crossPaint);
          }

          // Turn node handles on centerline
          for (int i = 0; i < clPx.length; i++) {
            final pt = clPx[i];
            final isActive = i == activeZoneVertexIndex;
            final radius = (isActive ? 9.5 : 7.5) * markerScale;

            if (isActive) {
              canvas.drawCircle(
                pt,
                radius + 5.0 * markerScale,
                Paint()..color = zone.color.withValues(alpha: 0.35),
              );
            }

            canvas.drawCircle(pt, radius, Paint()..color = Colors.white);
            canvas.drawCircle(
              pt,
              radius,
              Paint()
                ..color = zone.color
                ..style = PaintingStyle.stroke
                ..strokeWidth = (isActive ? 2.8 : 2.0) * markerScale,
            );

            if (isActive) {
              canvas.drawCircle(pt, radius * 0.45, Paint()..color = zone.color);
            } else {
              final tp = TextPainter(
                textDirection: TextDirection.ltr,
                text: TextSpan(
                  text: '${i + 1}',
                  style: TextStyle(
                    fontSize: 9.0 * markerScale,
                    fontWeight: FontWeight.bold,
                    color: Colors.black87,
                  ),
                ),
              )..layout();
              tp.paint(canvas, pt - Offset(tp.width / 2, tp.height / 2));
            }
          }
        } else {
          // Regular polygon zone handles
          for (int i = 0; i < pts.length; i++) {
            final nextIdx = (i + 1) % pts.length;
            final mid = (pts[i] + pts[nextIdx]) / 2;
            final radius = 7.0 * markerScale;

            canvas.drawCircle(
                mid, radius, Paint()..color = const Color(0xFF1E293B));
            canvas.drawCircle(
              mid,
              radius,
              Paint()
                ..color = zone.color
                ..style = PaintingStyle.stroke
                ..strokeWidth = 1.4 * markerScale,
            );
            final crossLen = 3.6 * markerScale;
            final crossPaint = Paint()
              ..color = Colors.white
              ..strokeWidth = 1.4 * markerScale
              ..strokeCap = StrokeCap.round;
            canvas.drawLine(
                mid - Offset(crossLen, 0), mid + Offset(crossLen, 0), crossPaint);
            canvas.drawLine(
                mid - Offset(0, crossLen), mid + Offset(0, crossLen), crossPaint);
          }

          for (int i = 0; i < pts.length; i++) {
            final pt = pts[i];
            final isActive = i == activeZoneVertexIndex;
            final radius = (isActive ? 9.5 : 7.5) * markerScale;

            if (isActive) {
              canvas.drawCircle(
                pt,
                radius + 5.0 * markerScale,
                Paint()..color = zone.color.withValues(alpha: 0.35),
              );
            }

            canvas.drawCircle(pt, radius, Paint()..color = Colors.white);
            canvas.drawCircle(
              pt,
              radius,
              Paint()
                ..color = zone.color
                ..style = PaintingStyle.stroke
                ..strokeWidth = (isActive ? 2.8 : 2.0) * markerScale,
            );

            if (isActive) {
              canvas.drawCircle(pt, radius * 0.45, Paint()..color = zone.color);
            } else {
              final tp = TextPainter(
                textDirection: TextDirection.ltr,
                text: TextSpan(
                  text: '${i + 1}',
                  style: TextStyle(
                    fontSize: 9.0 * markerScale,
                    fontWeight: FontWeight.bold,
                    color: Colors.black87,
                  ),
                ),
              )..layout();
              tp.paint(canvas, pt - Offset(tp.width / 2, tp.height / 2));
            }
          }
        }
      }
    }
  }

  static double _pointToSegmentDist(
    Offset p,
    Offset a,
    Offset b,
  ) {
    final ab = b - a;
    final len2 = ab.dx * ab.dx + ab.dy * ab.dy;
    if (len2 < 1e-6) return (p - a).distance;
    final t = (((p.dx - a.dx) * ab.dx + (p.dy - a.dy) * ab.dy) / len2)
        .clamp(0.0, 1.0);
    final proj = Offset(a.dx + t * ab.dx, a.dy + t * ab.dy);
    return (p - proj).distance;
  }

  static Color _colorForRobot(String nameOrId) {
    const palette = <Color>[
      Color(0xFF2563EB), // Blue (mini_1)
      Color(0xFF10B981), // Emerald (mini_2)
      Color(0xFF8B5CF6), // Violet (mini_3)
      Color(0xFFF59E0B), // Amber (mini_4)
      Color(0xFFEC4899), // Pink
      Color(0xFF06B6D4), // Cyan
    ];
    final m = RegExp(r'(\d+)$').firstMatch(nameOrId);
    if (m != null) {
      final idx = int.tryParse(m.group(1)!) ?? 1;
      return palette[(idx - 1).abs() % palette.length];
    }
    return palette[nameOrId.hashCode.abs() % palette.length];
  }

  void _drawRoadNetwork(Canvas canvas) {
    final rn = roadNetwork;
    if (rn == null || rn.nodes.isEmpty) return;
    final nMap = rn.nodeMap;

    // Identify active road-network segments & crossing nodes per robot,
    // colored distinctly for each robot.
    final activeEdgeColors = <int, Color>{};
    final activeNodeColors = <int, Color>{};
    final activeRobots = <({Offset pos, Color color})>[];
    if (fleetRobots != null && fleetRobots!.isNotEmpty) {
      for (final r in fleetRobots!) {
        if (r.x == null || r.y == null) continue;
        final isTaskActive = activeFleetRobotNames.contains(r.name) ||
            activeFleetRobotNames.contains(r.id);
        if (isTaskActive) {
          activeRobots.add((
            pos: Offset(r.x!, r.y!),
            color: _colorForRobot(r.name.isNotEmpty ? r.name : r.id),
          ));
        }
      }
    } else if (pose != null && path != null && path!.poses.isNotEmpty) {
      activeRobots.add((
        pos: Offset(pose!.pose.pose.position.x, pose!.pose.pose.position.y),
        color: const Color(0xFF0EA5E9),
      ));
    }

    for (final ar in activeRobots) {
      RoadEdge? bestEdge;
      double bestDist = 0.75; // meters
      for (final edge in rn.edges) {
        final start = nMap[edge.startId];
        final end = nMap[edge.endId];
        if (start == null || end == null) continue;
        final d = _pointToSegmentDist(
          ar.pos,
          Offset(start.x, start.y),
          Offset(end.x, end.y),
        );
        if (d < bestDist) {
          bestDist = d;
          bestEdge = edge;
        }
      }
      if (bestEdge != null) {
        activeEdgeColors[bestEdge.id] = ar.color;
        activeNodeColors[bestEdge.startId] = ar.color;
        activeNodeColors[bestEdge.endId] = ar.color;
      }
    }

    // 1. Draw Edges
    for (final edge in rn.edges) {
      final start = nMap[edge.startId];
      final end = nMap[edge.endId];
      if (start == null || end == null) continue;

      final p1 = _worldToPixel(grid, start.x, start.y);
      final p2 = _worldToPixel(grid, end.x, end.y);
      final isEdgeSelected = edge.id == selectedRoadEdgeId;
      final activeColor = activeEdgeColors[edge.id];
      final isEdgeActive = activeColor != null;

      if (isEdgeActive) {
        canvas.drawLine(
          p1,
          p2,
          Paint()
            ..color = activeColor.withValues(alpha: 0.30)
            ..strokeWidth = 9.0 * markerScale
            ..strokeCap = StrokeCap.round
            ..style = PaintingStyle.stroke,
        );
      }

      final edgeColor = isEdgeSelected
          ? const Color(0xFFF59E0B)
          : (activeColor ?? const Color(0xFF10B981));
      final edgePaint = Paint()
        ..color = edgeColor
        ..strokeWidth =
            (isEdgeSelected || isEdgeActive ? 3.8 : 2.2) * markerScale
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;

      canvas.drawLine(p1, p2, edgePaint);

      // Arrow along edge
      final diff = p2 - p1;
      final dist = diff.distance;
      if (dist > 18.0 * markerScale) {
        final dir = diff / dist;
        final mid = p1 + diff * 0.5;
        _drawEdgeArrow(canvas, mid, dir, edgePaint.color, markerScale);
        if (edge.bidirectional && dist > 36.0 * markerScale) {
          final revMid = p1 + diff * 0.32;
          _drawEdgeArrow(canvas, revMid, -dir, edgePaint.color, markerScale);
        }
      }

      // Speed limit badge if defined
      if (edge.speedLimit != null) {
        final mid = p1 + diff * 0.5;
        final normal = Offset(-diff.dy, diff.dx) / (dist > 0 ? dist : 1.0);
        final tagPos = mid + normal * (8.0 * markerScale);
        _drawSmallBadge(canvas, tagPos, '${edge.speedLimit!.toStringAsFixed(1)}m/s', markerScale);
      }
    }

    // 2. Draw Nodes
    for (final node in rn.nodes) {
      final pos = _worldToPixel(grid, node.x, node.y);
      final isNodeSelected = node.id == selectedRoadNodeId;
      final activeNodeColor = activeNodeColors[node.id];
      final isNodeActive = activeNodeColor != null;
      final radius = (isNodeSelected || isNodeActive ? 9.5 : 7.5) * markerScale;

      // Glow / outer halo if selected or active crossing
      if (isNodeSelected || isNodeActive) {
        canvas.drawCircle(
          pos,
          radius + 4.5 * markerScale,
          Paint()
            ..color = (isNodeSelected
                    ? const Color(0xFFF59E0B)
                    : activeNodeColor!)
                .withValues(alpha: 0.42),
        );
      }

      // Outer border circle
      final outerPaint = Paint()
        ..color = isNodeSelected
            ? const Color(0xFFF59E0B)
            : (activeNodeColor ?? const Color(0xFF10B981))
        ..style = PaintingStyle.fill;
      canvas.drawCircle(pos, radius + 1.8 * markerScale, outerPaint);

      // Dark fill
      final innerPaint = Paint()
        ..color = isDark ? const Color(0xFF0F172A) : Colors.white
        ..style = PaintingStyle.fill;
      canvas.drawCircle(pos, radius, innerPaint);

      _paintUpright(canvas, pos, () {
        // Node ID
        final tp = TextPainter(
          text: TextSpan(
            text: '${node.id}',
            style: TextStyle(
              color: isDark ? Colors.white : Colors.black87,
              fontSize: (radius * 1.05).clamp(6.0, 14.0),
              fontWeight: FontWeight.bold,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(canvas, pos - Offset(tp.width / 2, tp.height / 2));

        // Node label
        if (node.name.isNotEmpty && node.name != 'Node ${node.id}') {
          final labelTp = TextPainter(
            text: TextSpan(
              text: node.name,
              style: TextStyle(
                color: isDark ? Colors.white : Colors.black87,
                fontSize: (7.5 * markerScale).clamp(6.0, 9.5),
                fontWeight: isNodeSelected ? FontWeight.w700 : FontWeight.w500,
                backgroundColor: isDark
                    ? Colors.black.withValues(alpha: 0.65)
                    : Colors.white.withValues(alpha: 0.8),
              ),
            ),
            textDirection: TextDirection.ltr,
          )..layout();
          labelTp.paint(canvas, Offset(pos.dx - labelTp.width / 2, pos.dy + radius + 3.0 * markerScale));
        }
      });
    }
  }

  void _drawEdgeArrow(Canvas canvas, Offset pos, Offset dir, Color color, double scale) {
    final arrowLength = 7.0 * scale;
    final arrowWidth = 3.8 * scale;
    final normal = Offset(-dir.dy, dir.dx);

    final tip = pos + dir * (arrowLength * 0.5);
    final base1 = pos - dir * (arrowLength * 0.5) + normal * arrowWidth;
    final base2 = pos - dir * (arrowLength * 0.5) - normal * arrowWidth;

    final path = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(base1.dx, base1.dy)
      ..lineTo(base2.dx, base2.dy)
      ..close();

    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    canvas.drawPath(path, paint);
  }

  void _drawSmallBadge(Canvas canvas, Offset pos, String text, double scale) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: Colors.white,
          fontSize: (6.5 * scale).clamp(5.0, 8.5),
          fontWeight: FontWeight.w600,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();

    final rrect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: pos, width: tp.width + 4.0 * scale, height: tp.height + 2.5 * scale),
      Radius.circular(2.5 * scale),
    );
    final bgPaint = Paint()..color = const Color(0xFF1E293B).withValues(alpha: 0.85);
    canvas.drawRRect(rrect, bgPaint);
    tp.paint(canvas, pos - Offset(tp.width / 2, tp.height / 2));
  }

  void _drawLaneDraft(Canvas canvas) {
    final points = List<Offset>.from(laneDraftPoints);
    if (mouseHoverWorld != null) {
      points.add(mouseHoverWorld!);
    }

    if (points.length >= 2) {
      final corridor = MapZone.bufferPolyline(points, laneDraftWidth);
      if (corridor.length >= 4) {
        final corridorPx =
            corridor.map((p) => _worldToPixel(grid, p.dx, p.dy)).toList();
        final path = Path()..moveTo(corridorPx[0].dx, corridorPx[0].dy);
        for (int i = 1; i < corridorPx.length; i++) {
          path.lineTo(corridorPx[i].dx, corridorPx[i].dy);
        }
        path.close();

        canvas.drawPath(
          path,
          Paint()
            ..color = const Color(0xFF3B82F6).withValues(alpha: 0.22)
            ..style = PaintingStyle.fill,
        );

        canvas.drawPath(
          path,
          Paint()
            ..color = const Color(0xFF3B82F6).withValues(alpha: 0.85)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.0 * markerScale,
        );
      }

      // Draw centerline segments and arrows
      final ptsPx = points.map((p) => _worldToPixel(grid, p.dx, p.dy)).toList();
      for (int i = 0; i < ptsPx.length - 1; i++) {
        final p1 = ptsPx[i];
        final p2 = ptsPx[i + 1];
        final isLastPreview = (mouseHoverWorld != null && i == ptsPx.length - 2);

        final linePaint = Paint()
          ..color = const Color(0xFF3B82F6).withValues(alpha: isLastPreview ? 0.70 : 0.95)
          ..strokeWidth = 2.2 * markerScale
          ..style = PaintingStyle.stroke;

        canvas.drawLine(p1, p2, linePaint);

        final diff = p2 - p1;
        final dist = diff.distance;
        if (dist > 15.0 * markerScale) {
          final dir = diff / dist;
          final arrowLen = 9.0 * markerScale;
          final norm = Offset(-dir.dy, dir.dx) * (4.5 * markerScale);
          final mid = (p1 + p2) / 2;
          final arrowPath = Path()
            ..moveTo(mid.dx + dir.dx * arrowLen * 0.5, mid.dy + dir.dy * arrowLen * 0.5)
            ..lineTo(mid.dx - dir.dx * arrowLen * 0.5 + norm.dx, mid.dy - dir.dy * arrowLen * 0.5 + norm.dy)
            ..lineTo(mid.dx - dir.dx * arrowLen * 0.5 - norm.dx, mid.dy - dir.dy * arrowLen * 0.5 - norm.dy)
            ..close();
          canvas.drawPath(
            arrowPath,
            Paint()
              ..color = const Color(0xFF3B82F6).withValues(alpha: isLastPreview ? 0.70 : 0.95)
              ..style = PaintingStyle.fill,
          );
        }
      }
    }

    // Draw placed nodes
    for (int i = 0; i < laneDraftPoints.length; i++) {
      final pt = laneDraftPoints[i];
      final ptPx = _worldToPixel(grid, pt.dx, pt.dy);
      final radius = 9.0 * markerScale;

      canvas.drawCircle(
        ptPx,
        radius + 4.0 * markerScale,
        Paint()..color = const Color(0xFF3B82F6).withValues(alpha: 0.30),
      );
      canvas.drawCircle(ptPx, radius, Paint()..color = Colors.white);
      canvas.drawCircle(
        ptPx,
        radius,
        Paint()
          ..color = const Color(0xFF3B82F6)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.4 * markerScale,
      );

      final tp = TextPainter(
        textDirection: TextDirection.ltr,
        text: TextSpan(
          text: '${i + 1}',
          style: TextStyle(
            fontSize: 9.5 * markerScale,
            fontWeight: FontWeight.bold,
            color: const Color(0xFF1E3A8A),
          ),
        ),
      )..layout();
      tp.paint(canvas, ptPx - Offset(tp.width / 2, tp.height / 2));
    }

    // Draw hover cursor guide
    if (mouseHoverWorld != null) {
      final hPx = _worldToPixel(grid, mouseHoverWorld!.dx, mouseHoverWorld!.dy);
      canvas.drawCircle(
        hPx,
        6.0 * markerScale,
        Paint()..color = const Color(0xFF3B82F6).withValues(alpha: 0.6),
      );
      canvas.drawCircle(
        hPx,
        2.5 * markerScale,
        Paint()..color = Colors.white,
      );

      if (laneDraftPoints.isNotEmpty) {
        final last = laneDraftPoints.last;
        final distMeters = (mouseHoverWorld! - last).distance;
        final label = '${distMeters.toStringAsFixed(2)} m';
        final tagOffset = hPx + Offset(14.0 * markerScale, -14.0 * markerScale);
        _drawPillLabel(canvas, tagOffset, label, const Color(0xFF3B82F6),
            sizeScale: markerScale * 0.9);
      }
    }
  }

  void _drawLaserScan(Canvas canvas, sensor_msgs.LaserScan s) {

    final p = pose;
    if (p == null) return;
    final robotX = p.pose.pose.position.x;
    final robotY = p.pose.pose.position.y;
    final robotYaw = _yawOf(p.pose.pose.orientation);

    // RPLiDAR physical mount offset along forward axis
    final lidarX = robotX + 0.0325 * cos(robotYaw);
    final lidarY = robotY + 0.0325 * sin(robotYaw);

    final dotRadius = 1.6 * markerScale;
    final paint = Paint()
      ..color = const Color(0xFFFF2B3C).withValues(alpha: 0.90)
      ..style = PaintingStyle.fill;

    final len = s.ranges.length;
    for (var i = 0; i < len; i++) {
      final r = s.ranges[i];
      if (r.isNaN || r.isInfinite || r < s.range_min || r > s.range_max) {
        continue;
      }
      final beamAngle = s.angle_min + i * s.angle_increment;
      final worldAngle = robotYaw + beamAngle;
      final wx = lidarX + r * cos(worldAngle);
      final wy = lidarY + r * sin(worldAngle);
      final px = _worldToPixel(grid, wx, wy);
      canvas.drawCircle(px, dotRadius, paint);
    }
  }

  void _drawDockEditor(Canvas canvas) {
    final dockPt = dockEditorDockPoint;
    final standoffPt = dockEditorStandoffPoint;

    Offset? dockPixel;
    Offset? standoffPixel;
    if (dockPt != null) {
      dockPixel = _worldToPixel(grid, dockPt.x, dockPt.y);
    }
    if (standoffPt != null) {
      standoffPixel = _worldToPixel(grid, standoffPt.x, standoffPt.y);
    }

    if (dockPixel != null && standoffPixel != null && dockPt != null && standoffPt != null) {
      final dx = standoffPt.x - dockPt.x;
      final dy = standoffPt.y - dockPt.y;
      final dist = sqrt(dx * dx + dy * dy);
      final dockHeading = atan2(dy, dx);
      final standoffHeading = atan2(-dy, -dx);

      // Draw Dock Safety Lock Zone ([-0.35, 0.60] x [-0.70, 0.70] around dock)
      if (!dockEditorMode) {
        final cH = cos(dockHeading);
        final sH = sin(dockHeading);
        Offset relToPx(double xr, double yr) => _worldToPixel(
              grid,
              dockPt.x + xr * cH - yr * sH,
              dockPt.y + xr * sH + yr * cH,
            );
        final zonePath = Path()
          ..moveTo(relToPx(-0.35, -0.70).dx, relToPx(-0.35, -0.70).dy)
          ..lineTo(relToPx(0.60, -0.70).dx, relToPx(0.60, -0.70).dy)
          ..lineTo(relToPx(0.60, 0.70).dx, relToPx(0.60, 0.70).dy)
          ..lineTo(relToPx(-0.35, 0.70).dx, relToPx(-0.35, 0.70).dy)
          ..close();
        canvas.drawPath(
          zonePath,
          Paint()
            ..color = const Color(0xFFF97316).withValues(alpha: 0.14)
            ..style = PaintingStyle.fill,
        );
        canvas.drawPath(
          zonePath,
          Paint()
            ..color = const Color(0xFFEA580C).withValues(alpha: 0.80)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6 * markerScale,
        );
        if (showDockZoneLabels) {
          final labelCenter = relToPx(0.125, 0.0);
          final tp = TextPainter(
            text: TextSpan(
              text: 'DOCK ZONE',
              style: TextStyle(
                color: const Color(0xFFEA580C),
                fontSize: 8.5 * markerScale,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.4,
              ),
            ),
            textDirection: TextDirection.ltr,
          )..layout();
          _paintUpright(canvas, labelCenter, () {
            tp.paint(
              canvas,
              labelCenter - Offset(tp.width / 2, tp.height / 2),
            );
          });
        }
      }

      // Connecting guide line
      final linePaint = Paint()
        ..color = AppColors.stateDocking
        ..strokeWidth = 2.5 * markerScale
        ..style = PaintingStyle.stroke;
      canvas.drawLine(dockPixel, standoffPixel, linePaint);

      // Distance badge pill in middle of line
      final midPixel = Offset(
        (dockPixel.dx + standoffPixel.dx) / 2,
        (dockPixel.dy + standoffPixel.dy) / 2,
      );
      final distText = '${(dist * 100).toStringAsFixed(1)} cm (${dist.toStringAsFixed(2)} m)';
      _drawPillLabel(canvas, midPixel, distText, AppColors.stateDocking, sizeScale: markerScale);

      // Dock Marker (⚡) with orientation pointing towards standoff
      _drawDockStationMarker(canvas, dockPixel, dockHeading, isSelected: dockEditorActiveIndex == 0, sizeScale: markerScale);

      // Standoff Marker (🎯) with orientation pointing towards dock
      _drawStandoffPointMarker(canvas, standoffPixel, standoffHeading, isSelected: dockEditorActiveIndex == 1, sizeScale: markerScale);
    } else {
      if (dockPixel != null) {
        _drawDockStationMarker(canvas, dockPixel, 0.0, isSelected: dockEditorActiveIndex == 0, sizeScale: markerScale);
      }
      if (standoffPixel != null) {
        _drawStandoffPointMarker(canvas, standoffPixel, 0.0, isSelected: dockEditorActiveIndex == 1, sizeScale: markerScale);
      }
    }
  }

  void _drawDockStationMarker(Canvas canvas, Offset center, double heading, {required bool isSelected, double sizeScale = 1.0, bool showLabel = true}) {
    final radius = 14 * sizeScale;
    if (isSelected) {
      canvas.drawCircle(center, radius + 8 * sizeScale, Paint()..color = AppColors.stateDocking.withValues(alpha: 0.25));
      canvas.drawCircle(center, radius + 4 * sizeScale, Paint()..color = AppColors.stateDocking.withValues(alpha: 0.45));
    }
    // Directional heading arrow pointing along heading
    final arrowDist = radius + 8 * sizeScale;
    final arrowTip = center + Offset(arrowDist * cos(heading), -arrowDist * sin(heading));
    final arrowLeft = center + Offset((radius + 2 * sizeScale) * cos(heading + 0.5), -(radius + 2 * sizeScale) * sin(heading + 0.5));
    final arrowRight = center + Offset((radius + 2 * sizeScale) * cos(heading - 0.5), -(radius + 2 * sizeScale) * sin(heading - 0.5));
    final arrowPath = Path()..moveTo(arrowTip.dx, arrowTip.dy)..lineTo(arrowLeft.dx, arrowLeft.dy)..lineTo(arrowRight.dx, arrowRight.dy)..close();
    canvas.drawPath(arrowPath, Paint()..color = AppColors.stateDocking);

    _drawPin(canvas, center, AppColors.stateDocking, Icons.ev_station_rounded, sizeScale: sizeScale);
    if (showLabel) {
      _drawPinLabel(canvas, center, 'Dock Station (⚡)', sizeScale: sizeScale);
    }
  }

  void _drawStandoffPointMarker(Canvas canvas, Offset center, double heading, {required bool isSelected, double sizeScale = 1.0, bool showLabel = true}) {
    final radius = 14 * sizeScale;
    if (isSelected) {
      canvas.drawCircle(center, radius + 8 * sizeScale, Paint()..color = AppColors.primary.withValues(alpha: 0.25));
      canvas.drawCircle(center, radius + 4 * sizeScale, Paint()..color = AppColors.primary.withValues(alpha: 0.45));
    }
    // Directional heading arrow pointing along heading
    final arrowDist = radius + 8 * sizeScale;
    final arrowTip = center + Offset(arrowDist * cos(heading), -arrowDist * sin(heading));
    final arrowLeft = center + Offset((radius + 2 * sizeScale) * cos(heading + 0.5), -(radius + 2 * sizeScale) * sin(heading + 0.5));
    final arrowRight = center + Offset((radius + 2 * sizeScale) * cos(heading - 0.5), -(radius + 2 * sizeScale) * sin(heading - 0.5));
    final arrowPath = Path()..moveTo(arrowTip.dx, arrowTip.dy)..lineTo(arrowLeft.dx, arrowLeft.dy)..lineTo(arrowRight.dx, arrowRight.dy)..close();
    canvas.drawPath(arrowPath, Paint()..color = AppColors.primary);

    _drawPin(canvas, center, AppColors.primary, Icons.my_location_rounded, sizeScale: sizeScale);
    if (showLabel) {
      _drawPinLabel(canvas, center, 'Auto Standoff (0.7m 🎯)', sizeScale: sizeScale);
    }
  }

  void _drawPillLabel(Canvas canvas, Offset center, String text, Color color, {double sizeScale = 1.0}) {
    final textPainter = TextPainter(
      textDirection: TextDirection.ltr,
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontSize: 10 * sizeScale,
          fontWeight: FontWeight.bold,
          color: Colors.white,
        ),
      ),
    )..layout();

    final pillWidth = textPainter.width + 12 * sizeScale;
    final pillHeight = textPainter.height + 6 * sizeScale;
    final rect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: center, width: pillWidth, height: pillHeight),
      Radius.circular(pillHeight / 2),
    );
    canvas.drawRRect(rect, Paint()..color = Colors.black.withValues(alpha: 0.85));
    canvas.drawRRect(rect, Paint()..color = color.withValues(alpha: 0.9)..style = PaintingStyle.stroke..strokeWidth = 1.2 * sizeScale);
    textPainter.paint(canvas, center - Offset(textPainter.width / 2, textPainter.height / 2));
  }

  /// [frameTransform] is the rigid transform from this layer's own
  /// publishing frame into `map` — null when the layer is already in
  /// `map` (the global costmap, always) or, for the local costmap, until
  /// the first live `/tf` reading arrives (see [OccupancyGridView]'s class
  /// doc), in which case its frame is optimistically treated as `map`
  /// outright rather than not drawing it at all.
  void _drawCostmapLayer(Canvas canvas, _CostmapLayer layer,
      {_RigidTransform2D? frameTransform}) {
    final costGrid = layer.grid;
    final res = costGrid.info.resolution;
    if (res <= 0) return;
    final ox = costGrid.info.origin.position.x;
    final oy = costGrid.info.origin.position.y;
    final w = costGrid.info.width * res;
    final h = costGrid.info.height * res;

    // A point in the layer's own frame -> the base map's pixel space,
    // composing through frameTransform first when the layer isn't already
    // in `map` (a plain rotate-then-translate — frameTransform carries no
    // scale, matching a rigid TF edge).
    Offset toPixel(double x, double y) {
      final t = frameTransform;
      if (t == null) return _worldToPixel(grid, x, y);
      final c = cos(t.theta), s = sin(t.theta);
      return _worldToPixel(grid, t.x + c * x - s * y, t.y + s * x + c * y);
    }

    // The costmap's own footprint, in the base map's pixel space — not
    // assumed to match the base map's own bounds (the local costmap is a
    // window around the robot, sized/positioned independently). Three
    // corners (not just opposite corners of an axis-aligned box, as when
    // there's no rotation to account for) fully determine the affine
    // mapping from the image's own pixel space into the canvas below,
    // including whatever rotation frameTransform carries.
    final imgW = layer.image.width.toDouble();
    final imgH = layer.image.height.toDouble();
    final topLeft = toPixel(ox, oy + h); // image (0, 0)
    final topRight = toPixel(ox + w, oy + h); // image (imgW, 0)
    final bottomLeft = toPixel(ox, oy); // image (0, imgH)
    final u = (topRight - topLeft) / imgW;
    final v = (bottomLeft - topLeft) / imgH;

    canvas.save();
    canvas.transform((Matrix4.identity()
          ..setEntry(0, 0, u.dx)
          ..setEntry(1, 0, u.dy)
          ..setEntry(0, 1, v.dx)
          ..setEntry(1, 1, v.dy)
          ..setEntry(0, 3, topLeft.dx)
          ..setEntry(1, 3, topLeft.dy))
        .storage);
    canvas.drawImageRect(
      layer.image,
      Rect.fromLTWH(0, 0, imgW, imgH),
      Rect.fromLTWH(0, 0, imgW, imgH),
      Paint()..filterQuality = FilterQuality.low,
    );
    canvas.restore();
  }

  void _drawPath(Canvas canvas) {
    final poses = path?.poses;
    if (poses == null || poses.isEmpty) return;
    final points = poses
        .map((p) => _worldToPixel(grid, p.pose.position.x, p.pose.position.y))
        .toList();
    if (points.isEmpty) return;

    if (points.length == 1) {
      canvas.drawCircle(
        points.first,
        4.0 * markerScale,
        Paint()
          ..color = AppColors.stateExecuting
          ..style = PaintingStyle.fill,
      );
      return;
    }

    final p = pose;
    int closestIdx = -1;
    Offset? robotPixel;

    if (p != null) {
      final rx = p.pose.pose.position.x;
      final ry = p.pose.pose.position.y;
      robotPixel = _worldToPixel(grid, rx, ry);

      // Check distance to goal (last pose)
      final lastPose = poses.last.pose.position;
      final dxGoal = lastPose.x - rx;
      final dyGoal = lastPose.y - ry;
      final distToGoalSq = dxGoal * dxGoal + dyGoal * dyGoal;

      // Find closest point along the path
      double minDistSq = double.infinity;
      for (int i = 0; i < poses.length; i++) {
        final dx = poses[i].pose.position.x - rx;
        final dy = poses[i].pose.position.y - ry;
        final dSq = dx * dx + dy * dy;
        if (dSq < minDistSq) {
          minDistSq = dSq;
          closestIdx = i;
        }
      }

      // If robot is at goal (within 22 cm of the last waypoint and near the end of path),
      // the path is completed — disappear completely!
      if (closestIdx >= poses.length - 2 && distToGoalSq < 0.05) {
        return;
      }

      // If the robot is more than 2.0m away from the path, fall back to drawing full path
      if (minDistSq > 4.0) {
        closestIdx = -1;
      }
    }

    if (closestIdx >= 0 && robotPixel != null) {
      // Always start directly from the live robot marker and draw forward to the goal
      final nextIdx = (closestIdx + 1 < points.length) ? closestIdx + 1 : closestIdx;
      final remainingPath = Path()..moveTo(robotPixel.dx, robotPixel.dy);
      for (int i = nextIdx; i < points.length; i++) {
        remainingPath.lineTo(points[i].dx, points[i].dy);
      }
      canvas.drawPath(
        remainingPath,
        Paint()
          ..color = AppColors.stateExecuting
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.5 * markerScale
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );

      // Destination beacon dot at the goal point
      final goalPt = points.last;
      canvas.drawCircle(
        goalPt,
        4.0 * markerScale,
        Paint()
          ..color = AppColors.stateExecuting
          ..style = PaintingStyle.fill,
      );
      canvas.drawCircle(
        goalPt,
        6.0 * markerScale,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6 * markerScale,
      );
    } else {
      // Fallback: draw full path from start to end
      final linePath = Path()..moveTo(points.first.dx, points.first.dy);
      for (final pt in points.skip(1)) {
        linePath.lineTo(pt.dx, pt.dy);
      }
      canvas.drawPath(
        linePath,
        Paint()
          ..color = AppColors.stateExecuting
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.0 * markerScale
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );

      final goalPt = points.last;
      canvas.drawCircle(
        goalPt,
        4.0 * markerScale,
        Paint()
          ..color = AppColors.stateExecuting
          ..style = PaintingStyle.fill,
      );
    }
  }

  /// A straight-line, dashed connector between [locations] in list order —
  /// a mission's own planned route (the order its steps visit them in), not
  /// the live `/plan` [_drawPath] draws (nav2's actual planned trajectory
  /// between two poses, curved around obstacles). Dashed and in the pins'
  /// own color specifically so it reads as "the sequence these are visited
  /// in", not mistaken for a real drivable path the robot will follow.
  void _drawWaypointRoute(Canvas canvas) {
    final points = <Offset>[];
    for (final loc in locations) {
      if (loc['x'] is! num || loc['y'] is! num) continue;
      points.add(_worldToPixel(
          grid, (loc['x'] as num).toDouble(), (loc['y'] as num).toDouble()));
    }
    if (points.length < 2) return;
    final paint = Paint()
      ..color = AppColors.primary.withValues(alpha: 0.6)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    const dashLen = 6.0;
    const gapLen = 5.0;
    for (var i = 0; i < points.length - 1; i++) {
      final start = points[i];
      final end = points[i + 1];
      final segment = end - start;
      final length = segment.distance;
      if (length < 1e-6) continue;
      final direction = segment / length;
      var travelled = 0.0;
      while (travelled < length) {
        final dashEnd = min(travelled + dashLen, length);
        canvas.drawLine(
          start + direction * travelled,
          start + direction * dashEnd,
          paint,
        );
        travelled = dashEnd + gapLen;
      }
    }
  }

  /// Draws a circular boundary ring around the robot representing its true physical
  /// chassis footprint (e.g. 30 cm diameter = 0.15m radius), calculated dynamically
  /// from the occupancy grid's [resolution] (meters per pixel) in both SLAM and Navigation modes.
  void _drawRobotFootprint(
    Canvas canvas,
    Offset center,
    double yaw,
    double resolution, {
    Color? color,
    double? radiusMeters,
    List<List<double>>? polygon,
  }) {
    if (resolution <= 0) return;
    final radiusPx = (radiusMeters ?? robotRadius) / resolution;
    if (radiusPx <= 0) return;

    final baseColor = color ?? AppColors.primary;

    // If a physical chassis polygon is provided, render oriented polygon + halo circle.
    if (polygon != null && polygon.length >= 3) {
      final cosY = cos(-yaw);
      final sinY = sin(-yaw);
      final path = Path();
      for (int i = 0; i < polygon.length; i++) {
        final px = polygon[i][0] / resolution;
        final py = -polygon[i][1] / resolution; // screen Y down vs ROS Y up
        final rx = center.dx + (px * cosY - py * sinY);
        final ry = center.dy + (px * sinY + py * cosY);
        if (i == 0) {
          path.moveTo(rx, ry);
        } else {
          path.lineTo(rx, ry);
        }
      }
      path.close();
      canvas.drawPath(
        path,
        Paint()
          ..color = baseColor.withValues(alpha: 0.16)
          ..style = PaintingStyle.fill,
      );
      canvas.drawPath(
        path,
        Paint()
          ..color = baseColor.withValues(alpha: 0.90)
          ..style = PaintingStyle.stroke
          ..strokeWidth = (1.5 * markerScale).clamp(0.8, 3.2),
      );
    }

    // 1. Semi-transparent body fill representing physical robot footprint area
    final fillPaint = Paint()
      ..color = baseColor.withValues(alpha: 0.12)
      ..style = PaintingStyle.fill;
    canvas.drawCircle(center, radiusPx, fillPaint);

    // 2. High-contrast physical perimeter boundary ring
    final strokeW = (1.5 * markerScale).clamp(0.8, 3.2);
    final strokePaint = Paint()
      ..color = baseColor.withValues(alpha: 0.88)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeW;
    canvas.drawCircle(center, radiusPx, strokePaint);

    // 3. Crisp white halo ring for visibility over dark/light map backgrounds
    final haloPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.35)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeW * 0.6;
    canvas.drawCircle(center, radiusPx + strokeW * 0.75, haloPaint);

    // 4. Forward orientation tick on the physical chassis perimeter
    final tickLen = 4.0 * markerScale;
    final cYaw = cos(yaw);
    final sYaw = sin(yaw);
    final tickStart = center + Offset((radiusPx - tickLen) * cYaw, -(radiusPx - tickLen) * sYaw);
    final tickEnd = center + Offset((radiusPx + tickLen) * cYaw, -(radiusPx + tickLen) * sYaw);
    final tickPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeW * 1.4
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(tickStart, tickEnd, tickPaint);
  }

  /// A dot-plus-direction-cone marker — the same visual language a phone's
  /// "you are here, facing this way" map marker uses, which reads at a
  /// glance far more clearly than a thin line ever did. A white halo under
  /// the dot keeps it visible against both the pale "free space" and the
  /// darker "occupied" regions of the map underneath.
  /// A high-visibility robot marker with a crisp chassis circle, a wide
  /// directional cone, and a prominent forward-pointing arrow chevron that
  /// scales consistently with [sizeScale] so it never disappears when zoomed in.
  void _drawRobotMarker(
    Canvas canvas,
    Offset center,
    double yaw,
    Color color, {
    double dotRadius = _draftDotRadius,
    double coneRadius = _draftConeRadius,
    double sizeScale = 1.0,
  }) {
    final r = dotRadius * sizeScale;
    final strokeW = 2.0 * sizeScale;

    // 1. Soft wide orientation field / headlight cone
    final coneR = coneRadius * sizeScale;
    const coneHalfAngle = 0.52; // ~30° spread
    const segments = 16;
    final conePath = Path()..moveTo(center.dx, center.dy);
    for (var i = 0; i <= segments; i++) {
      final t = -coneHalfAngle + (2 * coneHalfAngle) * (i / segments);
      final angle = yaw + t;
      conePath.lineTo(
          center.dx + coneR * cos(angle), center.dy - coneR * sin(angle));
    }
    conePath.close();
    canvas.drawPath(conePath, Paint()..color = color.withValues(alpha: 0.25));

    // 2. Chassis outer shadow ring
    canvas.drawCircle(
      center,
      r + 2.5 * sizeScale,
      Paint()..color = Colors.black.withValues(alpha: 0.35),
    );

    // 3. Robot chassis body disc
    canvas.drawCircle(center, r, Paint()..color = color);
    canvas.drawCircle(
      center,
      r,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW,
    );

    // 4. Prominent, high-contrast forward-pointing arrow chevron
    // Extends past the front edge of the robot circle along yaw.
    final arrowTipDist = r + 8.0 * sizeScale;
    final arrowBaseDist = r * 0.15;
    final arrowWingDist = r * 0.95;
    const arrowWingAngle = 0.70;

    final tip = center +
        Offset(arrowTipDist * cos(yaw), -arrowTipDist * sin(yaw));
    final leftWing = center +
        Offset(arrowWingDist * cos(yaw + arrowWingAngle),
            -arrowWingDist * sin(yaw + arrowWingAngle));
    final rightWing = center +
        Offset(arrowWingDist * cos(yaw - arrowWingAngle),
            -arrowWingDist * sin(yaw - arrowWingAngle));
    final base = center +
        Offset(arrowBaseDist * cos(yaw), -arrowBaseDist * sin(yaw));

    final arrowPath = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(leftWing.dx, leftWing.dy)
      ..lineTo(base.dx, base.dy)
      ..lineTo(rightWing.dx, rightWing.dy)
      ..close();

    // Dark stroke outline around arrow for maximum legibility against any background
    canvas.drawPath(
      arrowPath,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.5)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0 * sizeScale,
    );

    // Solid bright white pointer arrow
    canvas.drawPath(arrowPath, Paint()..color = Colors.white);

    // Center pivot core
    canvas.drawCircle(center, 2.5 * sizeScale, Paint()..color = Colors.white);
  }

  /// Location picker marker: uses the robot marker design (chassis disc,
  /// shock ring, prominent direction chevron arrow, center core), with an
  /// anchor tether line tied from the marker center out to the rotation handle.
  void _drawPickerMarker(
    Canvas canvas,
    Offset center,
    double yaw,
    Color color, {
    double sizeScale = 1.0,
  }) {
    final r = 12.0 * sizeScale;
    final strokeW = 2.0 * sizeScale;
    final anchorDist = 58.0 * sizeScale;
    final anchorPoint =
        center + Offset(anchorDist * cos(yaw), -anchorDist * sin(yaw));

    // 1. Anchor tether line tied from the marker to the rotation anchor node
    canvas.drawLine(
      center,
      anchorPoint,
      Paint()
        ..color = color.withValues(alpha: 0.75)
        ..strokeWidth = 1.6 * sizeScale
        ..style = PaintingStyle.stroke,
    );

    // Anchor node base ring tied at the tip
    canvas.drawCircle(
      anchorPoint,
      2.5 * sizeScale,
      Paint()
        ..color = color.withValues(alpha: 0.25)
        ..style = PaintingStyle.fill,
    );
    canvas.drawCircle(
      anchorPoint,
      1.5 * sizeScale,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.9 * sizeScale,
    );

    // 2. Robot-style Chassis Body Marker
    // Soft outer shadow / glow
    canvas.drawCircle(
      center,
      r + 3.0 * sizeScale,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.25)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
    );

    // Translucent outer shock ring
    canvas.drawCircle(
      center,
      r + 1.5 * sizeScale,
      Paint()
        ..color = color.withValues(alpha: 0.40)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0 * sizeScale,
    );

    // Robot chassis body disc
    canvas.drawCircle(center, r, Paint()..color = color);
    canvas.drawCircle(
      center,
      r,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW,
    );

    // 3. Prominent forward-pointing arrow chevron on the robot chassis body
    final arrowTipDist = r + 8.0 * sizeScale;
    final arrowBaseDist = r * 0.15;
    final arrowWingDist = r * 0.95;
    const arrowWingAngle = 0.70;

    final tip = center +
        Offset(arrowTipDist * cos(yaw), -arrowTipDist * sin(yaw));
    final leftWing = center +
        Offset(arrowWingDist * cos(yaw + arrowWingAngle),
            -arrowWingDist * sin(yaw + arrowWingAngle));
    final rightWing = center +
        Offset(arrowWingDist * cos(yaw - arrowWingAngle),
            -arrowWingDist * sin(yaw - arrowWingAngle));
    final base = center +
        Offset(arrowBaseDist * cos(yaw), -arrowBaseDist * sin(yaw));

    final arrowPath = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(leftWing.dx, leftWing.dy)
      ..lineTo(base.dx, base.dy)
      ..lineTo(rightWing.dx, rightWing.dy)
      ..close();

    // Dark stroke outline around arrow for maximum legibility
    canvas.drawPath(
      arrowPath,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.5)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0 * sizeScale,
    );

    // Solid bright white pointer arrow
    canvas.drawPath(arrowPath, Paint()..color = Colors.white);

    // Center pivot core
    canvas.drawCircle(center, 2.5 * sizeScale, Paint()..color = Colors.white);
  }

  /// A colored circle with a real icon glyph on top — location pins get
  /// [Icons.place_rounded], the dock pin [Icons.ev_station_rounded] (the
  /// same glyph used for dock everywhere else in the app), so the two read
  /// as genuinely distinct at a glance rather than "two dots, one with a
  /// smaller dot inside". [sizeScale] counter-scales the pin against the
  /// current view zoom the same way _drawRobotMarker's sizeScale does —
  /// previously fixed at a flat 6px regardless of zoom, so a pin visually
  /// shrank to a speck when zoomed in and ballooned when zoomed out instead
  /// of holding a constant on-screen size like the robot marker already did.
  void _drawPin(Canvas canvas, Offset center, Color color, IconData icon,
      {double sizeScale = 1.0}) {
    _paintUpright(canvas, center, () {
      final radius = 12 * sizeScale;
      canvas.drawCircle(center, radius, Paint()..color = color);
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
      final textPainter = TextPainter(textDirection: TextDirection.ltr)
        ..text = TextSpan(
          text: String.fromCharCode(icon.codePoint),
          style: TextStyle(
            fontSize: radius * 1.15,
            fontFamily: icon.fontFamily,
            package: icon.fontPackage,
            color: Colors.white,
          ),
        )
        ..layout();
      textPainter.paint(
        canvas,
        center - Offset(textPainter.width / 2, textPainter.height / 2),
      );
    });
  }

  /// A small pill label centered above a location pin's icon, so a saved
  /// location reads by name at a glance instead of requiring a tap — the
  /// same "name above the marker" convention most map apps use. Drawn with
  /// its own white background (not just outlined text) since the pin sits
  /// on top of the occupancy grid's own black/white/gray palette, where
  /// plain text of either color can disappear depending on what's under it.
  void _drawPinLabel(Canvas canvas, Offset pinCenter, String name,
      {double sizeScale = 1.0}) {
    final radius = 12 * sizeScale;
    final pillBg = isDark ? const Color(0xFF1E293B) : Colors.white;
    final textColor = isDark ? const Color(0xFFF1F5F9) : AppColors.textPrimary;
    final borderColor = isDark ? const Color(0xFF334155) : const Color(0xFFE2E8F0);

    final textPainter = TextPainter(
      textDirection: TextDirection.ltr,
      text: TextSpan(
        text: name,
        style: TextStyle(
          fontSize: 8.5 * sizeScale,
          fontWeight: FontWeight.w600,
          color: textColor,
        ),
      ),
    )..layout(maxWidth: 100 * sizeScale);

    const paddingH = 4.5;
    const paddingV = 2.0;
    final gap = 4 * sizeScale;
    final pillWidth = textPainter.width + paddingH * 2 * sizeScale;
    final pillHeight = textPainter.height + paddingV * 2 * sizeScale;
    final pillCenter =
        Offset(pinCenter.dx, pinCenter.dy - radius - gap - pillHeight / 2);
    _paintUpright(canvas, pinCenter, () {
      final pillRect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: pillCenter, width: pillWidth, height: pillHeight),
      Radius.circular(pillHeight / 2),
    );

    canvas.drawRRect(
      pillRect,
      Paint()
        ..color = Colors.black.withValues(alpha: isDark ? 0.45 : 0.18)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2),
    );
    canvas.drawRRect(pillRect, Paint()..color = pillBg);
    canvas.drawRRect(
      pillRect,
      Paint()
        ..color = borderColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0 * sizeScale,
    );
    textPainter.paint(
      canvas,
      pillCenter - Offset(textPainter.width / 2, textPainter.height / 2),
    );
    });
  }

  static bool _fleetRobotsChanged(
      List<FleetRobotInfo>? a, List<FleetRobotInfo>? b) {
    if (identical(a, b)) return false;
    if (a == null || b == null) return true;
    if (a.length != b.length) return true;
    for (int i = 0; i < a.length; i++) {
      final ra = a[i];
      final rb = b[i];
      if (ra.id != rb.id ||
          ra.x != rb.x ||
          ra.y != rb.y ||
          ra.yaw != rb.yaw ||
          ra.status != rb.status ||
          ra.batteryPercent != rb.batteryPercent ||
          ra.isCharging != rb.isCharging) {
        return true;
      }
    }
    return false;
  }

  void _drawBuildingLiftsAndDoors(Canvas canvas) {
    final lvl = currentLevelName ?? 'L1';
    final res = grid.info.resolution;
    if (res <= 0) return;

    // 1. Draw 2D Lifts (shaft + cabin presence + landing door state)
    for (final lift in fleetLifts) {
      final levels = (lift['levels'] as List?)?.map((e) => e.toString()).toList() ?? const [];
      if (levels.isNotEmpty && !levels.contains(lvl)) continue;
      final name = lift['name']?.toString() ?? 'lift';
      final lx = (lift['x'] as num?)?.toDouble() ?? 0.0;
      final ly = (lift['y'] as num?)?.toDouble() ?? 0.0;
      final w = (lift['width'] as num?)?.toDouble() ?? 2.2;
      final d = (lift['depth'] as num?)?.toDouble() ?? 2.2;

      final st = deviceStatuses[name];
      final detail = st?['detail'] is Map ? Map<String, dynamic>.from(st!['detail'] as Map) : const <String, dynamic>{};
      final curFloor = detail['currentFloor']?.toString();
      final destFloor = detail['destinationFloor']?.toString();
      final doorSt = (detail['doorState'] ?? st?['state'] ?? 'unknown').toString().toLowerCase();
      final motionSt = (detail['motionState'] ?? 'stopped').toString().toLowerCase();
      final cabinHere = curFloor == null || curFloor == lvl;
      final isMoving = motionSt == 'up' || motionSt == 'down';

      final topLeft = _worldToPixel(grid, lx - w / 2, ly + d / 2);
      final bottomRight = _worldToPixel(grid, lx + w / 2, ly - d / 2);
      final rect = Rect.fromPoints(topLeft, bottomRight);

      // Shaft background
      canvas.drawRect(
        rect,
        Paint()
          ..color = cabinHere
              ? (isMoving ? Colors.amber : Colors.cyan).withValues(alpha: 0.22)
              : Colors.blueGrey.withValues(alpha: 0.14)
          ..style = PaintingStyle.fill,
      );
      canvas.drawRect(
        rect,
        Paint()
          ..color = cabinHere ? Colors.cyan.shade600 : Colors.blueGrey.shade400
          ..strokeWidth = 2.0 * markerScale
          ..style = PaintingStyle.stroke,
      );

      // Landing door on west side of shaft
      final doorTop = _worldToPixel(grid, lx - w / 2, ly + 0.9);
      final doorBot = _worldToPixel(grid, lx - w / 2, ly - 0.9);
      final doorOpen = doorSt == 'open';
      canvas.drawLine(
        doorTop,
        doorBot,
        Paint()
          ..color = doorOpen ? Colors.green.shade500 : Colors.amber.shade700
          ..strokeWidth = (doorOpen ? 2.5 : 5.0) * markerScale
          ..strokeCap = StrokeCap.round,
      );

      if (showLabels) {
        final statusText = cabinHere
            ? '$name [$lvl] · ${doorOpen ? "OPEN" : doorSt.toUpperCase()}'
            : '$name (at $curFloor${destFloor != null && destFloor == lvl ? " → $lvl" : ""})';
        final tp = TextPainter(
          text: TextSpan(
            text: statusText,
            style: TextStyle(
              color: isDark ? Colors.white : Colors.black87,
              fontSize: 9.5 * markerScale,
              fontWeight: FontWeight.w700,
              backgroundColor: (isDark ? Colors.black : Colors.white).withValues(alpha: 0.72),
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        final c = rect.center;
        _paintUpright(canvas, c, () {
          tp.paint(canvas, Offset(c.dx - tp.width / 2, c.dy - tp.height / 2));
        });
      }
    }

    // 2. Draw 2D Swing / Sliding Doors with open/closed leaf animation geometry
    for (final door in fleetDoors) {
      if ((door['levelName'] ?? 'L1').toString() != lvl) continue;
      final name = door['name']?.toString() ?? 'door';
      final x1 = (door['startX'] as num?)?.toDouble() ?? 0.0;
      final y1 = (door['startY'] as num?)?.toDouble() ?? 0.0;
      final x2 = (door['endX'] as num?)?.toDouble() ?? 0.0;
      final y2 = (door['endY'] as num?)?.toDouble() ?? 0.0;
      final doorType = (door['door_type'] ?? 'double_swing').toString();

      final st = deviceStatuses[name];
      final stateStr = (st?['state'] ?? 'open').toString().toLowerCase();
      final isOpen = stateStr != 'closed';

      final p1 = _worldToPixel(grid, x1, y1);
      final p2 = _worldToPixel(grid, x2, y2);
      final mid = Offset((p1.dx + p2.dx) / 2, (p1.dy + p2.dy) / 2);

      // Hinge jamb dots
      final jambPaint = Paint()..color = isOpen ? Colors.teal.shade600 : Colors.deepOrange.shade600;
      canvas.drawCircle(p1, 3.0 * markerScale, jambPaint);
      canvas.drawCircle(p2, 3.0 * markerScale, jambPaint);

      if (!isOpen) {
        // Closed: solid barrier bar across doorway
        canvas.drawLine(
          p1,
          p2,
          Paint()
            ..color = Colors.deepOrange.shade600
            ..strokeWidth = 4.5 * markerScale
            ..strokeCap = StrokeCap.round,
        );
      } else {
        // Open threshold (dashed/subtle) + swung leaves into room
        canvas.drawLine(
          p1,
          p2,
          Paint()
            ..color = Colors.green.withValues(alpha: 0.35)
            ..strokeWidth = 1.8 * markerScale,
        );
        if (doorType.contains('swing')) {
          final dx = p2.dx - p1.dx;
          final dy = p2.dy - p1.dy;
          final len = sqrt(dx * dx + dy * dy);
          if (len > 2.0) {
            final leafLen = doorType.startsWith('double') ? len * 0.48 : len * 0.92;
            // Swing into room (away from y=0 corridor: +y in world => -dy in pixel)
            final swingIntoNorth = (y1 + y2) / 2 >= 0;
            final nx = -dy / len;
            final ny = dx / len;
            // In pixel coords, world +y is negative pixel y (ny < 0)
            final sign = (swingIntoNorth ? (ny <= 0 ? 1.0 : -1.0) : (ny >= 0 ? 1.0 : -1.0));
            final leafPaint = Paint()
              ..color = Colors.green.shade600
              ..strokeWidth = 3.2 * markerScale
              ..strokeCap = StrokeCap.round;
            final arcPaint = Paint()
              ..color = Colors.green.withValues(alpha: 0.28)
              ..strokeWidth = 1.3 * markerScale
              ..style = PaintingStyle.stroke;

            final tip1 = Offset(p1.dx + nx * leafLen * sign, p1.dy + ny * leafLen * sign);
            canvas.drawLine(p1, tip1, leafPaint);
            canvas.drawArc(
              Rect.fromCircle(center: p1, radius: leafLen),
              atan2(p2.dy - p1.dy, p2.dx - p1.dx),
              (swingIntoNorth ? -pi / 2 : pi / 2),
              false,
              arcPaint,
            );

            if (doorType.startsWith('double')) {
              final tip2 = Offset(p2.dx + nx * leafLen * sign, p2.dy + ny * leafLen * sign);
              canvas.drawLine(p2, tip2, leafPaint);
              canvas.drawArc(
                Rect.fromCircle(center: p2, radius: leafLen),
                atan2(p1.dy - p2.dy, p1.dx - p2.dx),
                (swingIntoNorth ? pi / 2 : -pi / 2),
                false,
                arcPaint,
              );
            }
          }
        }
      }

      if (showLabels) {
        final tp = TextPainter(
          text: TextSpan(
            text: '$name (${isOpen ? "OPEN" : "CLOSED"})',
            style: TextStyle(
              color: isOpen ? Colors.green.shade800 : Colors.deepOrange.shade800,
              fontSize: 8.5 * markerScale,
              fontWeight: FontWeight.w700,
              backgroundColor: (isDark ? Colors.black : Colors.white).withValues(alpha: 0.72),
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        final labelPos = Offset(mid.dx, mid.dy - 10 * markerScale);
        _paintUpright(canvas, labelPos, () {
          tp.paint(canvas, Offset(labelPos.dx - tp.width / 2, labelPos.dy - tp.height / 2));
        });
      }
    }
  }

  @override
  bool shouldRepaint(covariant _OccupancyGridPainter oldDelegate) =>
      oldDelegate.image != image ||
      oldDelegate.canvasRotationRad != canvasRotationRad ||
      oldDelegate.pose != pose ||
      oldDelegate.selectedFleetRobotId != selectedFleetRobotId ||
      oldDelegate.activeFleetRobotNames.length != activeFleetRobotNames.length ||
      !oldDelegate.activeFleetRobotNames.containsAll(activeFleetRobotNames) ||
      _fleetRobotsChanged(oldDelegate.fleetRobots, fleetRobots) ||
      oldDelegate.fleetDoors != fleetDoors ||
      oldDelegate.fleetLifts != fleetLifts ||
      oldDelegate.deviceStatuses != deviceStatuses ||
      oldDelegate.currentLevelName != currentLevelName ||
      oldDelegate.dockPose != dockPose ||
      oldDelegate.standoffPose != standoffPose ||
      oldDelegate.path != path ||
      oldDelegate.globalCostmap != globalCostmap ||
      oldDelegate.localCostmap != localCostmap ||
      oldDelegate.mapOdomTransform != mapOdomTransform ||
      oldDelegate.locations != locations ||
      oldDelegate.showWaypointRoute != showWaypointRoute ||
      oldDelegate.draftPixel != draftPixel ||
      oldDelegate.draftYaw != draftYaw ||
      oldDelegate.markerScale != markerScale ||
      oldDelegate.scan != scan ||
      oldDelegate.dockEditorMode != dockEditorMode ||
      oldDelegate.dockEditorDockPoint != dockEditorDockPoint ||
      oldDelegate.dockEditorStandoffPoint != dockEditorStandoffPoint ||
      oldDelegate.dockEditorActiveIndex != dockEditorActiveIndex ||
      oldDelegate.zones != zones ||
      oldDelegate.zoneEditorMode != zoneEditorMode ||
      oldDelegate.selectedZoneId != selectedZoneId ||
      oldDelegate.activeZoneVertexIndex != activeZoneVertexIndex ||
      oldDelegate.drawingLaneMode != drawingLaneMode ||
      oldDelegate.laneDraftPoints != laneDraftPoints ||
      oldDelegate.laneDraftWidth != laneDraftWidth ||
      oldDelegate.mouseHoverWorld != mouseHoverWorld ||
      oldDelegate.roadNetwork != roadNetwork ||
      oldDelegate.showRoadNetwork != showRoadNetwork ||
      oldDelegate.roadNetworkEditorMode != roadNetworkEditorMode ||
      oldDelegate.selectedRoadNodeId != selectedRoadNodeId ||
      oldDelegate.selectedRoadEdgeId != selectedRoadEdgeId ||
      oldDelegate.draftMarkerColor != draftMarkerColor ||
      oldDelegate.showLabels != showLabels ||
      oldDelegate.showLocationLabels != showLocationLabels ||
      oldDelegate.showDockZoneLabels != showDockZoneLabels ||
      oldDelegate.showRobotLabels != showRobotLabels;
}

/// A lightweight render proxy that captures the painted map's [RenderBox]
/// without requiring a [GlobalKey], avoiding element retake and deactivation
/// assertions during responsive layouts or screen resizing.
class _RenderBoxReporter extends SingleChildRenderObjectWidget {
  const _RenderBoxReporter({
    required super.child,
    required this.onRenderBox,
  });

  final ValueSetter<RenderBox?> onRenderBox;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderReporter(onRenderBox);

  @override
  void updateRenderObject(
      BuildContext context, covariant _RenderReporter renderObject) {
    renderObject.onRenderBox = onRenderBox;
  }
}

class _RenderReporter extends RenderProxyBox {
  _RenderReporter(this.onRenderBox);

  ValueSetter<RenderBox?> onRenderBox;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    onRenderBox(this);
  }

  @override
  void detach() {
    onRenderBox(null);
    super.detach();
  }
}

/// Reusable N/E/W/S directional compass badge for map views and editors.
class NewsCompassBadge extends StatelessWidget {
  const NewsCompassBadge({
    super.key,
    this.northYawRad = pi / 2,
    this.size = 56,
  });

  final double northYawRad;
  final double size;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: colors.surface.withValues(alpha: 0.86),
        shape: BoxShape.circle,
        border: Border.all(
          color: colors.border.withValues(alpha: 0.8),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.16),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: CustomPaint(
        painter: _NewsArrowsPainter(
          northColor: colors.danger,
          axisColor: colors.textSecondary,
          labelColor: colors.textPrimary,
          northYawRad: northYawRad,
        ),
      ),
    );
  }
}

class _NewsArrowsPainter extends CustomPainter {
  const _NewsArrowsPainter({
    required this.northColor,
    required this.axisColor,
    required this.labelColor,
    this.northYawRad = pi / 2,
  });

  final Color northColor;
  final Color axisColor;
  final Color labelColor;
  final double northYawRad;

  void _drawArrow(Canvas canvas, Offset center, Offset dir, double len, Color color) {
    final tip = center + dir * len;
    final perp = Offset(-dir.dy, dir.dx);
    final linePaint = Paint()
      ..color = color
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(center, tip, linePaint);

    final head = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(tip.dx - dir.dx * 4.5 + perp.dx * 3.0, tip.dy - dir.dy * 4.5 + perp.dy * 3.0)
      ..lineTo(tip.dx - dir.dx * 4.5 - perp.dx * 3.0, tip.dy - dir.dy * 4.5 - perp.dy * 3.0)
      ..close();
    canvas.drawPath(head, Paint()..color = color);
  }

  void _drawLabel(Canvas canvas, String text, Offset pos, Color color) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: 8.5,
          fontWeight: FontWeight.w800,
          height: 1.0,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, pos - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    const arrowLen = 13.0;
    const labelDist = 20.5;

    Offset dirVec(double yawRad) => Offset(cos(yawRad), -sin(yawRad));
    final nDir = dirVec(northYawRad);
    final eDir = dirVec(northYawRad - pi / 2);
    final sDir = dirVec(northYawRad + pi);
    final wDir = dirVec(northYawRad + pi / 2);

    _drawArrow(canvas, c, nDir, arrowLen, northColor);
    _drawArrow(canvas, c, eDir, arrowLen, axisColor);
    _drawArrow(canvas, c, sDir, arrowLen, axisColor);
    _drawArrow(canvas, c, wDir, arrowLen, axisColor);

    canvas.drawCircle(c, 2.2, Paint()..color = labelColor);

    _drawLabel(canvas, 'N', c + nDir * labelDist, northColor);
    _drawLabel(canvas, 'E', c + eDir * labelDist, labelColor);
    _drawLabel(canvas, 'S', c + sDir * labelDist, labelColor);
    _drawLabel(canvas, 'W', c + wDir * labelDist, labelColor);
  }

  @override
  bool shouldRepaint(covariant _NewsArrowsPainter old) =>
      old.northColor != northColor ||
      old.axisColor != axisColor ||
      old.labelColor != labelColor ||
      old.northYawRad != northYawRad;
}
