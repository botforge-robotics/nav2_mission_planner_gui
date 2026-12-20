enum AppConnectionMode {
  directRobot,
  fleetServer,
}

class FleetRobotInfo {
  final String id;
  final String name;
  final String serial;
  final String status; // 'unprovisioned', 'pending', 'active', 'maintenance', 'retired'
  final String? fleet;
  final String? fleetId;
  final String? levelId;
  final String? levelName;
  final String modelId;
  final String driveType;
  final double footprintRadius;
  final List<List<double>>? footprintPolygon;
  final List<String> capabilities;
  final String? dockWaypoint;
  final String? homeWaypoint;
  final double? batteryPercent;
  final String? navMode; // 'HARDWARE', 'MAPPING', 'NAV_READY', 'NAV_ACTIVE'
  final bool isTaskReady;
  final double? x;
  final double? y;
  final double? yaw;
  final String? ip;
  final DateTime? lastSeen;

  const FleetRobotInfo({
    required this.id,
    required this.name,
    required this.serial,
    required this.status,
    this.fleet,
    this.fleetId,
    this.levelId,
    this.levelName,
    this.modelId = 'navpro_mini',
    this.driveType = 'differential',
    this.footprintRadius = 0.165,
    this.footprintPolygon,
    this.capabilities = const [],
    this.dockWaypoint,
    this.homeWaypoint,
    this.batteryPercent,
    this.navMode,
    this.isTaskReady = false,
    this.x,
    this.y,
    this.yaw,
    this.ip,
    this.lastSeen,
  });

  factory FleetRobotInfo.fromJson(Map<String, dynamic> json) {
    final health = json['health'] is Map<String, dynamic>
        ? json['health'] as Map<String, dynamic>
        : null;
    final state = json['state'] is Map<String, dynamic>
        ? json['state'] as Map<String, dynamic>
        : null;
    final pose = json['pose'] is Map<String, dynamic>
        ? json['pose'] as Map<String, dynamic>
        : null;

    List<List<double>>? parsedPolygon;
    final rawPoly = json['footprintPolygon'];
    if (rawPoly is List) {
      final pts = <List<double>>[];
      for (final p in rawPoly) {
        if (p is List && p.length >= 2 && p[0] is num && p[1] is num) {
          pts.add([(p[0] as num).toDouble(), (p[1] as num).toDouble()]);
        }
      }
      if (pts.length >= 3) parsedPolygon = pts;
    }

    final rawCaps = json['capabilities'];
    final caps = rawCaps is List
        ? rawCaps.map((e) => e.toString()).toList()
        : const <String>[];

    return FleetRobotInfo(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? json['serial'] as String? ?? 'Unnamed Robot',
      serial: json['serial'] as String? ?? '',
      status: json['status'] as String? ?? 'unknown',
      fleet: json['fleet'] as String? ?? json['fleetName'] as String?,
      fleetId: json['fleetId'] as String?,
      levelId: json['levelId'] as String?,
      levelName: json['levelName'] as String?,
      modelId: (json['modelId'] as String?)?.isNotEmpty == true
          ? json['modelId'] as String
          : 'navpro_mini',
      driveType: (json['driveType'] as String?)?.isNotEmpty == true
          ? json['driveType'] as String
          : 'differential',
      footprintRadius: (json['footprintRadius'] as num?)?.toDouble() ?? 0.165,
      footprintPolygon: parsedPolygon,
      capabilities: caps,
      dockWaypoint: json['dockWaypoint'] as String?,
      homeWaypoint: json['homeWaypoint'] as String?,
      batteryPercent: (json['battery'] as num?)?.toDouble() ??
          (json['batteryPercent'] as num?)?.toDouble() ??
          (state?['battery'] as num?)?.toDouble(),
      navMode: json['navMode'] as String? ??
          health?['navMode'] as String? ??
          json['mode'] as String?,
      isTaskReady: json['isTaskReady'] == true ||
          json['taskReady'] == true ||
          health?['readyForTasks'] == true,
      x: (pose?['x'] as num?)?.toDouble() ?? (json['x'] as num?)?.toDouble(),
      y: (pose?['y'] as num?)?.toDouble() ?? (json['y'] as num?)?.toDouble(),
      yaw: (pose?['yaw'] as num?)?.toDouble() ?? (json['yaw'] as num?)?.toDouble(),
      ip: _extractIp(json['ip'], json['serial']),
      lastSeen: json['lastSeen'] != null ? DateTime.tryParse(json['lastSeen'].toString()) : null,
    );
  }

  static String? _extractIp(dynamic rawIp, dynamic serial) {
    if (rawIp != null && rawIp.toString().trim().isNotEmpty) {
      return rawIp.toString().trim();
    }
    if (serial != null && serial is String) {
      final matchUnderscores = RegExp(r'(\d{1,3})_(\d{1,3})_(\d{1,3})_(\d{1,3})').firstMatch(serial);
      if (matchUnderscores != null) {
        return '${matchUnderscores.group(1)}.${matchUnderscores.group(2)}.${matchUnderscores.group(3)}.${matchUnderscores.group(4)}';
      }
      final matchDots = RegExp(r'(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})').firstMatch(serial);
      if (matchDots != null) {
        return matchDots.group(1);
      }
    }
    return null;
  }

  bool get isPending => status == 'pending' || status == 'unprovisioned';
  bool get isActive => status == 'active';
  bool get isCharging =>
      navMode?.toLowerCase() == 'charging' || status.toLowerCase() == 'charging';
  bool get isOnline {
    if (isPending || status == 'retired') return false;
    final m = (navMode ?? '').toLowerCase();
    if (m.isEmpty || m == 'offline') return false;
    if (lastSeen != null &&
        DateTime.now().toUtc().difference(lastSeen!.toUtc()).inSeconds > 20) {
      return false;
    }
    return true;
  }
}

class FleetLevelInfo {
  final String id;
  final String name;
  final String buildingId;
  final String imageUrl;
  final double metersPerPixel;
  final double originX;
  final double originY;
  final double elevation;

  const FleetLevelInfo({
    required this.id,
    required this.name,
    required this.buildingId,
    required this.imageUrl,
    this.metersPerPixel = 0.05,
    this.originX = 0.0,
    this.originY = 0.0,
    this.elevation = 0.0,
  });

  factory FleetLevelInfo.fromJson(Map<String, dynamic> json) {
    return FleetLevelInfo(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? 'Floor',
      buildingId: json['buildingId'] as String? ?? '',
      imageUrl: json['imageUrl'] as String? ?? '',
      metersPerPixel: (json['metersPerPixel'] as num?)?.toDouble() ?? 0.05,
      originX: (json['originX'] as num?)?.toDouble() ?? 0.0,
      originY: (json['originY'] as num?)?.toDouble() ?? 0.0,
      elevation: (json['elevation'] as num?)?.toDouble() ?? 0.0,
    );
  }
}

class FleetInfo {
  final String id;
  final String name;
  final int robotCount;

  const FleetInfo({
    required this.id,
    required this.name,
    this.robotCount = 0,
  });

  factory FleetInfo.fromJson(Map<String, dynamic> json) {
    return FleetInfo(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? '',
      robotCount: json['robotCount'] as int? ?? 0,
    );
  }
}
