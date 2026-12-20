import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import '../models/fleet_models.dart';

class FleetApiException implements Exception {
  final int status;
  final String message;
  const FleetApiException(this.status, this.message);
  @override
  String toString() => 'FleetApiException($status): $message';
}

class FleetApiService {
  final String serverHost;
  final int port;
  String? token;
  Future<String?> Function()? onTokenExpired;

  FleetApiService({
    required this.serverHost,
    this.port = 80,
    this.token,
    this.onTokenExpired,
  });

  void setToken(String? newToken) {
    token = newToken;
  }

  String get baseUrl => port == 80 ? 'http://$serverHost' : 'http://$serverHost:$port';

  Map<String, String> get _headers {
    final headers = {'Content-Type': 'application/json'};
    if (token != null && token!.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    return headers;
  }

  Future<bool> _tryRefreshToken() async {
    if (onTokenExpired != null) {
      try {
        final newToken = await onTokenExpired!();
        if (newToken != null && newToken.isNotEmpty) {
          token = newToken;
          return true;
        }
      } catch (_) {}
    }
    // Fallback direct auto-login if using default admin
    try {
      final res = await login('admin', 'navpro-admin');
      final newToken = res['token'] as String?;
      if (newToken != null && newToken.isNotEmpty) {
        token = newToken;
        return true;
      }
    } catch (_) {}
    return false;
  }

  Future<dynamic> _get(String path, {Map<String, String>? query, Duration? timeout, bool allowRetry = true}) async {
    final uri = Uri.parse('$baseUrl$path').replace(queryParameters: query);
    try {
      final res = await http.get(uri, headers: _headers).timeout(timeout ?? const Duration(seconds: 12));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        if (res.body.isEmpty) return null;
        return jsonDecode(res.body);
      }
      if (res.statusCode == 401 && allowRetry) {
        final refreshed = await _tryRefreshToken();
        if (refreshed) {
          return await _get(path, query: query, timeout: timeout, allowRetry: false);
        }
      }
      throw FleetApiException(res.statusCode, 'GET $path failed: ${res.body}');
    } catch (e) {
      if (e is FleetApiException) rethrow;
      throw FleetApiException(0, 'Failed to connect to Fleet Server at $baseUrl: $e');
    }
  }

  Future<dynamic> _post(String path, {dynamic body, Duration? timeout, bool allowRetry = true}) async {
    final uri = Uri.parse('$baseUrl$path');
    try {
      final res = await http.post(
        uri,
        headers: _headers,
        body: body != null ? jsonEncode(body) : null,
      ).timeout(timeout ?? const Duration(seconds: 15));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        if (res.body.isEmpty) return null;
        return jsonDecode(res.body);
      }
      if (res.statusCode == 401 && allowRetry && path != '/api/v1/auth/login') {
        final refreshed = await _tryRefreshToken();
        if (refreshed) {
          return await _post(path, body: body, timeout: timeout, allowRetry: false);
        }
      }
      throw FleetApiException(res.statusCode, 'POST $path failed: ${res.body}');
    } catch (e) {
      if (e is FleetApiException) rethrow;
      throw FleetApiException(0, 'Failed to connect to Fleet Server at $baseUrl: $e');
    }
  }

  Future<dynamic> _put(String path, {dynamic body, Duration? timeout, bool allowRetry = true}) async {
    final uri = Uri.parse('$baseUrl$path');
    try {
      final res = await http.put(
        uri,
        headers: _headers,
        body: body != null ? jsonEncode(body) : null,
      ).timeout(timeout ?? const Duration(seconds: 15));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        if (res.body.isEmpty) return null;
        return jsonDecode(res.body);
      }
      if (res.statusCode == 401 && allowRetry) {
        final refreshed = await _tryRefreshToken();
        if (refreshed) {
          return await _put(path, body: body, timeout: timeout, allowRetry: false);
        }
      }
      throw FleetApiException(res.statusCode, 'PUT $path failed: ${res.body}');
    } catch (e) {
      if (e is FleetApiException) rethrow;
      throw FleetApiException(0, 'Failed to connect to Fleet Server at $baseUrl: $e');
    }
  }

  Future<dynamic> _patch(String path, {dynamic body, Duration? timeout, bool allowRetry = true}) async {
    final uri = Uri.parse('$baseUrl$path');
    try {
      final res = await http.patch(
        uri,
        headers: _headers,
        body: body != null ? jsonEncode(body) : null,
      ).timeout(timeout ?? const Duration(seconds: 15));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        if (res.body.isEmpty) return null;
        return jsonDecode(res.body);
      }
      if (res.statusCode == 401 && allowRetry) {
        final refreshed = await _tryRefreshToken();
        if (refreshed) {
          return await _patch(path, body: body, timeout: timeout, allowRetry: false);
        }
      }
      throw FleetApiException(res.statusCode, 'PATCH $path failed: ${res.body}');
    } catch (e) {
      if (e is FleetApiException) rethrow;
      throw FleetApiException(0, 'Failed to connect to Fleet Server at $baseUrl: $e');
    }
  }

  Future<dynamic> _delete(String path, {Duration? timeout, bool allowRetry = true}) async {
    final uri = Uri.parse('$baseUrl$path');
    try {
      final res = await http.delete(uri, headers: _headers).timeout(timeout ?? const Duration(seconds: 15));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        if (res.body.isEmpty) return null;
        return jsonDecode(res.body);
      }
      if (res.statusCode == 401 && allowRetry) {
        final refreshed = await _tryRefreshToken();
        if (refreshed) {
          return await _delete(path, timeout: timeout, allowRetry: false);
        }
      }
      throw FleetApiException(res.statusCode, 'DELETE $path failed: ${res.body}');
    } catch (e) {
      if (e is FleetApiException) rethrow;
      throw FleetApiException(0, 'Failed to connect to Fleet Server at $baseUrl: $e');
    }
  }

  Future<void> updateRobotTransform({
    required String robotId,
    required String levelId,
    required double x,
    required double y,
    required double yaw,
    required double scale,
  }) async {
    await _put('/api/v1/robots/$robotId/transforms/$levelId', body: {
      'x': x,
      'y': y,
      'yaw': yaw,
      'scale': scale,
    });
  }

  // --- Auth ---
  Future<Map<String, dynamic>> login(String username, String password) async {
    final res = await _post('/api/v1/auth/login', body: {
      'username': username,
      'password': password,
    });
    return res as Map<String, dynamic>;
  }

  // --- Robots & Commissioning ---
  Future<List<FleetRobotInfo>> getRobots({String? fleet, String? status}) async {
    final query = <String, String>{};
    if (fleet != null) query['fleet'] = fleet;
    if (status != null) query['status'] = status;
    final res = await _get('/api/v1/robots', query: query);
    if (res is List) {
      return res.map((item) => FleetRobotInfo.fromJson(item as Map<String, dynamic>)).toList();
    }
    return [];
  }

  Future<FleetRobotInfo> getRobot(String robotId) async {
    final res = await _get('/api/v1/robots/$robotId');
    return FleetRobotInfo.fromJson(res as Map<String, dynamic>);
  }

  Future<void> activateRobot({
    required String robotId,
    required String fleetId,
    required String levelId,
    String? name,
    String? dockWaypoint,
    String? homeWaypoint,
    bool startNav = true,
  }) async {
    await _post('/api/v1/robots/$robotId/activate', body: {
      'fleetId': fleetId,
      'levelId': levelId,
      if (name != null) 'name': name,
      if (dockWaypoint != null) 'dockWaypoint': dockWaypoint,
      if (homeWaypoint != null) 'homeWaypoint': homeWaypoint,
      'startNav': startNav,
    });
  }

  Future<void> decommissionRobot(String robotId) async {
    await _post('/api/v1/robots/$robotId/decommission');
  }

  Future<void> updateRobot(
    String robotId, {
    String? levelId,
    String? dockWaypoint,
    String? homeWaypoint,
    String? name,
  }) async {
    await _patch('/api/v1/robots/$robotId', body: {
      if (levelId != null && levelId.isNotEmpty) 'levelId': levelId,
      if (dockWaypoint != null) 'dockWaypoint': dockWaypoint,
      if (homeWaypoint != null) 'homeWaypoint': homeWaypoint,
      if (name != null && name.isNotEmpty) 'name': name,
    });
  }

  Future<FleetRobotInfo> createRobot({
    required String serial,
    required String name,
    String? fleetId,
    String? levelId,
    String? dockWaypoint,
    String? homeWaypoint,
    String status = 'active',
  }) async {
    final res = await _post('/api/v1/robots', body: {
      'serial': serial,
      'name': name,
      if (fleetId != null && fleetId.isNotEmpty) 'fleetId': fleetId,
      if (levelId != null && levelId.isNotEmpty) 'levelId': levelId,
      if (dockWaypoint != null && dockWaypoint.isNotEmpty) 'dockWaypoint': dockWaypoint,
      if (homeWaypoint != null && homeWaypoint.isNotEmpty) 'homeWaypoint': homeWaypoint,
      'status': status,
    });
    return FleetRobotInfo.fromJson(res as Map<String, dynamic>);
  }

  Future<void> deleteRobot(String robotId) async {
    await _delete('/api/v1/robots/$robotId');
  }

  Future<void> sendFleetNavCommand({
    required String robotId,
    required String action, // 'start_nav', 'stop_nav', 'set_pose'
    String? levelId,
    String? parkingWaypoint,
    double? x,
    double? y,
    double? yaw,
  }) async {
    await _post('/api/v1/robots/$robotId/nav', body: {
      'action': action,
      if (levelId != null) 'levelId': levelId,
      if (parkingWaypoint != null) 'parkingWaypoint': parkingWaypoint,
      if (x != null) 'x': x,
      if (y != null) 'y': y,
      if (yaw != null) 'yaw': yaw,
    });
  }

  // --- Levels & Multi-Floor ---
  Future<List<FleetLevelInfo>> getLevels() async {
    final res = await _get('/api/v1/levels');
    if (res is List) {
      return res.map((item) => FleetLevelInfo.fromJson(item as Map<String, dynamic>)).toList();
    }
    return [];
  }

  Future<FleetLevelInfo> createLevel({
    required String name,
    double elevation = 0.0,
    String? buildingId,
  }) async {
    final res = await _post('/api/v1/levels', body: {
      'name': name,
      'elevation': elevation,
      if (buildingId != null && buildingId.isNotEmpty) 'buildingId': buildingId,
    });
    return FleetLevelInfo.fromJson(res as Map<String, dynamic>);
  }

  Future<List<Map<String, dynamic>>> getLevelWaypoints(String levelId, {bool parkingOnly = false}) async {
    final res = await _get('/api/v1/levels/$levelId/waypoints', query: {
      'parking': parkingOnly ? '1' : '0',
    });
    if (res is List) {
      return res.cast<Map<String, dynamic>>();
    }
    return [];
  }

  // --- Fleets ---
  Future<List<FleetInfo>> getFleets() async {
    final res = await _get('/api/v1/fleets');
    if (res is List) {
      return res.map((item) => FleetInfo.fromJson(item as Map<String, dynamic>)).toList();
    }
    return [];
  }

  // --- Site & Traffic Graph ---
  Future<List<Map<String, dynamic>>> getBuildings() async {
    final res = await _get('/api/v1/buildings');
    if (res is List) return res.cast<Map<String, dynamic>>();
    return [];
  }

  Future<Map<String, dynamic>> getBuildingGraph([String? buildingId]) async {
    if (buildingId != null && buildingId.isNotEmpty) {
      final res = await _get('/api/v1/buildings/$buildingId/graph');
      return res as Map<String, dynamic>? ?? {};
    }
    final buildings = await getBuildings();
    if (buildings.isNotEmpty) {
      final id = buildings.first['id'] as String;
      final res = await _get('/api/v1/buildings/$id/graph');
      return res as Map<String, dynamic>? ?? {};
    }
    return {};
  }

  Future<Map<String, dynamic>> updateBuildingGraph(String buildingId, Map<String, dynamic> graph) async {
    final res = await _post('/api/v1/buildings/$buildingId/graph', body: graph);
    return res as Map<String, dynamic>? ?? {};
  }

  Future<Map<String, dynamic>> applyBuilding() async {
    final res = await _post('/api/v1/site/apply-building');
    return res as Map<String, dynamic>? ?? {};
  }

  Future<Map<String, dynamic>> importBuildingYaml(String buildingYaml, {String? buildingName}) async {
    final res = await _post('/api/v1/site/import-building', body: {
      'buildingYaml': buildingYaml,
      if (buildingName != null) 'buildingName': buildingName,
    });
    return res as Map<String, dynamic>? ?? {};
  }

  Future<void> uploadBuildingYaml(String yamlContent) async {
    await importBuildingYaml(yamlContent);
  }

  Future<void> reloadTrafficGraph() async {
    await _post('/api/v1/site/reload-traffic-editor');
  }

  // --- Fleet Mapping & Mode Control ---
  Future<Map<String, dynamic>> sendRobotMappingCommand(
    String robotId,
    String action, {
    String? mapName,
    String? levelId,
    String? levelName,
  }) async {
    final res = await _post('/api/v1/robots/$robotId/mapping', body: {
      'action': action,
      if (mapName != null) 'mapName': mapName,
      if (levelId != null && levelId.isNotEmpty) 'levelId': levelId,
      if (levelName != null && levelName.isNotEmpty) 'levelName': levelName,
    });
    return res as Map<String, dynamic>? ?? {};
  }

  Future<Map<String, dynamic>> getRobotMappingStatus(String robotId) async {
    final res = await _get('/api/v1/robots/$robotId/mapping/status');
    return res as Map<String, dynamic>? ?? {};
  }

  Future<Uint8List?> getRobotMappingPreviewBytes(String robotId) async {
    try {
      final resp = await http
          .get(
            Uri.parse('$baseUrl/api/v1/robots/$robotId/mapping/preview'),
            headers: _headers,
          )
          .timeout(const Duration(seconds: 4));
      if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
        return resp.bodyBytes;
      }
    } catch (_) {}
    return null;
  }

  Future<void> sendRobotTeleop(
    String robotId,
    double linear,
    double angular,
  ) async {
    final clampedLin = linear.clamp(-0.15, 0.15).toDouble();
    final clampedAng = angular.clamp(-1.5, 1.5).toDouble();
    await _post('/api/v1/robots/$robotId/teleop', body: {
      'linear': clampedLin,
      'angular': clampedAng,
    });
  }

  // --- Workflows & RMF Tasks ---
  Future<List<Map<String, dynamic>>> getWorkflows() async {
    final res = await _get('/api/v1/workflows');
    if (res is List) return res.cast<Map<String, dynamic>>();
    return [];
  }

  Future<Map<String, dynamic>> submitMission({
    required String workflowId,
    required String fleet,
    String? robot,
    int? version,
  }) async {
    final res = await _post(
      '/api/v1/missions',
      body: {
        'workflowId': workflowId,
        'fleet': fleet,
        if (robot != null) 'robot': robot,
        if (version != null) 'version': version,
      },
      timeout: const Duration(seconds: 25),
    );
    return res as Map<String, dynamic>;
  }

  Future<List<Map<String, dynamic>>> getActiveMissions() async {
    final res = await _get('/api/v1/missions');
    if (res is List) return res.cast<Map<String, dynamic>>();
    return [];
  }

  /// Fetches a single mission's current status by ID.
  Future<Map<String, dynamic>> getMission(String missionId) async {
    final res = await _get('/api/v1/missions/$missionId');
    return res as Map<String, dynamic>? ?? {};
  }

  Future<void> cancelMission(String missionId) async {
    await _post('/api/v1/missions/$missionId/cancel');
  }

  // --- Open-RMF Task Dispatching ---
  Future<Map<String, dynamic>> dispatchRmfTask({
    required String category, // 'patrol', 'delivery', 'clean', 'charge_battery'
    required Map<String, dynamic> description,
    String? fleetName,
    String? robotName,
  }) async {
    final payload = {
      'type': 'dispatch_task_request',
      'request': {
        'category': category,
        'description': description,
        if (fleetName != null && fleetName.isNotEmpty) 'fleet_name': fleetName,
        if (robotName != null && robotName.isNotEmpty) 'robot_name': robotName,
      },
    };
    final res = await _post(
      '/rmf/tasks/dispatch_task',
      body: payload,
      timeout: const Duration(seconds: 25),
    );
    return res as Map<String, dynamic>? ?? {};
  }

  Future<void> cancelRmfTask(String taskId) async {
    await _post('/rmf/tasks/cancel_task', body: {
      'type': 'cancel_task_request',
      'task_id': taskId,
    });
  }

  Future<List<Map<String, dynamic>>> getRmfTasks({int limit = 30}) async {
    final res = await _get('/rmf/tasks', query: {'limit': '$limit'});
    if (res is List) {
      return res.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
    }
    return [];
  }

  // --- Robot Heartbeat / Telemetry Sync ---
  Future<void> sendHeartbeat({
    required String robotId,
    required double x,
    required double y,
    required double yaw,
    double? batteryPercent,
    String mode = 'idle',
    String? levelName,
  }) async {
    await _post('/api/v1/robots/$robotId/heartbeat', body: {
      'pose': {
        'x': x,
        'y': y,
        'yaw': yaw,
        if (levelName != null && levelName.isNotEmpty) 'levelName': levelName,
      },
      if (batteryPercent != null) 'batterySoc': batteryPercent,
      'mode': mode,
    });
  }

  // --- Workflow & Mission Persistence on Fleet Server ---
  Future<Map<String, dynamic>> saveWorkflow(Map<String, dynamic> workflowData) async {
    final res = await _post('/api/v1/workflows', body: workflowData);
    return res as Map<String, dynamic>? ?? {};
  }

  Future<Map<String, dynamic>> saveFleetDockPose({
    required double x,
    required double y,
    double theta = 0.0,
    String? dockName,
    String? levelName,
    String? robotId,
  }) async {
    final res = await _post('/api/v1/site/dock-pose', body: {
      'x': x,
      'y': y,
      'theta': theta,
      if (dockName != null) 'dockName': dockName,
      if (levelName != null) 'levelName': levelName,
      if (robotId != null) 'robotId': robotId,
    });
    return res as Map<String, dynamic>? ?? {};
  }

  // --- Devices / Physical Lifts & Doors ---
  Future<List<Map<String, dynamic>>> getDevices() async {
    final res = await _get('/api/v1/devices');
    if (res is List) {
      return res.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
    }
    return [];
  }

  Future<Map<String, dynamic>> linkDeviceHardware({
    required String name,
    required String type, // 'lift' or 'door'
    required String transport, // 'rmf-only', 'http', 'mqtt'
    String? endpointUrl,
    String? openPath,
    String? closePath,
    String? authHeader,
    String? brokerUrl,
    String? topicCmd,
    String? topicState,
    String? liftName,
    String? doorName,
    double? doorCloseTimeoutSec,
  }) async {
    final res = await _post('/api/v1/devices/link', body: {
      'name': name,
      'type': type,
      'transport': transport,
      if (endpointUrl != null && endpointUrl.isNotEmpty) 'endpointUrl': endpointUrl,
      if (openPath != null && openPath.isNotEmpty) 'openPath': openPath,
      if (closePath != null && closePath.isNotEmpty) 'closePath': closePath,
      if (authHeader != null && authHeader.isNotEmpty) 'authHeader': authHeader,
      if (brokerUrl != null && brokerUrl.isNotEmpty) 'brokerUrl': brokerUrl,
      if (topicCmd != null && topicCmd.isNotEmpty) 'topicCmd': topicCmd,
      if (topicState != null && topicState.isNotEmpty) 'topicState': topicState,
      if (liftName != null && liftName.isNotEmpty) 'liftName': liftName,
      if (doorName != null && doorName.isNotEmpty) 'doorName': doorName,
      if (doorCloseTimeoutSec != null) 'doorCloseTimeoutSec': doorCloseTimeoutSec,
    });
    return res as Map<String, dynamic>? ?? {};
  }

  Future<Map<String, dynamic>> commandDevice(
    String deviceId,
    String command, {
    Map<String, dynamic>? args,
  }) async {
    final res = await _post('/api/v1/devices/$deviceId/command', body: {
      'command': command,
      if (args != null) 'args': args,
    });
    return res as Map<String, dynamic>? ?? {};
  }

  Future<Map<String, dynamic>> getDeviceStatus(String deviceId) async {
    final res = await _get('/api/v1/devices/$deviceId/status');
    return res as Map<String, dynamic>? ?? {};
  }

  Future<void> deleteDevice(String deviceId) async {
    await _delete('/api/v1/devices/$deviceId');
  }
}

