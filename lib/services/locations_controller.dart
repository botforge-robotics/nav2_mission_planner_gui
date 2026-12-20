import 'package:flutter/foundation.dart';

import '../providers/fleet_provider.dart';
import 'road_network_controller.dart';
import 'sdk_api_service.dart';

/// Saved locations, shared live across every mounted screen — mirrors
/// [MapLayersController]'s own shape/reasoning (see that file). Before this,
/// every screen that shows locations (Locations list, Teleop's live map,
/// Map View, the Mission editor) fetched its own private copy once on
/// mount; adding a location on one screen (or one device) never reached any
/// other already-open screen until it happened to remount and re-fetch —
/// reported directly: a location added from the PC app didn't show up on a
/// phone connected to the same robot without restarting it.
///
/// A single shared [ValueNotifier] fixes both cases at once: every screen
/// listening via [ValueListenableBuilder] rebuilds the instant [refresh]
/// updates the value, and [refresh] is called both on each screen's own
/// load *and* right after Add/Delete Location succeeds — so the screen that
/// made the change sees it applied everywhere it's visible, not just in
/// its own local state.
class LocationsController extends ValueNotifier<List<Map<String, dynamic>>?> {
  LocationsController._() : super(null);

  static final instance = LocationsController._();

  /// Fetches the current list from the SDK and publishes it. Best-effort on
  /// failure — keeps whatever was last known rather than clearing it, since
  /// a transient SDK hiccup shouldn't blank out every location pin on
  /// screen; callers that need to show their own error state should catch
  /// [SdkApiException] from their own separate call instead of relying on
  /// this one.
  Future<void> refresh(SdkApiService api) async {
    try {
      value = await api.listWaypoints();
    } on SdkApiException {
      // Keep the last known value — see doc above.
    }
  }

  /// Fetches waypoints/docks for the active floor from the Fleet Server's
  /// building graph and publishes them in the same map-location shape.
  Future<void> refreshFromFleet(FleetProvider fleet, {String? levelName}) async {
    final api = fleet.api;
    if (!fleet.isFleetMode || api == null) return;
    try {
      final buildings = await api.getBuildings();
      if (buildings.isEmpty) return;
      final graph = await api.getBuildingGraph(buildings.first['id'] as String);
      final raw = graph['waypoints'] as List? ?? const [];
      final targetLevel = levelName ?? fleet.selectedLevel?.name;
      final parsed = <Map<String, dynamic>>[];
      for (final item in raw) {
        if (item is! Map) continue;
        final w = Map<String, dynamic>.from(item);
        final wLevel = (w['levelName'] ?? w['level_name'] ?? w['level'])?.toString();
        if (targetLevel != null && wLevel != null && wLevel != targetLevel) {
          continue;
        }
        final name = (w['name'] ?? '').toString();
        final lower = name.toLowerCase();
        final isStandoffName = lower.contains('standoff');
        final hasExplicitCharger =
            w.containsKey('is_charger') || w.containsKey('isCharger');
        final isCharger = !isStandoffName &&
            (hasExplicitCharger
                ? (w['is_charger'] == true || w['isCharger'] == true)
                : (lower.contains('dock') || lower.contains('charge')));
        final isParking = !isStandoffName &&
            (w['is_parking'] == true ||
                w['isParking'] == true ||
                w['is_parking_spot'] == true);
        final isHolding = w['is_holding_point'] == true ||
            w['isHolding'] == true;
        parsed.add({
          'id': w['id']?.toString() ?? name,
          'name': name,
          'x': (w['x'] as num?)?.toDouble() ?? 0.0,
          'y': (w['y'] as num?)?.toDouble() ?? 0.0,
          'theta': (w['standoff_angle'] as num?)?.toDouble() ?? 0.0,
          'standoffX': (w['standoff_x'] as num?)?.toDouble(),
          'standoffY': (w['standoff_y'] as num?)?.toDouble(),
          'levelName': wLevel ?? targetLevel,
          'isCharger': isCharger,
          'isParking': isParking,
          'isHolding': isHolding,
          'dockName': (w['dock_name'] ?? w['dockName'])?.toString(),
          'type': isCharger
              ? 'charger'
              : (isParking
                  ? 'parking'
                  : (isHolding ? 'holding' : 'waypoint')),
        });
      }
      value = parsed;
      RoadNetworkController.instance.populateFromGraph(targetLevel ?? 'L1', graph);
    } catch (_) {
      // Best-effort: keep last known locations on transient errors.
    }
  }
}
