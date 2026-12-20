import 'package:flutter/foundation.dart';

import '../models/road_network.dart';
import 'sdk_api_service.dart';

/// Central state controller for Road Network topology (Nodes, Edges, Speed Limits),
/// synchronizing with the robot's SQLite central store as the single source of truth.
class RoadNetworkController extends ValueNotifier<RoadNetwork?> {
  RoadNetworkController._() : super(null);

  static final instance = RoadNetworkController._();

  String? _currentMap;
  String? get currentMap => _currentMap;

  /// Fetches road network for [map] (or currently loaded map if null) from robot SDK.
  Future<void> refresh(SdkApiService api, {String? map}) async {
    try {
      final targetMap = map ?? await api.getCurrentMap() ?? 'default';
      _currentMap = targetMap;
      final resp = await api.getRoadNetwork(mapName: targetMap);
      final geoJson = resp['geojson'] as Map<String, dynamic>?;
      if (geoJson != null) {
        value = RoadNetwork.fromGeoJson(targetMap, geoJson);
      } else {
        value = RoadNetwork(mapName: targetMap);
      }
    } catch (_) {
      // Retain last known state on network glitch
    }
  }

  /// Saves or updates the road network on the robot for the specified map.
  Future<bool> saveRoadNetwork(
    SdkApiService api,
    RoadNetwork network, {
    String? map,
  }) async {
    try {
      final targetMap = (map != null && map.isNotEmpty)
          ? map
          : (network.mapName.isNotEmpty ? network.mapName : (_currentMap ?? 'default'));
      final geoJson = network.toGeoJson();
      await api.saveRoadNetwork(geoJson, mapName: targetMap);
      value = network.copyWith(mapName: targetMap);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Deletes the road network for the specified map from robot central storage.
  Future<bool> deleteRoadNetwork(SdkApiService api, {String? map}) async {
    try {
      final targetMap = map ?? _currentMap ?? 'default';
      await api.deleteRoadNetwork(mapName: targetMap);
      value = RoadNetwork(mapName: targetMap);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Triggers immediate road rerouting via RouteServer.
  Future<bool> triggerReroute(SdkApiService api) async {
    try {
      final resp = await api.triggerRoadReroute();
      return resp['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Populates [RoadNetworkController] from the Fleet Server building graph for [levelName].
  void populateFromGraph(String levelName, Map<String, dynamic> graph) {
    _currentMap = levelName;
    final rawWps = graph['waypoints'] as List? ?? const [];
    final rawLanes = graph['lanes'] as List? ?? const [];
    final nodes = <RoadNode>[];
    final idToIdx = <String, int>{};

    for (final item in rawWps) {
      if (item is! Map) continue;
      final w = Map<String, dynamic>.from(item);
      final wLvl = (w['levelName'] ?? w['level_name'] ?? w['level'])?.toString();
      if (wLvl != null && wLvl != levelName) continue;
      final rawId = w['id']?.toString() ?? '';
      final idx = nodes.length;
      if (rawId.isNotEmpty) idToIdx[rawId] = idx;
      nodes.add(RoadNode(
        id: idx,
        name: (w['name'] ?? rawId).toString(),
        x: (w['x'] as num?)?.toDouble() ?? 0.0,
        y: (w['y'] as num?)?.toDouble() ?? 0.0,
      ));
    }

    final edges = <RoadEdge>[];
    for (final item in rawLanes) {
      if (item is! Map) continue;
      final l = Map<String, dynamic>.from(item);
      final fromKey = (l['fromId'] ?? l['start_idx'])?.toString();
      final toKey = (l['toId'] ?? l['end_idx'])?.toString();
      final sIdx = fromKey != null ? idToIdx[fromKey] : null;
      final eIdx = toKey != null ? idToIdx[toKey] : null;
      if (sIdx == null || eIdx == null) continue;
      edges.add(RoadEdge(
        id: edges.length,
        startId: sIdx,
        endId: eIdx,
        bidirectional: l['bidirectional'] != false,
        speedLimit: (l['speed_limit'] as num?)?.toDouble(),
      ));
    }

    value = RoadNetwork(mapName: levelName, nodes: nodes, edges: edges);
  }
}
