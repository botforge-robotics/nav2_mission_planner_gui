import 'dart:async';
import 'package:flutter/foundation.dart';

import 'dock_pose_controller.dart';
import 'road_network_controller.dart';
import 'sdk_api_service.dart';
import 'zones_controller.dart';
import '../widgets/map/occupancy_grid_view.dart';

/// App-wide controller and single source of truth for the active navigation map.
///
/// Ensures all map screens (Maps List, Map View Cockpit, Teleop, Dashboard,
/// Mission Editor) stay strictly synchronized when the active map changes,
/// clearing stale caches and triggering immediate reload of zones, road network,
/// dock poses, and occupancy grid pixels across all UI views.
class ActiveMapController extends ValueNotifier<String?> {
  ActiveMapController._() : super(null);

  static final instance = ActiveMapController._();

  String? get activeMap => value;

  bool _isSwitching = false;
  bool get isSwitching => _isSwitching;

  Timer? _pollTimer;

  /// Updates the active map name and invalidates caches across all screens.
  void setActiveMap(String? mapName, {SdkApiService? api}) {
    final changed = value != mapName;
    value = mapName;

    if (changed) {
      debugPrint('[ActiveMapController] Active map changed to "$mapName". Invalidating caches.');
      OccupancyGridView.clearMapCache(newMapName: mapName);
      if (api != null) {
        syncAssociatedLayers(api, targetMap: mapName);
      }
    }
  }

  /// Refreshes zones, road network, and dock pose controllers for [targetMap].
  Future<void> syncAssociatedLayers(SdkApiService api, {String? targetMap}) async {
    final map = targetMap ?? value;
    await Future.wait([
      ZonesController.instance.refresh(api, map: map),
      RoadNetworkController.instance.refresh(api, map: map),
      DockPoseController.instance.refresh(api),
    ]);
  }

  /// Initiates switching the robot to [targetMap] and manages the lifecycle transition.
  Future<void> switchMap(SdkApiService api, String targetMap) async {
    _isSwitching = true;
    notifyListeners();

    // 1. Immediately update active map and clear old caches so UI doesn't linger on old map
    setActiveMap(targetMap, api: api);

    try {
      // 2. Instruct robot SDK to switch navigation stack
      await api.activateMap(targetMap);

      // 3. Poll robot until map_server comes up and loads the new map
      _pollTimer?.cancel();
      int attempts = 0;
      _pollTimer = Timer.periodic(const Duration(milliseconds: 800), (timer) async {
        attempts++;
        try {
          final current = await api.getCurrentMap();
          if (current == targetMap || attempts >= 10) {
            timer.cancel();
            _isSwitching = false;
            // Force final refresh of all map views with the loaded map
            OccupancyGridView.reloadActiveMap(targetMapName: targetMap);
            await syncAssociatedLayers(api, targetMap: targetMap);
            notifyListeners();
          }
        } catch (_) {
          if (attempts >= 10) {
            timer.cancel();
            _isSwitching = false;
            notifyListeners();
          }
        }
      });
    } catch (e) {
      _isSwitching = false;
      notifyListeners();
      rethrow;
    }
  }

  /// Checks the currently loaded map on the robot and syncs if different.
  Future<String?> refreshFromRobot(SdkApiService api) async {
    try {
      final current = await api.getCurrentMap();
      if (current != null && current.isNotEmpty && current != value) {
        setActiveMap(current, api: api);
      }
      return current;
    } catch (_) {
      return value;
    }
  }

  /// Syncs with incoming SdkState map name if valid.
  void syncFromSdkState(String? sdkMapName, {SdkApiService? api}) {
    if (sdkMapName != null &&
        sdkMapName.isNotEmpty &&
        sdkMapName != 'default' &&
        sdkMapName != value &&
        !_isSwitching) {
      setActiveMap(sdkMapName, api: api);
    }
  }
}
