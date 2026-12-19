import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:geometry_msgs/msg.dart' as geometry_msgs;
import 'package:nav_msgs/msg.dart' as nav_msgs;
import 'package:ros2_api/ros2_api.dart';
import 'package:sensor_msgs/msg.dart' as sensor_msgs;
import 'package:std_msgs/msg.dart' as std_msgs;

import 'package:tf2_msgs/msg.dart' as tf2_msgs;
import '../widgets/map/not_localized_banner.dart';

/// power_supply_status values, straight off the ROS2 sensor_msgs/BatteryState
/// standard — same mapping navpromini_sdk's ros_bridge.py._CHARGE already
/// uses on the robot side, mirrored here rather than reinvented.
enum ChargeStatus { unknown, charging, discharging, notCharging, full }

ChargeStatus _chargeStatusOf(int value) => switch (value) {
      1 => ChargeStatus.charging,
      2 => ChargeStatus.discharging,
      3 => ChargeStatus.notCharging,
      4 => ChargeStatus.full,
      _ => ChargeStatus.unknown,
    };

/// Live telemetry via direct rosbridge topic subscriptions — the app's
/// primary data path, independent of navpromini_sdk (see ConnectionProvider
/// and navpromini-sdk-is-optional-not-gateway in project memory). Every
/// field starts null and stays null until its topic actually publishes —
/// "no data yet" is a real, distinct state from a zero/default that could be
/// mistaken for a real reading, the same convention RosBridge's own cache
/// uses on the robot side.
class RobotTelemetryProvider extends ChangeNotifier {
  RobotTelemetryProvider([this._ros2]) {
    if (_ros2 != null) _subscribe();
  }

  Ros2? _ros2;
  Ros2? get ros2 => _ros2;
  final List<Subscriber> _subscribers = [];

  void updateRos2(Ros2? newRos2) {
    if (_ros2 == newRos2) return;
    for (final s in _subscribers) {
      s.unsubscribe();
    }
    _subscribers.clear();
    _ros2 = newRos2;
    if (_ros2 != null) {
      _subscribe();
    }
    notifyListeners();
  }

  double? batteryPercentage;

  /// Formats battery percentage with up to 2 decimal places:
  /// e.g. '99.8%' or '99.85%', avoiding premature rounding to '100%' unless >= 99.95%.
  String formatBatteryPercent({bool withSymbol = true}) {
    final b = batteryPercentage;
    if (b == null) return '--${withSymbol ? '%' : ''}';
    final sym = withSymbol ? '%' : '';
    if (b >= 99.95) return '100$sym';
    if (b.truncateToDouble() == b) return '${b.toInt()}$sym';
    final fixed2 = b.toStringAsFixed(2);
    if (fixed2.endsWith('0')) {
      return '${b.toStringAsFixed(1)}$sym';
    }
    return '$fixed2$sym';
  }
  ChargeStatus? chargeStatus;
  double? linearSpeedMps;
  double? compassHeadingRad;
  DateTime _lastCompassNotify = DateTime.fromMillisecondsSinceEpoch(0);

  /// Standard compass bearing in degrees [0, 360) clockwise from North
  /// (converted from ENU yaw where 0 = East, pi/2 = North).
  double? get compassBearingDeg {
    final rad = compassHeadingRad;
    if (rad == null) return null;
    final deg = 90.0 - (rad * 180.0 / pi);
    return ((deg % 360.0) + 360.0) % 360.0;
  }

  /// 8-point cardinal direction label (N, NE, E, SE, S, SW, W, NW).
  String get compassCardinal {
    final deg = compassBearingDeg;
    if (deg == null) return '—';
    const dirs = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
    return dirs[((deg + 22.5) / 45.0).floor() % 8];
  }
  bool localized = false;
  double covX = 0.0;
  double covY = 0.0;
  double covYaw = 0.0;

  /// Localization quality: 'healthy', 'degraded', or 'unlocalized'
  String get localizationHealth {
    if (!localized || rawPose == null) return 'unlocalized';
    if (covX > 0.15 || covY > 0.15 || covYaw > 0.12) return 'degraded';
    return 'healthy';
  }

  String? dockStatus;
  bool inDockZone = false;

  /// True if robot is physically docked, charging, or inside the dock safety zone.
  /// Used to prevent accidental manual teleop from disturbing dock alignment.
  bool get isTeleopBlockedInDock =>
      !isMappingMode &&
      (inDockZone ||
          dockStatus == 'docked' ||
          dockStatus == 'charging' ||
          dockStatus == 'full');

  /// True when the robot is actively charging, full on the dock, or docked.
  /// Prevents 100% float/trickle BMS toggling from flickering UI between charging and idle.
  bool get isDockedOrCharging =>
      chargeStatus == ChargeStatus.charging ||
      chargeStatus == ChargeStatus.full ||
      dockStatus == 'docked' ||
      dockStatus == 'charging' ||
      dockStatus == 'full';
  Map<String, dynamic>? batteryDetail;
  double? batteryTemperature;
  double? cpuTemperature;
  double? cpuLoad;

  void updateSystemMetrics({double? cpuLoadPct, double? cpuTempC, double? batteryTempC}) {
    bool changed = false;
    if (cpuLoadPct != null && cpuLoadPct != cpuLoad) {
      cpuLoad = cpuLoadPct;
      changed = true;
    }
    if (cpuTempC != null && cpuTempC != cpuTemperature) {
      cpuTemperature = cpuTempC;
      changed = true;
    }
    if (batteryTempC != null && batteryTempC != batteryTemperature) {
      batteryTemperature = batteryTempC;
      changed = true;
    }
    if (changed) notifyListeners();
  }

  double? poseX;
  double? poseY;


  geometry_msgs.PoseWithCovarianceStamped? rawPose;
  nav_msgs.Path? currentPath;

  void clearPath() {
    if (currentPath != null) {
      currentPath = null;
      notifyListeners();
    }
  }

  /// Yaw, radians, derived from `/amcl_pose`'s quaternion — same formula
  /// `occupancy_grid_view.dart`'s painter already uses for the robot marker,
  /// mirrored here rather than shared, since one is ROS-message-shaped math
  /// and the other is a provider field with no natural common module yet.
  double? poseTheta;

  double? odomX;
  double? odomY;
  double? odomTheta;
  nav_msgs.Odometry? rawOdom;

  bool isMappingMode = false;
  ({double x, double y, double theta})? _mapOdomTransform;

  void resetForMapping() {
    isMappingMode = true;
    inDockZone = false;
    localized = false;
    rawPose = null;
    _mapOdomTransform = null;
    poseX = odomX;
    poseY = odomY;
    poseTheta = odomTheta;
    notifyListeners();
  }

  void exitMappingMode() {
    isMappingMode = false;
    notifyListeners();
  }

  void _updateCalculatedPose() {
    if (isMappingMode) {
      final ox = odomX;
      final oy = odomY;
      if (ox == null || oy == null) return;
      final tf = _mapOdomTransform;
      if (tf != null) {
        final c = cos(tf.theta), s = sin(tf.theta);
        poseX = tf.x + c * ox - s * oy;
        poseY = tf.y + s * ox + c * oy;
        poseTheta = tf.theta + (odomTheta ?? 0.0);
      } else {
        poseX = ox;
        poseY = oy;
        poseTheta = odomTheta;
      }
      notifyListeners();
      return;
    }
    if (!localized && rawPose == null) {
      final ox = odomX;
      final oy = odomY;
      if (ox == null || oy == null) return;
      final tf = _mapOdomTransform;
      if (tf != null) {
        final c = cos(tf.theta), s = sin(tf.theta);
        poseX = tf.x + c * ox - s * oy;
        poseY = tf.y + s * ox + c * oy;
        poseTheta = tf.theta + (odomTheta ?? 0.0);
      } else {
        poseX = ox;
        poseY = oy;
        poseTheta = odomTheta;
      }
      notifyListeners();
    }
  }

  geometry_msgs.PoseWithCovarianceStamped? get rawOdomPose {
    final o = rawOdom;
    if (o == null) return null;
    return geometry_msgs.PoseWithCovarianceStamped()
      ..header = o.header
      ..pose = o.pose;
  }

  void _subscribe() {
    final ros2 = _ros2;
    if (ros2 == null) return;
    _subscribers.addAll([
      Subscriber<tf2_msgs.TFMessage>(
        name: '/tf',
        type: tf2_msgs.TFMessage().fullType,
        ros2: ros2,
        prototype: tf2_msgs.TFMessage(),
        callback: (msg) {
          for (final t in msg.transforms) {
            final parent = t.header.frame_id.replaceAll('/', '');
            final child = t.child_frame_id.replaceAll('/', '');
            if (parent == 'map' && child == 'odom') {
              final tr = t.transform;
              final q = tr.rotation;
              final yaw = atan2(
                  2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.y * q.y + q.z * q.z));
              _mapOdomTransform = (
                x: tr.translation.x,
                y: tr.translation.y,
                theta: yaw,
              );
              _updateCalculatedPose();
              return;
            }
          }
        },
      ),
      Subscriber<sensor_msgs.BatteryState>(
        name: '/battery/state',
        type: sensor_msgs.BatteryState().fullType,
        ros2: ros2,
        prototype: sensor_msgs.BatteryState(),
        callback: (msg) {
          // sensor_msgs/BatteryState.percentage is conventionally a 0-1
          // fraction; some stacks report 0-100 directly. Same normalization
          // navpromini_sdk's own ros_bridge.py._on_battery already applies
          // on the robot side, mirrored here rather than assuming one
          // convention.
          final pct = msg.percentage;
          batteryPercentage = pct <= 1.0 ? pct * 100.0 : pct;
          chargeStatus = _chargeStatusOf(msg.power_supply_status);
          if (!msg.temperature.isNaN &&
              msg.temperature > -40 &&
              msg.temperature < 150) {
            batteryTemperature = msg.temperature;
          }
          notifyListeners();
        },
      ),
      Subscriber<nav_msgs.Odometry>(
        name: '/odom',
        type: nav_msgs.Odometry().fullType,
        ros2: ros2,
        prototype: nav_msgs.Odometry(),
        qos: const {'reliability': 'best_effort'},
        callback: (msg) {
          linearSpeedMps = msg.twist.twist.linear.x;
          rawOdom = msg;
          odomX = msg.pose.pose.position.x;
          odomY = msg.pose.pose.position.y;
          final q = msg.pose.pose.orientation;
          odomTheta = atan2(
              2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.y * q.y + q.z * q.z));
          _updateCalculatedPose();
        },
      ),
      Subscriber<geometry_msgs.PoseWithCovarianceStamped>(
        name: '/pose',
        type: geometry_msgs.PoseWithCovarianceStamped().fullType,
        ros2: ros2,
        prototype: geometry_msgs.PoseWithCovarianceStamped(),
        callback: (msg) {
          rawPose = msg;
          poseX = msg.pose.pose.position.x;
          poseY = msg.pose.pose.position.y;
          final q = msg.pose.pose.orientation;
          poseTheta = atan2(
              2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.y * q.y + q.z * q.z));
          notifyListeners();
        },
      ),
      Subscriber<geometry_msgs.PoseWithCovarianceStamped>(
        name: '/amcl_pose',
        type: geometry_msgs.PoseWithCovarianceStamped().fullType,
        ros2: ros2,
        prototype: geometry_msgs.PoseWithCovarianceStamped(),
        // AMCL publishes /amcl_pose with TRANSIENT_LOCAL durability — without
        // matching durability, a reconnecting or stationary subscriber never
        // receives the latched pose until the robot physically moves.
        qos: const {'durability': 'transient_local'},
        callback: (msg) {
          final cov = msg.pose.covariance;
          covX = (cov.isNotEmpty) ? cov[0] : 0.0;
          covY = (cov.length > 7) ? cov[7] : 0.0;
          covYaw = (cov.length > 35) ? cov[35] : 0.0;
          // When particle dispersion/drift happens, variance rises (> 0.35 m^2 or yaw > 0.35 rad^2)
          final isAccurate = (covX <= 0.35 && covY <= 0.35 && covYaw <= 0.35);

          if (localized != isAccurate) {
            localized = isAccurate;
            if (!isAccurate) {
              // Immediately reset dismissal so operator is alerted to relocalize
              dockLocalizeDismissed.value = false;
            }
          }
          rawPose = msg;
          poseX = msg.pose.pose.position.x;
          poseY = msg.pose.pose.position.y;
          final q = msg.pose.pose.orientation;
          poseTheta = atan2(
              2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.y * q.y + q.z * q.z));
          notifyListeners();
        },
      ),
      Subscriber<nav_msgs.Path>(
        name: '/plan',
        type: nav_msgs.Path().fullType,
        ros2: ros2,
        prototype: nav_msgs.Path(),
        callback: (msg) {
          if (msg.poses.isEmpty) {
            if (currentPath != null) {
              currentPath = null;
              notifyListeners();
            }
          } else {
            currentPath = msg;
            notifyListeners();
          }
        },
      ),
      Subscriber<std_msgs.StringMessage>(
        name: '/dock_status',
        type: std_msgs.StringMessage().fullType,
        ros2: ros2,
        prototype: std_msgs.StringMessage(),
        callback: (msg) {
          dockStatus = msg.data;
          notifyListeners();
        },
      ),
      Subscriber<std_msgs.Bool>(
        name: '/dock/in_dock_zone',
        type: std_msgs.Bool().fullType,
        ros2: ros2,
        prototype: std_msgs.Bool(),
        callback: (msg) {
          inDockZone = msg.data;
          notifyListeners();
        },
      ),
      Subscriber<std_msgs.StringMessage>(
        name: '/battery/info',
        type: std_msgs.StringMessage().fullType,
        ros2: ros2,
        prototype: std_msgs.StringMessage(),
        callback: (msg) {
          try {
            batteryDetail = jsonDecode(msg.data) as Map<String, dynamic>?;
            notifyListeners();
          } catch (_) {}
        },
      ),
      Subscriber<std_msgs.Float64>(
        name: '/imu/heading',
        type: std_msgs.Float64().fullType,
        ros2: ros2,
        prototype: std_msgs.Float64(),
        callback: (msg) {
          final next = msg.data.toDouble();
          if (next.isNaN || next.isInfinite) return;
          final prev = compassHeadingRad;
          final now = DateTime.now();
          if (prev == null ||
              ((next - prev).abs() >= 0.015 &&
                  now.difference(_lastCompassNotify).inMilliseconds >= 80)) {
            compassHeadingRad = next;
            _lastCompassNotify = now;
            notifyListeners();
          } else {
            compassHeadingRad = next;
          }
        },
      ),
    ]);
  }

  @override
  void dispose() {
    for (final s in _subscribers) {
      s.unsubscribe();
    }
    super.dispose();
  }
}
