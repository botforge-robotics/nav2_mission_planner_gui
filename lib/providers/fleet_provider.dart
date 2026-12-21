import 'dart:async';
import 'package:flutter/foundation.dart';
import '../models/fleet_models.dart';
import '../models/map_zone.dart';
import '../services/fleet_api_service.dart';
import '../services/robot_connection_store.dart';

class FleetProvider extends ChangeNotifier {
  FleetProvider({RobotConnectionStore? store})
      : _store = store ?? RobotConnectionStore() {
    _init();
  }

  final RobotConnectionStore _store;
  FleetApiService? _api;
  Timer? _pollTimer;

  bool _isFleetMode = false;
  String? _fleetServerHost = 'localhost';
  int _fleetServerPort = 80;
  String? _token;

  List<FleetRobotInfo> _robots = [];
  List<FleetLevelInfo> _levels = [];
  List<FleetInfo> _fleets = [];
  List<Map<String, dynamic>> _activeMissions = [];
  List<Map<String, dynamic>> _buildingDoors = [];
  List<Map<String, dynamic>> _buildingLifts = [];
  List<Map<String, dynamic>> _devices = [];
  final Map<String, Map<String, dynamic>> _deviceStatuses = {};

  String? _selectedRobotId;
  String? _selectedLevelId;
  String? _error;
  bool _isLoading = false;

  // Getters
  bool get isFleetMode => _isFleetMode;
  String? get fleetServerHost => _fleetServerHost;
  int get fleetServerPort => _fleetServerPort;
  FleetApiService? get api => _api;
  List<FleetRobotInfo> get robots => List.unmodifiable(_robots);
  List<FleetLevelInfo> get levels => List.unmodifiable(_levels);
  List<FleetInfo> get fleets => List.unmodifiable(_fleets);
  List<Map<String, dynamic>> get activeMissions => List.unmodifiable(_activeMissions);
  List<Map<String, dynamic>> get buildingDoors => List.unmodifiable(_buildingDoors);
  List<Map<String, dynamic>> get buildingLifts => List.unmodifiable(_buildingLifts);
  List<Map<String, dynamic>> get devices => List.unmodifiable(_devices);
  Map<String, Map<String, dynamic>> get deviceStatuses => Map.unmodifiable(_deviceStatuses);

  String? get selectedRobotId => _selectedRobotId;
  FleetRobotInfo? get selectedRobot {
    if (_selectedRobotId == null) return _robots.isNotEmpty ? _robots.first : null;
    return _robots.firstWhere(
      (r) => r.id == _selectedRobotId,
      orElse: () => _robots.isNotEmpty ? _robots.first : const FleetRobotInfo(id: '', name: '', serial: '', status: ''),
    );
  }

  String? get selectedLevelId => _selectedLevelId;
  FleetLevelInfo? get selectedLevel {
    if (_selectedLevelId == null) return _levels.isNotEmpty ? _levels.first : null;
    return _levels.firstWhere(
      (l) => l.id == _selectedLevelId,
      orElse: () => _levels.isNotEmpty ? _levels.first : const FleetLevelInfo(id: '', name: '', buildingId: '', imageUrl: ''),
    );
  }

  String? get error => _error;
  bool get isLoading => _isLoading;

  String? get token => _token;
  bool get isAuthenticated => _token != null && _token!.isNotEmpty;

  Future<void> _init() async {
    final saved = await _store.load();
    if (saved != null) {
      _isFleetMode = saved.isFleetMode;
      _fleetServerHost = saved.fleetServerHost ?? saved.ip;
      _fleetServerPort = saved.fleetServerPort;
      _token = saved.fleetAuthToken;
      _robotIps.addAll(saved.fleetRobotIps);
      if (_isFleetMode && _fleetServerHost != null) {
        _connectFleet();
      }
    }
  }

  Future<String?> refreshToken() async {
    if (_fleetServerHost == null || _fleetServerHost!.isEmpty) return null;
    try {
      final unauthedApi = FleetApiService(serverHost: _fleetServerHost!, port: _fleetServerPort);
      final res = await unauthedApi.login('admin', 'navpro-admin');
      final token = res['token'] as String?;
      if (token != null && token.isNotEmpty) {
        _token = token;
        _api?.setToken(token);
        final saved = await _store.load();
        if (saved != null) {
          final updated = SavedRobot(
            name: saved.name,
            ip: saved.ip,
            fleetServerHost: _fleetServerHost,
            fleetServerPort: _fleetServerPort,
            isFleetMode: _isFleetMode,
            fleetAuthToken: token,
            fleetRobotIps: _robotIps,
          );
          await _store.save(updated);
        }
        notifyListeners();
        return token;
      }
    } catch (e) {
      debugPrint('Failed to auto-refresh fleet token: $e');
    }
    return null;
  }

  void _connectFleet() async {
    if (_fleetServerHost == null || _fleetServerHost!.isEmpty) return;

    _api = FleetApiService(
      serverHost: _fleetServerHost!,
      port: _fleetServerPort,
      token: _token,
      onTokenExpired: refreshToken,
    );

    // If token is missing, attempt auto-login using default fleet admin credentials
    if (_token == null || _token!.isEmpty) {
      await refreshToken();
    }

    _startPolling();
    refreshFleet();
  }

  Future<bool> login(String username, String password) async {
    if (_fleetServerHost == null || _fleetServerHost!.isEmpty) return false;
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      final unauthedApi = FleetApiService(serverHost: _fleetServerHost!, port: _fleetServerPort);
      final res = await unauthedApi.login(username, password);
      final token = res['token'] as String?;
      if (token != null && token.isNotEmpty) {
        _token = token;
        final saved = await _store.load();
        final updated = SavedRobot(
          name: saved?.name ?? 'Fleet Server',
          ip: saved?.ip ?? '',
          fleetServerHost: _fleetServerHost,
          fleetServerPort: _fleetServerPort,
          isFleetMode: _isFleetMode,
          fleetAuthToken: token,
          fleetRobotIps: saved?.fleetRobotIps ?? const {},
        );
        await _store.save(updated);
        _connectFleet();
        return true;
      }
      return false;
    } catch (e) {
      _error = 'Login failed: $e';
      return false;
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  void setFleetMode(bool enabled, {String? host, int? port, String? token}) async {
    _isFleetMode = enabled;
    if (host != null) _fleetServerHost = host.trim();
    if (port != null) _fleetServerPort = port;
    if (token != null) _token = token.trim();

    final saved = await _store.load();
    final updated = SavedRobot(
      name: saved?.name ?? 'Fleet Server',
      ip: saved?.ip ?? '',
      fleetServerHost: _fleetServerHost,
      fleetServerPort: _fleetServerPort,
      isFleetMode: _isFleetMode,
      fleetAuthToken: _token,
      fleetRobotIps: saved?.fleetRobotIps ?? const {},
    );
    await _store.save(updated);

    if (_isFleetMode) {
      _connectFleet();
    } else {
      _stopPolling();
    }
    notifyListeners();
  }

  void selectRobot(String id) {
    if (_selectedRobotId != id) {
      _selectedRobotId = id;
      notifyListeners();
    }
  }

  void selectLevel(String id) {
    if (_selectedLevelId != id) {
      _selectedLevelId = id;
      notifyListeners();
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      refreshRobotsOnly();
    });
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  static String _formatTaskTime(int? millis) {
    if (millis == null || millis <= 0) return '—';
    final dt = DateTime.fromMillisecondsSinceEpoch(millis).toLocal();
    final now = DateTime.now();
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    final ss = dt.second.toString().padLeft(2, '0');
    if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
      return '$hh:$mm:$ss';
    }
    final mo = dt.month.toString().padLeft(2, '0');
    final dd = dt.day.toString().padLeft(2, '0');
    return '$mo/$dd $hh:$mm';
  }

  List<Map<String, dynamic>> _mergeMissionsAndRmfTasks(
    List<Map<String, dynamic>> missions,
    List<Map<String, dynamic>> rmfTasks,
    List<FleetRobotInfo> robots,
  ) {
    final robotIdByName = {for (final r in robots) r.name: r.id};
    final merged = <Map<String, dynamic>>[];
    for (final m in missions) {
      final copy = Map<String, dynamic>.from(m);
      final ts = (copy['createdAt'] ?? copy['startedAt'] ?? copy['start_time']);
      if (ts is num) {
        copy['time'] = _formatTaskTime(ts.toInt());
        copy['sortTs'] = ts.toInt();
      } else if (ts is String && DateTime.tryParse(ts) != null) {
        final dt = DateTime.parse(ts).millisecondsSinceEpoch;
        copy['time'] = _formatTaskTime(dt);
        copy['sortTs'] = dt;
      }
      merged.add(copy);
    }
    final seenIds = merged.map((m) => m['id']?.toString()).toSet();

    for (final t in rmfTasks) {
      final booking = t['booking'] is Map ? t['booking'] as Map : const {};
      final id = (booking['id'] ?? t['id'])?.toString() ?? '';
      if (id.isEmpty || seenIds.contains(id)) continue;
      seenIds.add(id);

      final category = (t['category'] ?? 'RMF Task').toString();
      final detail = t['detail'];
      String label = category;
      if (detail is Map) {
        final places = detail['places'];
        if (places is List && places.isNotEmpty) {
          if (places.length == 1) {
            final p = places.first.toString();
            label = p.toLowerCase().contains('dock')
                ? 'Dock: $p'
                : 'Go To: $p';
          } else {
            label = 'Patrol: ${places.join(' → ')}';
          }
        } else if (detail['pickup'] is Map && detail['dropoff'] is Map) {
          final pu = (detail['pickup'] as Map)['place'] ?? '?';
          final doff = (detail['dropoff'] as Map)['place'] ?? '?';
          label = 'Delivery: $pu → $doff';
        } else if (detail['place'] != null) {
          label = 'Go To: ${detail['place']}';
        }
      }

      // Append active phase detail if underway
      final activePhaseId = t['active']?.toString();
      final phases = t['phases'] is Map ? t['phases'] as Map : null;
      if (activePhaseId != null && phases != null && phases[activePhaseId] is Map) {
        final phase = phases[activePhaseId] as Map;
        final phaseCat = phase['category']?.toString();
        if (phaseCat != null && phaseCat.isNotEmpty) {
          label = '$label ($phaseCat)';
        }
      }

      final assigned = t['assigned_to'] is Map ? t['assigned_to'] as Map : null;
      final robotName = assigned?['name']?.toString();
      var status = (t['status'] ?? 'queued').toString();
      final startMs = (t['unix_millis_start_time'] as num?)?.toInt() ??
          (booking['unix_millis_request_time'] as num?)?.toInt() ??
          (booking['unix_millis_earliest_start_time'] as num?)?.toInt();
      final finishMs = (t['unix_millis_finish_time'] as num?)?.toInt();
      final displayMs = (finishMs != null && finishMs > 0)
          ? finishMs
          : ((startMs != null && startMs > 0) ? startMs : null);

      // Tasks from previous days/sessions (>2h old) that never reached a
      // terminal state (e.g. rmf-core restarted mid-task) shouldn't show as underway.
      final activeSet = {'underway', 'queued', 'standby', 'active', 'assigned'};
      if (activeSet.contains(status.toLowerCase()) &&
          startMs != null &&
          startMs > 0 &&
          DateTime.now().millisecondsSinceEpoch - startMs >
              const Duration(hours: 2).inMilliseconds) {
        status = 'canceled';
      }

      merged.add({
        'id': id,
        'type': label,
        'name': label,
        'actions': label,
        'workflowId': label,
        'status': status,
        'state': status,
        'time': _formatTaskTime(displayMs),
        'start_time': _formatTaskTime(startMs),
        'sortTs': displayMs ?? 0,
        if (robotName != null) 'robot': robotName,
        if (robotName != null) 'robotId': robotIdByName[robotName] ?? robotName,
        'source': 'rmf',
      });
    }
    merged.sort((a, b) =>
        ((b['sortTs'] as num?) ?? 0).compareTo((a['sortTs'] as num?) ?? 0));
    return merged;
  }

  Future<void> refreshRobotsOnly() async {
    final api = _api;
    if (api == null || !_isFleetMode) return;
    try {
      final results = await Future.wait([
        api.getRobots(),
        api.getActiveMissions().catchError((_) => <Map<String, dynamic>>[]),
        api.getRmfTasks().catchError((_) => <Map<String, dynamic>>[]),
      ]);
      _robots = results[0] as List<FleetRobotInfo>;
      _activeMissions = _mergeMissionsAndRmfTasks(
        results[1] as List<Map<String, dynamic>>,
        results[2] as List<Map<String, dynamic>>,
        _robots,
      );
      unawaited(_refreshDeviceStatuses());
      _error = null;
      notifyListeners();
    } catch (e) {
      // transient poll error
    }
  }

  Future<void> refreshFleet() async {
    final api = _api;
    if (api == null) return;
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      final results = await Future.wait([
        api.getRobots(),
        api.getLevels(),
        api.getFleets(),
        api.getActiveMissions().catchError((_) => <Map<String, dynamic>>[]),
        api.getRmfTasks().catchError((_) => <Map<String, dynamic>>[]),
      ]);

      _robots = results[0] as List<FleetRobotInfo>;
      _levels = results[1] as List<FleetLevelInfo>;
      _fleets = results[2] as List<FleetInfo>;
      _activeMissions = _mergeMissionsAndRmfTasks(
        results[3] as List<Map<String, dynamic>>,
        results[4] as List<Map<String, dynamic>>,
        _robots,
      );

      if (_selectedLevelId == null && _levels.isNotEmpty) {
        _selectedLevelId = _levels.first.id;
      }
      if (_selectedRobotId == null && _robots.isNotEmpty) {
        _selectedRobotId = _robots.first.id;
      }
      await _refreshBuildingAndDevices();
    } catch (e) {
      _error = e.toString();
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  Future<void> _refreshBuildingAndDevices() async {
    final api = _api;
    if (api == null || !_isFleetMode) return;
    try {
      final buildings = await api.getBuildings().catchError((_) => <Map<String, dynamic>>[]);
      if (buildings.isNotEmpty) {
        final bId = buildings.first['id']?.toString() ?? '';
        if (bId.isNotEmpty) {
          final graph = await api.getBuildingGraph(bId).catchError((_) => <String, dynamic>{});
          final rawWps = (graph['waypoints'] as List? ?? []).whereType<Map>();
          final wpById = <String, Map>{};
          for (final w in rawWps) {
            final id = w['id']?.toString() ?? '';
            if (id.isNotEmpty) wpById[id] = w;
          }
          final resolvedDoors = <Map<String, dynamic>>[];
          for (final d in (graph['doors'] as List? ?? []).whereType<Map>()) {
            final s = wpById[d['start_idx']?.toString() ?? ''];
            final e = wpById[d['end_idx']?.toString() ?? ''];
            if (s == null || e == null) continue;
            resolvedDoors.add({
              'id': d['id']?.toString() ?? d['name']?.toString() ?? '',
              'name': d['name']?.toString() ?? 'door',
              'door_type': d['door_type']?.toString() ?? 'double_swing',
              'levelName': (d['levelName'] ?? s['levelName'] ?? 'L1').toString(),
              'startX': (s['x'] as num?)?.toDouble() ?? 0.0,
              'startY': (s['y'] as num?)?.toDouble() ?? 0.0,
              'endX': (e['x'] as num?)?.toDouble() ?? 0.0,
              'endY': (e['y'] as num?)?.toDouble() ?? 0.0,
            });
          }
          _buildingDoors = resolvedDoors;
          _buildingLifts = (graph['lifts'] as List? ?? [])
              .whereType<Map>()
              .map((l) => Map<String, dynamic>.from(l))
              .toList();
        }
      }
      _devices = await api.getDevices().catchError((_) => <Map<String, dynamic>>[]);
      await _refreshDeviceStatuses();
    } catch (_) {}
  }

  Future<void> _refreshDeviceStatuses() async {
    final api = _api;
    if (api == null || !_isFleetMode || !isAuthenticated) return;
    try {
      if (_devices.isEmpty) {
        _devices = await api.getDevices().catchError((_) => <Map<String, dynamic>>[]);
      }
      final targets = _devices
          .where((d) => d['type'] == 'lift' || d['type'] == 'door')
          .toList();
      if (targets.isEmpty) return;
      await Future.wait(targets.map((dev) async {
        final id = dev['id']?.toString() ?? '';
        final name = dev['name']?.toString() ?? '';
        if (id.isEmpty || name.isEmpty) return;
        try {
          final st = await api.getDeviceStatus(id);
          _deviceStatuses[name] = st;
        } catch (_) {}
      }));
      notifyListeners();
    } catch (_) {}
  }

  /// Syncs traffic lanes and waypoints to Open-RMF building graph on the Fleet Server.
  Future<bool> syncTrafficGraph({
    required String levelName,
    required List<MapZone> zones,
    List<Map<String, dynamic>>? waypoints,
  }) async {
    final api = _api;
    if (api == null || !_isFleetMode) return false;
    try {
      final buildings = await api.getBuildings();
      if (buildings.isEmpty) return false;
      final building = buildings.first;
      final buildingId = building['id'] as String;

      Map<String, dynamic> existingGraph = {};
      try {
        existingGraph = await api.getBuildingGraph(buildingId);
      } catch (_) {
        existingGraph = (building['graph'] as Map<String, dynamic>?) ?? {};
      }

      final existingWaypoints = List<Map<String, dynamic>>.from(existingGraph['waypoints'] as List? ?? []);
      final existingLanes = List<Map<String, dynamic>>.from(existingGraph['lanes'] as List? ?? []);
      final existingDoors = List<Map<String, dynamic>>.from(existingGraph['doors'] as List? ?? []);
      final existingLifts = List<Map<String, dynamic>>.from(existingGraph['lifts'] as List? ?? []);

      // Keep waypoints from other levels
      final preservedWaypoints = existingWaypoints.where((w) => w['levelName'] != levelName).toList();
      final preservedWaypointIds = preservedWaypoints.map((w) => w['id'] as String).toSet();

      // Keep lanes connecting preserved waypoints
      final preservedLanes = existingLanes.where((l) {
        final from = l['fromId'] as String?;
        final to = l['toId'] as String?;
        return preservedWaypointIds.contains(from) && preservedWaypointIds.contains(to);
      }).toList();

      final newLevelWaypoints = <Map<String, dynamic>>[];
      final newLevelLanes = <Map<String, dynamic>>[];

      // Add waypoints (docks, charging, points of interest)
      if (waypoints != null) {
        for (final wp in waypoints) {
          final name = wp['name'] as String? ?? 'wp';
          final id = wp['id'] as String? ?? 'wp_${levelName}_$name';
          final lower = name.toLowerCase();
          final isStandoffName = lower.contains('standoff');
          final isDock = !isStandoffName &&
              (lower.contains('dock') || lower.contains('charger'));
          newLevelWaypoints.add({
            'id': id,
            'name': name,
            'levelName': levelName,
            'x': (wp['x'] as num?)?.toDouble() ?? 0.0,
            'y': (wp['y'] as num?)?.toDouble() ?? 0.0,
            'isCharger': !isStandoffName && (wp['isCharger'] == true || isDock),
            'isParking': !isStandoffName && (wp['isParking'] == true || isDock),
          });
        }
      }

      // Convert preferred lanes from this level into Open-RMF graph vertices & bidirectional lane edges
      final preferredLanes = zones.where((z) => z.type == ZoneType.preferredLane && z.isCorridorLane).toList();
      for (int laneIdx = 0; laneIdx < preferredLanes.length; laneIdx++) {
        final lane = preferredLanes[laneIdx];
        final cl = lane.laneCenterline;
        final nodeIds = <String>[];
        for (int ptIdx = 0; ptIdx < cl.length; ptIdx++) {
          final pt = cl[ptIdx];
          final vertexId = 'lane_${lane.id}_v$ptIdx';
          final vertexName = '${lane.name}_$ptIdx';
          nodeIds.add(vertexId);
          newLevelWaypoints.add({
            'id': vertexId,
            'name': vertexName,
            'levelName': levelName,
            'x': pt.dx,
            'y': pt.dy,
            'isCharger': false,
            'isParking': false,
          });
        }
        for (int i = 0; i < nodeIds.length - 1; i++) {
          newLevelLanes.add({
            'fromId': nodeIds[i],
            'toId': nodeIds[i + 1],
            'bidirectional': true,
            'graph_idx': 0,
          });
        }
      }

      final updatedGraph = {
        'waypoints': [...preservedWaypoints, ...newLevelWaypoints],
        'lanes': [...preservedLanes, ...newLevelLanes],
        'doors': existingDoors,
        'lifts': existingLifts,
      };

      await api.updateBuildingGraph(buildingId, updatedGraph);
      return true;
    } catch (e) {
      debugPrint('Failed to sync traffic graph: $e');
      return false;
    }
  }

  // Robot Commissioning Actions
  Future<void> commissionRobot({
    required String robotId,
    required String fleetId,
    required String levelId,
    String? name,
    String? dockWaypoint,
    String? homeWaypoint,
    bool startNav = true,
  }) async {
    final api = _api;
    if (api == null) return;
    await api.activateRobot(
      robotId: robotId,
      fleetId: fleetId,
      levelId: levelId,
      name: name,
      dockWaypoint: dockWaypoint,
      homeWaypoint: homeWaypoint,
      startNav: startNav,
    );
    await refreshFleet();
  }

  Future<void> createRobot({
    required String serial,
    required String name,
    String? fleetId,
    String? levelId,
    String? dockWaypoint,
    String? homeWaypoint,
  }) async {
    final api = _api;
    if (api == null) return;
    await api.createRobot(
      serial: serial,
      name: name,
      fleetId: fleetId,
      levelId: levelId,
      dockWaypoint: dockWaypoint,
      homeWaypoint: homeWaypoint,
      status: 'active',
    );
    await refreshFleet();
  }

  Future<void> updateRobot({
    required String robotId,
    String? levelId,
    String? dockWaypoint,
    String? homeWaypoint,
    String? name,
  }) async {
    final api = _api;
    if (api == null) return;
    await api.updateRobot(
      robotId,
      levelId: levelId,
      dockWaypoint: dockWaypoint,
      homeWaypoint: homeWaypoint,
      name: name,
    );
    await refreshFleet();
  }

  Future<void> deleteRobot(String robotId) async {
    final api = _api;
    if (api == null) return;
    await api.deleteRobot(robotId);
    await refreshFleet();
  }

  Future<void> decommissionRobot(String robotId) async {
    final api = _api;
    if (api == null) return;
    await api.decommissionRobot(robotId);
    await refreshFleet();
  }

  Future<void> sendNavCommand({
    required String robotId,
    required String action,
    String? parkingWaypoint,
    double? x,
    double? y,
    double? yaw,
  }) async {
    final api = _api;
    if (api == null) return;
    await api.sendFleetNavCommand(
      robotId: robotId,
      action: action,
      levelId: _selectedLevelId,
      parkingWaypoint: parkingWaypoint,
      x: x,
      y: y,
      yaw: yaw,
    );
    await refreshRobotsOnly();
  }

  // Workflows / RMF Task Actions
  Future<void> dispatchTask({
    required String workflowId,
    required String fleet,
    String? robot,
  }) async {
    final api = _api;
    if (api == null) return;
    await api.submitMission(
      workflowId: workflowId,
      fleet: fleet,
      robot: robot,
    );
    await refreshFleet();
  }

  Future<Map<String, dynamic>> dispatchRmfTask({
    required String category, // 'patrol', 'delivery', 'clean', 'charge_battery'
    required Map<String, dynamic> description,
    String? fleetName,
    String? robotName,
  }) async {
    final api = _api;
    if (api == null) return {};
    final res = await api.dispatchRmfTask(
      category: category,
      description: description,
      fleetName: fleetName,
      robotName: robotName,
    );
    await refreshFleet();
    return res;
  }

  static final RegExp _uuidRegex = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  Future<void> cancelRmfTask(String taskId) async {
    final api = _api;
    if (api == null) return;
    if (_uuidRegex.hasMatch(taskId)) {
      await api.cancelMission(taskId);
    } else {
      await api.cancelRmfTask(taskId);
    }
    await refreshFleet();
  }

  Future<void> cancelTask(String missionId) async {
    final api = _api;
    if (api == null) return;
    await api.cancelMission(missionId);
    await refreshFleet();
  }

  // --- Robot Direct IP Mapping ---
  final Map<String, String> _robotIps = {};
  Map<String, String> get robotIps => Map.unmodifiable(_robotIps);

  void registerRobotIp(String robotId, String ip) {
    _robotIps[robotId] = ip;
    notifyListeners();
    _store.load().then((saved) {
      if (saved != null) {
        final updated = SavedRobot(
          name: saved.name,
          ip: saved.ip,
          fleetServerHost: saved.fleetServerHost,
          fleetServerPort: saved.fleetServerPort,
          isFleetMode: saved.isFleetMode,
          fleetAuthToken: saved.fleetAuthToken,
          fleetRobotIps: _robotIps,
        );
        _store.save(updated);
      }
    });
  }

  String? getRobotIp(String robotId) => _robotIps[robotId];

  // --- Robot Heartbeat / Live Pose Sync ---
  Future<void> reportRobotHeartbeat({
    required String robotId,
    required double x,
    required double y,
    required double yaw,
    double? batteryPercent,
    String mode = 'idle',
    String? levelName,
  }) async {
    final api = _api;
    if (api == null || !_isFleetMode) return;
    try {
      await api.sendHeartbeat(
        robotId: robotId,
        x: x,
        y: y,
        yaw: yaw,
        batteryPercent: batteryPercent,
        mode: mode,
        levelName: levelName ?? selectedLevel?.name,
      );
    } catch (_) {}
  }

  @override
  void dispose() {
    _stopPolling();
    super.dispose();
  }
}
