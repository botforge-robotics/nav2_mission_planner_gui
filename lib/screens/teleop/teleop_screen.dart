import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:geometry_msgs/msg.dart' as geometry_msgs;
import 'package:nav_msgs/msg.dart' as nav_msgs;
import 'package:provider/provider.dart';
import 'package:ros2_api/ros2_api.dart';

import '../../providers/connection_provider.dart';
import '../../providers/fleet_provider.dart';
import '../../providers/robot_telemetry_provider.dart';
import '../../services/active_map_controller.dart';
import '../../services/dock_pose_controller.dart';
import '../../services/fleet_level_map_loader.dart';
import '../../services/locations_controller.dart';
import '../../services/map_layers_controller.dart';
import '../../services/sdk_api_service.dart';
import '../../models/road_network.dart';
import '../../services/route_estimate_service.dart';
import '../../services/zones_controller.dart';
import '../../services/road_network_controller.dart';
import '../../services/gamepad_service.dart';
import '../settings/gamepad_settings_screen.dart';
import '../../theme/app_theme.dart';
import '../../theme/breakpoints.dart';
import '../../utils/action_feedback.dart';
import '../../utils/localize_at_dock.dart';
import '../../widgets/design/fade_in.dart';
import '../../widgets/design/hud_chip.dart';
import '../../widgets/map/compass_hud.dart';
import '../../widgets/map/not_localized_banner.dart';
import '../../widgets/map/occupancy_grid_view.dart';
import '../../widgets/map/goal_pose_validator.dart';
import '../../widgets/navigation/dock_action_sheet.dart';
import '../../widgets/teleop/drive_pad.dart';
import '../maps/map_view_screen.dart';

/// Reference §9 (Teleoperation): a free-drag analog joystick plus dedicated
/// rotate-left/rotate-right buttons for direct drive; saved-location pins
/// on the live map are tappable to send the robot there (see
/// LocationsController), replacing what used to be a separate "where to
/// go" list section below the controls. Direct drive publishes via
/// navpromini_sdk's POST /motion/velocity (handlers/motion.py) rather than a
/// raw cmd_vel publish over rosbridge — the SDK route applies the robot's
/// real speed clamps server-side and is the one path this reference
/// experience is built around; a raw-topic fallback would silently bypass
/// those clamps. This screen therefore needs navpro-sdk.service running,
/// same as Locations/Missions — shown as an honest unreachable state if not.
///
/// No camera view here: the robot does have a camera, but it's wired up for
/// AprilTag dock detection only (`docking_method: apriltag` in the SDK's
/// own system/info) — there's no image topic or HTTP route exposing it as
/// a general live feed (confirmed against the real robot's topic list:
/// only `/scan`, no `/camera/...`). That space is used for a live,
/// interactive map view instead — the same [OccupancyGridView] Create
/// Map's live view uses, with the same x/y/heading HUD chip — genuinely
/// useful while driving, unlike a placeholder for a feed that doesn't
/// exist.
class TeleopScreen extends StatefulWidget {
  const TeleopScreen({super.key});

  @override
  State<TeleopScreen> createState() => _TeleopScreenState();
}

class _TeleopScreenState extends State<TeleopScreen> {
  String? _motionError;
  bool _docking = false;
  bool _undocking = false;

  Timer? _navStatusTimer;
  Map<String, dynamic>? _navStatus;
  double _distanceTraveled = 0.0;
  double? _lastPoseX;
  double? _lastPoseY;

  /// True while a finger is actively dragging the joystick — disables the
  /// controls list's own scroll physics for that duration (see
  /// DrivePad.onDragActiveChanged) so a touch that starts on the stick
  /// can't also scroll the page underneath it on a touch device.
  bool _joystickDragging = false;

  bool _requestedLocations = false;
  ({double x, double y, double theta})? _dockPose;
  int? _selectedRoadNodeId;
  bool _goalSelectorActive = false;
  ({double x, double y, double theta})? _draftGoalPose;
  GoalValidationResult? _goalValidation;
  bool _sendingGoal = false;
  nav_msgs.OccupancyGrid? _mapGrid;
  nav_msgs.OccupancyGrid? _costmapGrid;

  @override
  void initState() {
    super.initState();
    GamepadService.instance.hudEvents.listen((msg) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(msg),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
    });
    DockPoseController.instance.addListener(_onDockPoseChanged);
    ActiveMapController.instance.addListener(_onActiveMapChanged);
    _pollNavigationStatus();
    _navStatusTimer = Timer.periodic(
        const Duration(seconds: 3), (_) => _pollNavigationStatus());
  }

  void _onDockPoseChanged() {
    if (mounted) setState(() {});
  }

  Publisher<geometry_msgs.Twist>? _cmdVelPub;
  Ros2? _cmdVelRos2;
  nav_msgs.OccupancyGrid? _fleetGrid;
  String? _loadedFleetLevelId;

  Future<void> _syncFleetGrid(FleetProvider fleet) async {
    if (!fleet.isFleetMode) return;
    final lvl = fleet.selectedLevel;
    if (lvl == null || lvl.id == _loadedFleetLevelId) return;
    _loadedFleetLevelId = lvl.id;
    LocationsController.instance.refreshFromFleet(fleet, levelName: lvl.name);
    final grid = await FleetLevelMapLoader.loadLevelGrid(fleet, lvl);
    if (!mounted || fleet.selectedLevelId != lvl.id) return;
    if (grid != null) {
      setState(() => _fleetGrid = grid);
    }
  }

  Publisher<geometry_msgs.Twist>? _getCmdVelPublisher() {
    final ros2 = context.read<ConnectionProvider>().ros2;
    if (ros2 == null) {
      _cmdVelPub?.shutdown();
      _cmdVelPub = null;
      _cmdVelRos2 = null;
      return null;
    }
    if (_cmdVelRos2 != ros2 || _cmdVelPub == null) {
      _cmdVelPub?.shutdown();
      _cmdVelRos2 = ros2;
      _cmdVelPub = Publisher<geometry_msgs.Twist>(
        name: '/cmd_vel_teleop',
        type: geometry_msgs.Twist().fullType,
        ros2: ros2,
      );
    }
    return _cmdVelPub;
  }

  @override
  void dispose() {
    DockPoseController.instance.removeListener(_onDockPoseChanged);
    ActiveMapController.instance.removeListener(_onActiveMapChanged);
    _navStatusTimer?.cancel();
    _cmdVelPub?.shutdown();
    super.dispose();
  }

  void _onActiveMapChanged() {
    if (!mounted) return;
    _loadZonesAndLocations();
    setState(() {});
  }

  Future<void> _pollNavigationStatus() async {
    final api = _api;
    if (api == null) return;
    try {
      final status = await api.navigationStatus();
      if (!mounted) return;
      final state = status['state'] as String?;
      if (state == 'active') {
        final telemetry = context.read<RobotTelemetryProvider>();
        if (telemetry.poseX != null && telemetry.poseY != null) {
          if (_lastPoseX != null && _lastPoseY != null) {
            final dx = telemetry.poseX! - _lastPoseX!;
            final dy = telemetry.poseY! - _lastPoseY!;
            final d = sqrt(dx * dx + dy * dy);
            if (d > 0.005 && d < 2.0) {
              _distanceTraveled += d;
            }
          }
          _lastPoseX = telemetry.poseX;
          _lastPoseY = telemetry.poseY;
        }
      } else {
        _distanceTraveled = 0.0;
        _lastPoseX = null;
        _lastPoseY = null;
      }
      setState(() => _navStatus = status);
    } catch (_) {}
  }

  Future<void> _cancelActiveNavigation() async {
    final api = _api;
    if (api == null) return;
    try {
      await api.cancelNavigation();
      await _stop();
      if (!mounted) return;
      final ros2 = context.read<ConnectionProvider>().ros2;
      if (ros2 != null) {
        RouteEstimateService.clearPlan(ros2);
      }
      context.read<RobotTelemetryProvider>().clearPath();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Navigation goal canceled')),
      );
      _pollNavigationStatus();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to cancel navigation: $e')),
      );
    }
  }

  void _onMapLongPress(Offset worldPoint) {
    final telemetry = context.read<RobotTelemetryProvider>();
    final robotYaw = telemetry.poseTheta ?? 0.0;
    final initialPose = (
      x: double.parse(worldPoint.dx.toStringAsFixed(3)),
      y: double.parse(worldPoint.dy.toStringAsFixed(3)),
      theta: robotYaw,
    );
    final validation = GoalPoseValidator.validate(
      x: initialPose.x,
      y: initialPose.y,
      grid: _mapGrid,
      globalCostmap: _costmapGrid,
      zones: ZonesController.instance.value,
      dockPose: DockPoseController.instance.value.dock ?? _dockPose,
    );
    setState(() {
      _goalSelectorActive = true;
      _draftGoalPose = initialPose;
      _goalValidation = validation;
    });
  }

  void _onDraftPoseChanged(double x, double y, double theta) {
    final newPose = (
      x: double.parse(x.toStringAsFixed(3)),
      y: double.parse(y.toStringAsFixed(3)),
      theta: theta,
    );
    final validation = GoalPoseValidator.validate(
      x: newPose.x,
      y: newPose.y,
      grid: _mapGrid,
      globalCostmap: _costmapGrid,
      zones: ZonesController.instance.value,
      dockPose: DockPoseController.instance.value.dock ?? _dockPose,
    );
    setState(() {
      _draftGoalPose = newPose;
      _goalValidation = validation;
    });
  }

  void _cancelGoalMarker() {
    setState(() {
      _goalSelectorActive = false;
      _draftGoalPose = null;
      _goalValidation = null;
    });
  }

  Future<void> _sendManualGoal() async {
    final pose = _draftGoalPose;
    final validation = _goalValidation;
    final api = _api;
    if (pose == null || api == null) return;
    if (validation != null && !validation.isValid) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Cannot dispatch goal: ${validation.message}'),
          backgroundColor: AppColors.of(context).danger,
        ),
      );
      return;
    }

    setState(() => _sendingGoal = true);
    try {
      await api.goToPose(pose.x, pose.y, theta: pose.theta, replace: true);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(Icons.check_circle_outline, color: Colors.white, size: 20),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  'Nav2 accepted navigation goal at (${pose.x.toStringAsFixed(2)}, ${pose.y.toStringAsFixed(2)})',
                ),
              ),
            ],
          ),
          backgroundColor: const Color(0xFF059669),
          duration: const Duration(seconds: 3),
        ),
      );
      setState(() {
        _goalSelectorActive = false;
        _draftGoalPose = null;
        _goalValidation = null;
      });
      _pollNavigationStatus();
    } on SdkApiException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(Icons.error_outline, color: Colors.white, size: 20),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  'Nav2 rejected goal (${e.code}): ${e.message}',
                ),
              ),
            ],
          ),
          backgroundColor: AppColors.of(context).danger,
          duration: const Duration(seconds: 4),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Failed to dispatch navigation goal: $e'),
          backgroundColor: AppColors.of(context).danger,
        ),
      );
    } finally {
      if (mounted) setState(() => _sendingGoal = false);
    }
  }

  void _onGridChanged(nav_msgs.OccupancyGrid grid) {
    _mapGrid = grid;
    if (_goalSelectorActive && _draftGoalPose != null) {
      setState(() {
        _goalValidation = GoalPoseValidator.validate(
          x: _draftGoalPose!.x,
          y: _draftGoalPose!.y,
          grid: _mapGrid,
          globalCostmap: _costmapGrid,
          zones: ZonesController.instance.value,
          dockPose: DockPoseController.instance.value.dock ?? _dockPose,
        );
      });
    }
  }

  void _onGlobalCostmapChanged(nav_msgs.OccupancyGrid costmap) {
    _costmapGrid = costmap;
    if (_goalSelectorActive && _draftGoalPose != null) {
      setState(() {
        _goalValidation = GoalPoseValidator.validate(
          x: _draftGoalPose!.x,
          y: _draftGoalPose!.y,
          grid: _mapGrid,
          globalCostmap: _costmapGrid,
          zones: ZonesController.instance.value,
          dockPose: DockPoseController.instance.value.dock ?? _dockPose,
        );
      });
    }
  }

  SdkApiService? get _api {
    final ip = context.read<ConnectionProvider>().robot?.ip;
    return ip == null ? null : SdkApiService(ip);
  }

  /// Same fallback Map View's own live view uses — see the doc on
  /// [OccupancyGridView.dockPoseOverride] for why the live `/dock_pose`
  /// topic alone isn't reliable enough to draw the dock pin from.
  Future<void> _loadDockPose() async {
    final api = _api;
    if (api == null) return;
    final dock = await fetchDockPose(api);
    if (!mounted || dock == null) return;
    setState(() => _dockPose = dock);
  }

  bool _velocitySending = false;
  ({double linear, double angular})? _pendingVelocity;

  Future<void> _onVelocity(double linear, double angular) async {
    final telemetry = context.read<RobotTelemetryProvider>();
    if (telemetry.isTeleopBlockedInDock && (linear.abs() > 0.001 || angular.abs() > 0.001)) {
      if (mounted && _motionError != 'Dock Zone Safety Interlock Active — Robot will not move. Please undock first.') {
        setState(() => _motionError = 'Dock Zone Safety Interlock Active — Robot will not move. Please undock first.');
      }
      return;
    }

    final pub = _getCmdVelPublisher();
    final ros2 = _cmdVelRos2;
    if (pub != null && ros2 != null && ros2.status == Status.connected) {
      final twist = geometry_msgs.Twist(
        linear: geometry_msgs.Vector3(x: linear, y: 0.0, z: 0.0),
        angular: geometry_msgs.Vector3(x: 0.0, y: 0.0, z: angular),
      );
      pub.publish(twist);
      if (_motionError != null && mounted) setState(() => _motionError = null);
      return;
    }

    _pendingVelocity = (linear: linear, angular: angular);
    if (_velocitySending) return;
    _velocitySending = true;

    final fleet = context.read<FleetProvider>();
    while (_pendingVelocity != null) {
      final cmd = _pendingVelocity!;
      _pendingVelocity = null;
      try {
        if (fleet.isFleetMode && fleet.selectedRobot != null && _api == null) {
          await fleet.api?.sendRobotTeleop(fleet.selectedRobot!.id, cmd.linear, cmd.angular);
        } else {
          await _api?.setVelocity(cmd.linear, cmd.angular);
        }
        if (_motionError != null && mounted) setState(() => _motionError = null);
      } on SdkApiException catch (e) {
        if (mounted) setState(() => _motionError = e.message);
      } catch (e) {
        if (mounted) setState(() => _motionError = e.toString());
      }
    }
    _velocitySending = false;
  }

  Future<void> _stop() async {
    _pendingVelocity = null;
    final pub = _getCmdVelPublisher();
    final ros2 = _cmdVelRos2;
    if (pub != null && ros2 != null && ros2.status == Status.connected) {
      final stopTwist = geometry_msgs.Twist(
        linear: geometry_msgs.Vector3(x: 0.0, y: 0.0, z: 0.0),
        angular: geometry_msgs.Vector3(x: 0.0, y: 0.0, z: 0.0),
      );
      pub.publish(stopTwist);
      return;
    }
    try {
      await _api?.stopMotion();
    } on SdkApiException {
      // Best-effort
    }
  }

  Future<void> _dock() async {
    final api = _api;
    if (api == null) return;
    setState(() => _docking = true);
    await retryOnFailure(
      context: context,
      actionLabel: 'Docking',
      // One attempt only. dock_manager now backs off ~0.25m and re-approaches
      // internally on a contact-without-charge, keeping the tag in view the
      // whole time. A client-side retry instead re-ran the entire staging
      // navigation from hard against the dock, which drove the robot back
      // without ever reacquiring the tag.
      maxAttempts: 1,
      attempt: (attemptNumber) async {
        try {
          await api.dock();
        } on SdkApiException catch (e) {
          bool active = false;
          try {
            final st = await api.dockStatus();
            final op = st['operation'] as String?;
            if (op == 'docking' || op == 'staging' || op == 'docked') {
              active = true;
            }
          } catch (_) {}

          if (!active) {
            if (!mounted) return ActionOutcome.failed;
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(
                e.isUnreachable
                    ? "Docking needs navpro-sdk.service — it isn't reachable right now."
                    : e.message,
              ),
            ));
            return ActionOutcome.failed;
          }
        }
        if (!mounted) return ActionOutcome.timedOut;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(attemptNumber == 1
                ? 'Heading to the dock…'
                : 'Heading to the dock… (attempt $attemptNumber)')));
        // Awaited now, not fire-and-forget — _docking stays true (blocking
        // the rest of the controls, see _DockBusyOverlay) for the whole
        // operation, not just until the goal is accepted.
        return _watchDockOutcome(api, timeout: const Duration(seconds: 620));
      },
    );
    if (mounted) setState(() => _docking = false);
  }

  Future<void> _undock() async {
    final api = _api;
    if (api == null) return;
    setState(() => _undocking = true);
    await retryOnFailure(
      context: context,
      actionLabel: 'Undocking',
      attempt: (attemptNumber) async {
        try {
          await api.undock();
        } on SdkApiException catch (e) {
          bool active = false;
          try {
            final st = await api.dockStatus();
            final op = st['operation'] as String?;
            if (op == 'undocking' || op == 'undocked') {
              active = true;
            }
          } catch (_) {}

          if (!active) {
            if (!mounted) return ActionOutcome.failed;
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(
                e.isUnreachable
                    ? "Undocking needs navpro-sdk.service — it isn't reachable right now."
                    : e.message,
              ),
            ));
            return ActionOutcome.failed;
          }
        }
        if (!mounted) return ActionOutcome.timedOut;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(attemptNumber == 1
                ? 'Undocking…'
                : 'Undocking… (attempt $attemptNumber)')));
        return _watchDockOutcome(api, timeout: const Duration(seconds: 200));
      },
    );
    if (mounted) setState(() => _undocking = false);
  }

  /// True for the whole dock/undock operation — from the moment it's
  /// requested until the outcome is known (or the watch times out) — not
  /// just while the HTTP request is in flight. Drives _DockBusyOverlay,
  /// which blocks the joystick/rotate/stop/go-to controls for that entire
  /// window: those all publish real velocity/navigation commands, and
  /// letting one fire mid-dock is a real way to fight the docking maneuver
  /// itself rather than just a confusing UI state.
  bool get _dockBusy => _docking || _undocking;
  String get _dockBusyLabel => _docking ? 'Docking…' : 'Undocking…';

  /// [timeout] must not be shorter than the SDK's own patience for the
  /// operation it's watching — otherwise this gives up (silently, per
  /// watchAndReportOutcome's own doc) and _docking/_undocking flips back to
  /// false — unblocking the joystick and dropping the busy overlay — while
  /// dock_manager is still genuinely working: a real dock attempt commonly
  /// runs several search/approach/back-off cycles well past a minute
  /// before either succeeding or genuinely giving up (confirmed live). The
  /// SDK's own ceiling (handlers/docking.py: await_dock_result's default
  /// timeout=600.0, await_undock_result's timeout=180.0) is what actually
  /// governs how long the robot will keep trying — this only ever needs to
  /// wait a little longer than that, never shorter, so it's never the one
  /// that gives up first.
  Future<ActionOutcome> _watchDockOutcome(SdkApiService api,
          {required Duration timeout}) =>
      watchAndReportOutcome(
        context: context,
        actionLabel: _docking ? 'Docking' : 'Undocking',
        fetchStatus: api.dockStatus,
        isDone: (s) =>
            const {'docked', 'undocked', 'failed', 'canceled'}.contains(s['operation']),
        isOk: (s) => s['operation'] != 'failed' && s['operation'] != 'canceled',
        describe: (s) => s['operation'] == 'failed'
            ? 'Dock operation failed'
                '${s['message'] != null && (s['message'] as String).isNotEmpty ? ' — ${s['message']}' : '.'}'
            : s['operation'] == 'docked'
                ? 'Docked.'
                : 'Undocked.',
        timeout: timeout,
      );

  Future<void> _goTo(Map<String, dynamic> location) async {
    final api = _api;
    if (api == null) return;
    final name = location['name'] as String? ?? '';
    final x = (location['x'] as num?)?.toDouble();
    final y = (location['y'] as num?)?.toDouble();
    final theta = (location['theta'] as num?)?.toDouble() ?? 0.0;
    final isNode = location['is_node'] == true;
    try {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(name.isNotEmpty
              ? 'Navigating to $name...'
              : 'Navigating to (${x?.toStringAsFixed(2)}, ${y?.toStringAsFixed(2)})...'),
          duration: const Duration(seconds: 2),
        ),
      );
      if (isNode && x != null && y != null) {
        await api.goToPose(x, y, theta: theta, replace: true);
      } else if (name.isNotEmpty) {
        await api.goToWaypoint(name, replace: true);
      } else if (x != null && y != null) {
        await api.goToPose(x, y, theta: theta, replace: true);
      }
      _pollNavigationStatus();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Navigation failed: $e')),
      );
    }
  }

  Future<void> _dispatchRoadRoute({
    int? nodeId,
    String? waypointName,
    String reroutePolicy = 'wait_then_reroute',
    double waitTimeoutSec = 5.0,
  }) async {
    final api = _api;
    if (api == null) return;
    try {
      if (nodeId != null) {
        final rn = RoadNetworkController.instance.value;
        final node = rn?.nodes.where((n) => n.id == nodeId).firstOrNull;
        final displayName = node != null ? '${node.name} (#${node.id})' : 'Node #$nodeId';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Dispatching road route to $displayName...'),
            duration: const Duration(seconds: 2),
          ),
        );
        await api.goToRouteNode(
          nodeId,
          replace: true,
          reroutePolicy: reroutePolicy,
          waitTimeoutSec: waitTimeoutSec,
        );
      } else if (waypointName != null && waypointName.isNotEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Routing to $waypointName via road network...'),
            duration: const Duration(seconds: 2),
          ),
        );
        await api.goToWaypoint(
          waypointName,
          replace: true,
          routingMode: 'road_network',
          reroutePolicy: reroutePolicy,
          waitTimeoutSec: waitTimeoutSec,
        );
      }
      _pollNavigationStatus();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to dispatch road route: $e')),
      );
    }
  }

  void _onDockTapped() {
    final api = _api;
    if (api == null) return;
    showDockActionSheet(context: context, api: api, dockPose: _dockPose);
  }

  Future<void> _loadZonesAndLocations() async {
    final api = _api;
    if (api != null) {
      try {
        final mapName = await api.getCurrentMap();
        await ZonesController.instance.refresh(api, map: mapName);
        await RoadNetworkController.instance.refresh(api, map: mapName);
      } catch (_) {
        await ZonesController.instance.refresh(api);
        await RoadNetworkController.instance.refresh(api);
      }
      try {
        await LocationsController.instance.refresh(api);
      } catch (_) {}
      await _loadDockPose();
      await DockPoseController.instance.refresh(api);
    }

    // In Fleet mode, if LocationsController is empty, populate from Building Traffic Graph
    if (!mounted) return;
    final fleet = context.read<FleetProvider>();
    if (fleet.isFleetMode && fleet.api != null) {
      if (LocationsController.instance.value == null || LocationsController.instance.value!.isEmpty) {
        try {
          final graph = await fleet.api!.getBuildingGraph();
          final rawWaypoints = List<Map<String, dynamic>>.from(graph['waypoints'] as List? ?? []);
          final lanes = List<Map<String, dynamic>>.from(graph['lanes'] as List? ?? []);
          final walls = List<Map<String, dynamic>>.from(graph['walls'] as List? ?? []);
          final doors = List<Map<String, dynamic>>.from(graph['doors'] as List? ?? []);

          final laneVertexIds = lanes
              .expand((l) => [l['start_idx'] ?? l['fromId'], l['end_idx'] ?? l['toId']])
              .toSet();
          final wallVertexIds = walls
              .expand((w) => [w['start_idx'], w['end_idx']])
              .toSet();
          final doorVertexIds = doors
              .expand((d) => [d['start_idx'], d['end_idx']])
              .toSet();
          final structuralVertexIds = {...wallVertexIds, ...doorVertexIds};

          if (rawWaypoints.isNotEmpty) {
            final locs = <Map<String, dynamic>>[];
            for (final w in rawWaypoints) {
              final id = w['id'] as String? ?? '';
              final name = w['name'] as String? ?? (id.isNotEmpty ? id : 'wp');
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
                      lower.contains('park'));
              final isHolding = w['is_holding_point'] == true ||
                  w['isHoldingPoint'] == true;

              final isStructural = structuralVertexIds.contains(id) ||
                  name.toLowerCase().startsWith('wall') ||
                  name.toLowerCase().startsWith('door') ||
                  id.startsWith('wall_v_') ||
                  id.startsWith('door_v_');

              final isNavWaypoint = isCharger ||
                  isParking ||
                  isHolding ||
                  laneVertexIds.contains(id) ||
                  (!isStructural && name.isNotEmpty);

              if (!isNavWaypoint) continue;

              locs.add({
                'name': name,
                'x': (w['x'] as num?)?.toDouble() ?? 0.0,
                'y': (w['y'] as num?)?.toDouble() ?? 0.0,
                'theta': (w['yaw'] as num?)?.toDouble() ?? 0.0,
                'type': isCharger ? 'charger' : (isParking ? 'parking' : (isHolding ? 'holding' : 'waypoint')),
                'isCharger': isCharger,
                'isParking': isParking,
                'isHolding': isHolding,
              });
            }
            if (locs.isNotEmpty) {
              LocationsController.instance.value = locs;
            }
          }
        } catch (_) {}
      }
    }
  }

  Future<void> _openLayersPanel() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          child: Material(
            color: Colors.transparent,
            child: ValueListenableBuilder<Set<MapLayer>>(
          valueListenable: MapLayersController.instance,
          builder: (context, visible, _) {
            Widget tile(
                MapLayer layer, IconData icon, String title, String subtitle) {
              return CheckboxListTile(
                secondary: Icon(icon, color: AppColors.of(context).textSecondary),
                title: Text(title),
                subtitle: Text(subtitle),
                value: visible.contains(layer),
                onChanged: (checked) => MapLayersController.instance
                    .setVisible(layer, checked ?? false),
              );
            }

            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(
                      AppSpacing.lg, 0, AppSpacing.lg, AppSpacing.sm),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text('Layers',
                        style: TextStyle(
                            fontWeight: FontWeight.w700, fontSize: 16)),
                  ),
                ),
                tile(MapLayer.dock, Icons.ev_station_rounded, 'Dock',
                    "The robot's saved dock position"),
                tile(MapLayer.locations, Icons.place_rounded, 'Saved Locations',
                    'Pins for every saved location'),
                tile(MapLayer.labels, Icons.label_outline_rounded, 'Map Labels',
                    'Show or hide all map text labels'),
                if (visible.contains(MapLayer.labels)) ...[
                  Padding(
                    padding: const EdgeInsets.only(left: AppSpacing.lg),
                    child: tile(
                      MapLayer.locationLabels,
                      Icons.place_outlined,
                      'Location & Waypoint Labels',
                      'Names on waypoints, chargers, and parking pins',
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: AppSpacing.lg),
                    child: tile(
                      MapLayer.dockZoneLabels,
                      Icons.ev_station_outlined,
                      'Dock Zone Labels',
                      'DOCK ZONE text inside dock safety boxes',
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: AppSpacing.lg),
                    child: tile(
                      MapLayer.robotLabels,
                      Icons.smart_toy_outlined,
                      'Robot Name Labels',
                      'Robot names & battery above robot markers',
                    ),
                  ),
                ],
                tile(MapLayer.zones, Icons.polyline_rounded, 'Map Zones',
                    'Restricted areas, speed limits & corridors'),
                tile(MapLayer.path, Icons.route_rounded, 'Planned Path',
                    "The navigation stack's current route"),
                tile(
                    MapLayer.globalCostmap,
                    Icons.grid_on_rounded,
                    'Global Costmap',
                    'Where the planner treats the map as blocked'),
                tile(MapLayer.localCostmap, Icons.grid_4x4_rounded,
                    'Local Costmap', 'Live obstacles the robot sees right now'),
                tile(MapLayer.laserScan, Icons.radar_rounded, 'Laser Scan',
                    'Raw lidar points in robot frame'),
                const SizedBox(height: AppSpacing.md),
              ],
            );
          },
        ),
      ),
    ),
  ),
);
  }

  @override
  Widget build(BuildContext context) {
    final connection = context.watch<ConnectionProvider>();
    final telemetry = context.watch<RobotTelemetryProvider>();
    GamepadService.instance.updateConnection(
      ros2: connection.ros2,
      sdkApi: _api,
      isDockZoneLocked: telemetry.isTeleopBlockedInDock,
    );
    final robotIp = connection.robot?.ip;
    if (!_requestedLocations && robotIp != null) {
      _requestedLocations = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _loadZonesAndLocations();
      });
    }
    final isDockLocked = telemetry.isTeleopBlockedInDock && !_dockBusy;
    final ros2 = connection.ros2;
    final isMobile = Breakpoints.of(context) == DeviceClass.mobile;
    final isLandscape = MediaQuery.of(context).orientation == Orientation.landscape;
    final isDesktop = Breakpoints.of(context) == DeviceClass.desktop || isLandscape;

    final fleet = context.watch<FleetProvider>();
    if (fleet.isFleetMode) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncFleetGrid(fleet);
      });
    }
    final hasTarget = robotIp != null || (fleet.isFleetMode && fleet.selectedRobot != null);

    if (isDesktop) {
      return Scaffold(
        appBar: AppBar(
          toolbarHeight: isLandscape ? 40 : 46,
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Teleoperation Cockpit'),
              if (fleet.isFleetMode && fleet.selectedRobot != null) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: Colors.blue.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    'ROBOT: ${fleet.selectedRobot!.name}',
                    style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.blue),
                  ),
                ),
              ],
            ],
          ),
          actions: [
            if (fleet.isFleetMode && fleet.robots.isNotEmpty)
              PopupMenuButton<String>(
                tooltip: 'Switch Teleoperated Robot',
                icon: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.smart_toy_rounded, size: 20, color: Colors.blue),
                    const SizedBox(width: 4),
                    Text(
                      fleet.selectedRobot?.name ?? 'Select Robot',
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.blue),
                    ),
                    const Icon(Icons.arrow_drop_down, color: Colors.blue),
                  ],
                ),
                onSelected: (id) => fleet.selectRobot(id),
                itemBuilder: (_) => [
                  for (final r in fleet.robots)
                    PopupMenuItem<String>(
                      value: r.id,
                      child: Text(
                        r.name,
                        style: TextStyle(
                          fontWeight: fleet.selectedRobotId == r.id ? FontWeight.bold : FontWeight.normal,
                          color: fleet.selectedRobotId == r.id ? Colors.blue : null,
                        ),
                      ),
                    ),
                ],
              ),
            AnimatedBuilder(
              animation: GamepadService.instance,
              builder: (context, _) {
                final connected = GamepadService.instance.isConnected;
                return IconButton(
                  icon: Icon(
                    Icons.sports_esports_rounded,
                    color: connected ? Colors.green : AppColors.of(context).textSecondary,
                  ),
                  tooltip: connected ? 'Gamepad Connected: ${GamepadService.instance.controllerName}' : 'Gamepad Disconnected',
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const GamepadSettingsScreen()),
                  ),
                );
              },
            ),
            IconButton(
              icon: const Icon(Icons.layers_outlined),
              tooltip: 'Map Layers',
              onPressed: _openLayersPanel,
            ),
            if (telemetry.linearSpeedMps != null)
              Padding(
                padding: const EdgeInsets.only(right: AppSpacing.md),
                child: Chip(
                  avatar: Icon(Icons.speed_rounded,
                      size: 16, color: AppColors.of(context).textSecondary),
                  label: Text(
                    '${telemetry.linearSpeedMps!.abs().toStringAsFixed(2)} m/s',
                    style: const TextStyle(
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                  backgroundColor: AppColors.of(context).surfaceSunken,
                  side: BorderSide(color: AppColors.of(context).border),
                ),
              ),
          ],
        ),
        body: SafeArea(
          child: !hasTarget
              ? const Center(child: Text('Not connected.'))
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Left 60%: Interactive Live Map Cockpit
                    Expanded(
                      flex: 6,
                      child: ValueListenableBuilder<List<Map<String, dynamic>>?>(
                        valueListenable: LocationsController.instance,
                        builder: (context, locations, _) => _LiveMapSection(
                          ros2: ros2,
                          fleetGrid: fleet.isFleetMode ? _fleetGrid : null,
                          telemetry: telemetry,
                          api: _api,
                          fullBleed: true,
                          isDesktop: true,
                          locations: locations,
                          dockPoseOverride: DockPoseController.instance.value.dock ?? _dockPose,
                          standoffPoseOverride: DockPoseController.instance.value.standoff,
                          onLocationTap: _goTo,
                          onDockTap: _onDockTapped,
                          onRoadNodeTap: (node) {
                            setState(() => _selectedRoadNodeId = node.id);
                          },
                          navStatus: _navStatus,
                          distanceTraveled: _distanceTraveled,
                          onCancelNavigation: _cancelActiveNavigation,
                          goalSelectorActive: _goalSelectorActive,
                          draftGoalPose: _draftGoalPose,
                          goalValidation: _goalValidation,
                          sendingGoal: _sendingGoal,
                          onMapLongPress: _onMapLongPress,
                          onDraftPoseChanged: _onDraftPoseChanged,
                          onSendGoal: _sendManualGoal,
                          onCancelMarker: _cancelGoalMarker,
                          onGridChanged: _onGridChanged,
                          onGlobalCostmapChanged: _onGlobalCostmapChanged,
                        ),
                      ),
                    ),
                    VerticalDivider(width: 1, color: AppColors.of(context).border),
                    // Right 40%: Drive & Navigation Controls
                    SizedBox(
                      width: isLandscape && !isDesktop ? 340 : 440,
                      child: Stack(
                        children: [
                          ListView(
                            padding: const EdgeInsets.all(AppSpacing.lg),
                            physics: _joystickDragging
                                ? const NeverScrollableScrollPhysics()
                                : null,
                            children: [
                              if (_navStatus != null &&
                                  _navStatus!['state'] == 'active') ...[
                                _NavProgressCard(
                                  navStatus: _navStatus!,
                                  distanceTraveled: _distanceTraveled,
                                  linearSpeed: telemetry.linearSpeedMps,
                                  onCancel: _cancelActiveNavigation,
                                ),
                                const SizedBox(height: AppSpacing.md),
                              ],
                              if (isDockLocked) ...[
                                _DockZoneSafetyBanner(
                                  onUndock: _undock,
                                  undocking: _undocking,
                                ),
                                const SizedBox(height: AppSpacing.md),
                              ],
                              Card(
                                child: Padding(
                                  padding:
                                      const EdgeInsets.all(AppSpacing.lg),
                                  child: Column(
                                    children: [
                                      DrivePad(
                                        onVelocity: _onVelocity,
                                        onStop: _stop,
                                        onDragActiveChanged: (active) =>
                                            setState(() =>
                                                _joystickDragging = active),
                                      ),
                                      if (_motionError != null) ...[
                                        const SizedBox(height: AppSpacing.md),
                                        Text(
                                          _motionError!.contains('unreachable')
                                              ? "Direct drive needs navpro-sdk.service — it isn't reachable right now."
                                              : _motionError!,
                                          textAlign: TextAlign.center,
                                          style: const TextStyle(
                                              color: AppColors.danger,
                                              fontSize: 12),
                                        ),
                                      ],
                                      const SizedBox(height: AppSpacing.lg),
                                      Row(
                                        children: [
                                          Expanded(
                                            flex: 3,
                                            child: ElevatedButton.icon(
                                              onPressed: _stop,
                                              style: ElevatedButton.styleFrom(
                                                  backgroundColor:
                                                      AppColors.danger),
                                              icon: const Icon(
                                                  Icons.stop_circle_rounded),
                                              label: const Text('STOP ROBOT'),
                                            ),
                                          ),
                                          const SizedBox(
                                              width: AppSpacing.sm),
                                          Expanded(
                                            flex: 3,
                                            child: _DockUndockControl(
                                              docking: _docking,
                                              undocking: _undocking,
                                              onDock: _dock,
                                              onUndock: _undock,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(height: AppSpacing.lg),
                              _NavigationDispatcherCard(
                                onDirectGo: _goTo,
                                onDispatchRoute: _dispatchRoadRoute,
                                selectedRoadNodeId: _selectedRoadNodeId,
                              ),
                            ],
                          ),
                          if (_dockBusy)
                            Positioned.fill(
                              child: _DockBusyOverlay(label: _dockBusyLabel),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 46,
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Teleoperation'),
            if (fleet.isFleetMode && fleet.selectedRobot != null) ...[
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: Colors.blue.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  fleet.selectedRobot!.name,
                  style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.blue),
                ),
              ),
            ],
          ],
        ),
        actions: [
          if (fleet.isFleetMode && fleet.robots.isNotEmpty)
            PopupMenuButton<String>(
              tooltip: 'Switch Robot',
              icon: const Icon(Icons.smart_toy_rounded, size: 20, color: Colors.blue),
              onSelected: (id) => fleet.selectRobot(id),
              itemBuilder: (_) => [
                for (final r in fleet.robots)
                  PopupMenuItem<String>(
                    value: r.id,
                    child: Text(
                      r.name,
                      style: TextStyle(
                        fontWeight: fleet.selectedRobotId == r.id ? FontWeight.bold : FontWeight.normal,
                        color: fleet.selectedRobotId == r.id ? Colors.blue : null,
                      ),
                    ),
                  ),
              ],
            ),
          AnimatedBuilder(
            animation: GamepadService.instance,
            builder: (context, _) {
              final connected = GamepadService.instance.isConnected;
              return IconButton(
                icon: Icon(
                  Icons.sports_esports_rounded,
                  color: connected ? Colors.green : AppColors.of(context).textSecondary,
                ),
                tooltip: connected ? 'Gamepad Connected: ${GamepadService.instance.controllerName}' : 'Gamepad Disconnected',
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const GamepadSettingsScreen()),
                ),
              );
            },
          ),
          IconButton(
            icon: const Icon(Icons.layers_outlined),
            tooltip: 'Map Layers',
            onPressed: _openLayersPanel,
          ),
        ],
      ),
      body: SafeArea(
        child: !hasTarget
            ? const Center(child: Text('Not connected.'))
            : Column(
                children: [
                  // Pulled out of the controls card and, on mobile, flush
                  // with the screen edges (no rounding, no side padding) —
                  // the map is the primary thing being looked at while
                  // driving, so it gets the full width rather than sitting
                  // inset inside a card like a secondary element.
                  ValueListenableBuilder<List<Map<String, dynamic>>?>(
                    valueListenable: LocationsController.instance,
                    builder: (context, locations, _) => _LiveMapSection(
                      ros2: ros2,
                      fleetGrid: fleet.isFleetMode ? _fleetGrid : null,
                      telemetry: telemetry,
                      api: _api,
                      fullBleed: isMobile,
                      locations: locations,
                      dockPoseOverride: DockPoseController.instance.value.dock ?? _dockPose,
                      standoffPoseOverride: DockPoseController.instance.value.standoff,
                      onLocationTap: _goTo,
                      onDockTap: _onDockTapped,
                      onRoadNodeTap: (node) {
                        setState(() => _selectedRoadNodeId = node.id);
                      },
                      navStatus: _navStatus,
                      distanceTraveled: _distanceTraveled,
                      onCancelNavigation: _cancelActiveNavigation,
                      goalSelectorActive: _goalSelectorActive,
                      draftGoalPose: _draftGoalPose,
                      goalValidation: _goalValidation,
                      sendingGoal: _sendingGoal,
                      onMapLongPress: _onMapLongPress,
                      onDraftPoseChanged: _onDraftPoseChanged,
                      onSendGoal: _sendManualGoal,
                      onCancelMarker: _cancelGoalMarker,
                      onGridChanged: _onGridChanged,
                      onGlobalCostmapChanged: _onGlobalCostmapChanged,
                    ),
                  ),
                  Expanded(
                    child: Stack(
                      children: [
                        CenteredFormColumn(
                          maxWidth: 720,
                          child: ListView(
                            padding: const EdgeInsets.all(AppSpacing.lg),
                            // Disabled for the duration of a joystick drag — see
                            // _joystickDragging's own doc comment.
                            physics: _joystickDragging
                                ? const NeverScrollableScrollPhysics()
                                : null,
                            children: [
                              if (_navStatus != null &&
                                  _navStatus!['state'] == 'active') ...[
                                _NavProgressCard(
                                  navStatus: _navStatus!,
                                  distanceTraveled: _distanceTraveled,
                                  linearSpeed: telemetry.linearSpeedMps,
                                  onCancel: _cancelActiveNavigation,
                                ),
                                const SizedBox(height: AppSpacing.md),
                              ],
                              if (isDockLocked) ...[
                                FadeSlideIn(
                                  child: _DockZoneSafetyBanner(
                                    onUndock: _undock,
                                    undocking: _undocking,
                                  ),
                                ),
                                const SizedBox(height: AppSpacing.md),
                              ],
                              FadeSlideIn(
                                child: Card(
                                  child: Padding(
                                    padding:
                                        const EdgeInsets.all(AppSpacing.lg),
                                    child: Column(
                                      children: [
                                        DrivePad(
                                          onVelocity: _onVelocity,
                                          onStop: _stop,
                                          onDragActiveChanged: (active) =>
                                              setState(() =>
                                                  _joystickDragging = active),
                                        ),
                                        if (_motionError != null) ...[
                                          const SizedBox(height: AppSpacing.md),
                                          Text(
                                            _motionError!
                                                    .contains('unreachable')
                                                ? "Direct drive needs navpro-sdk.service — it isn't reachable right now."
                                                : _motionError!,
                                            textAlign: TextAlign.center,
                                            style: const TextStyle(
                                                color: AppColors.danger,
                                                fontSize: 12),
                                          ),
                                        ],
                                        const SizedBox(height: AppSpacing.lg),
                                        Row(
                                          children: [
                                            Expanded(
                                              flex: 3,
                                              child: ElevatedButton.icon(
                                                onPressed: _stop,
                                                style: ElevatedButton.styleFrom(
                                                    backgroundColor:
                                                        AppColors.danger),
                                                icon: const Icon(
                                                    Icons.stop_circle_rounded),
                                                label: const Text('STOP ROBOT'),
                                              ),
                                            ),
                                            const SizedBox(
                                                width: AppSpacing.sm),
                                            Expanded(
                                              flex: 3,
                                              child: _DockUndockControl(
                                                docking: _docking,
                                                undocking: _undocking,
                                                onDock: _dock,
                                                onUndock: _undock,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: AppSpacing.lg),
                              FadeSlideIn(
                                delay: const Duration(milliseconds: 60),
                                child: _NavigationDispatcherCard(
                                  onDirectGo: _goTo,
                                  onDispatchRoute: _dispatchRoadRoute,
                                  selectedRoadNodeId: _selectedRoadNodeId,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (_dockBusy)
                          Positioned.fill(
                            child: _DockBusyOverlay(label: _dockBusyLabel),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

/// The live map header — full-bleed (no rounding, no side margin) on
/// mobile per [fullBleed], contained like every other card on larger
/// screens where edge-to-edge would look stretched rather than
/// intentional. Owns the same x/y/heading + speed HUD chips and
/// not-localized banner Create Map's own live view uses.
class _LiveMapSection extends StatelessWidget {
  const _LiveMapSection({
    required this.ros2,
    required this.telemetry,
    required this.api,
    required this.fullBleed,
    required this.locations,
    required this.dockPoseOverride,
    this.standoffPoseOverride,
    required this.onLocationTap,
    required this.onDockTap,
    this.onRoadNodeTap,
    this.isDesktop = false,
    this.navStatus,
    this.distanceTraveled = 0.0,
    this.onCancelNavigation,
    this.goalSelectorActive = false,
    this.draftGoalPose,
    this.goalValidation,
    this.sendingGoal = false,
    this.onMapLongPress,
    this.onDraftPoseChanged,
    this.onSendGoal,
    this.onCancelMarker,
    this.onGridChanged,
    this.onGlobalCostmapChanged,
    this.fleetGrid,
  });

  final Ros2? ros2;
  final nav_msgs.OccupancyGrid? fleetGrid;
  final RobotTelemetryProvider telemetry;
  final SdkApiService? api;
  final bool fullBleed;
  final bool isDesktop;
  final List<Map<String, dynamic>>? locations;
  final ({double x, double y, double theta})? dockPoseOverride;
  final ({double x, double y, double theta})? standoffPoseOverride;
  final Map<String, dynamic>? navStatus;
  final double distanceTraveled;
  final VoidCallback? onCancelNavigation;
  final bool goalSelectorActive;
  final ({double x, double y, double theta})? draftGoalPose;
  final GoalValidationResult? goalValidation;
  final bool sendingGoal;
  final void Function(Offset worldPoint)? onMapLongPress;
  final void Function(double x, double y, double theta)? onDraftPoseChanged;
  final VoidCallback? onSendGoal;
  final VoidCallback? onCancelMarker;
  final void Function(nav_msgs.OccupancyGrid grid)? onGridChanged;
  final void Function(nav_msgs.OccupancyGrid costmap)? onGlobalCostmapChanged;

  /// Tapping a location or dock pin sends the robot there — the map's own
  /// pins are now the way to do that from Teleop, replacing the separate
  /// "where to go" list section that used to sit below the controls.
  final void Function(Map<String, dynamic>) onLocationTap;
  final VoidCallback onDockTap;
  final void Function(RoadNode node)? onRoadNodeTap;

  Future<void> _promptSaveCurrentLocation(
    BuildContext context,
    SdkApiService api,
  ) async {
    final telemetry = context.read<RobotTelemetryProvider>();
    final effectiveDock = DockPoseController.instance.value.dock;
    final inLockZone = telemetry.inDockZone ||
        (effectiveDock != null &&
            telemetry.poseX != null &&
            telemetry.poseY != null &&
            GoalPoseValidator.isInsideDockLockZone(
              telemetry.poseX!,
              telemetry.poseY!,
              dockX: effectiveDock.x,
              dockY: effectiveDock.y,
              dockTheta: effectiveDock.theta,
            ));
    if (inLockZone) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('Cannot save location inside the Dock Zone'),
          backgroundColor: AppColors.of(context).danger,
        ),
      );
      return;
    }

    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: const Text('Save Current Location'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Location Name',
            hintText: 'e.g. pickup_1, kitchen, station_a',
          ),
          onSubmitted: (v) {
            final trimmed = v.trim();
            if (trimmed.isNotEmpty) Navigator.pop(dialogCtx, trimmed);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final trimmed = controller.text.trim();
              if (trimmed.isNotEmpty) Navigator.pop(dialogCtx, trimmed);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || name.isEmpty || !context.mounted) return;

    try {
      if (telemetry.poseX != null && telemetry.poseY != null) {
        await api.saveWaypoint(
          name,
          x: telemetry.poseX!,
          y: telemetry.poseY!,
          theta: telemetry.poseTheta ?? 0.0,
        );
      } else {
        await api.saveCurrentLocation(name);
      }
      await LocationsController.instance.refresh(api);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Saved location "$name"')),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to save location: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final fleet = context.watch<FleetProvider>();
    Widget mapContent = Container(
      color: colors.surfaceSunken,
      child: (ros2 == null && fleetGrid == null)
          ? const Center(child: Text('Not connected.'))
          : Stack(
              children: [
                Positioned.fill(
                  // The layer selection is shared app-wide (see
                  // MapLayersController) — this map shows whatever's
                  // toggled on from any screen, not a fixed subset.
                   child: ValueListenableBuilder<Set<MapLayer>>(
                    valueListenable: MapLayersController.instance,
                    builder: (context, visibleLayers, _) =>
                        ListenableBuilder(
                      listenable: Listenable.merge([
                        ZonesController.instance,
                        RoadNetworkController.instance,
                      ]),
                      builder: (context, _) => OccupancyGridView(
                        ros2: ros2,
                        overrideGrid: fleetGrid,
                        mapName: ActiveMapController.instance.activeMap,
                        interactive: true,
                        showRobot: true,
                        showDock: visibleLayers.contains(MapLayer.dock),
                        showPath: visibleLayers.contains(MapLayer.path),
                        showLaserScan:
                            visibleLayers.contains(MapLayer.laserScan),
                        initialPose: telemetry.rawPose,
                        initialPath: telemetry.currentPath,
                        showGlobalCostmap:
                            visibleLayers.contains(MapLayer.globalCostmap),
                        showLocalCostmap:
                            visibleLayers.contains(MapLayer.localCostmap),
                        locations: visibleLayers.contains(MapLayer.locations)
                            ? (locations ?? const [])
                            : const [],
                        zones: visibleLayers.contains(MapLayer.zones)
                            ? ZonesController.instance.value
                            : const [],
                        showZones: visibleLayers.contains(MapLayer.zones),
                        roadNetwork: visibleLayers.contains(MapLayer.roadNetwork)
                            ? RoadNetworkController.instance.value
                            : null,
                        showRoadNetwork:
                            visibleLayers.contains(MapLayer.roadNetwork),
                        dockPoseOverride: dockPoseOverride,
                        standoffPoseOverride: standoffPoseOverride,
                        onLocationTap: onLocationTap,
                        onDockTap: onDockTap,
                        onRoadNodeTap: onRoadNodeTap,
                        // The banner below takes over "not localized"
                        // messaging here.
                        showLocalizationBadge: false,
                        posePicking: goalSelectorActive,
                        draftPoseOverride: draftGoalPose,
                        draftMarkerColor: goalValidation != null
                            ? (goalValidation!.isValid
                                ? const Color(0xFF10B981)
                                : goalValidation!.type.color)
                            : null,
                        onDraftPose: onDraftPoseChanged,
                        onMapLongPressWorld: onMapLongPress,
                        onGridChanged: onGridChanged,
                        onGlobalCostmapChanged: onGlobalCostmapChanged,
                      ),
                    ),
                  ),
                ),
                // Top-Left: Position + Save Location + Live Compass HUD (or Not Localized Banner)
                if (telemetry.localized)
                  Positioned(
                    left: AppSpacing.sm,
                    top: AppSpacing.sm,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            HudChip(
                              text: 'x: ${telemetry.poseX!.toStringAsFixed(2)}  '
                                  'y: ${telemetry.poseY!.toStringAsFixed(2)}  '
                                  'θ: ${(telemetry.poseTheta ?? 0).toStringAsFixed(2)} rad',
                            ),
                            if (api != null && !goalSelectorActive) ...[
                              const SizedBox(width: AppSpacing.xs),
                              Material(
                                color: colors.surface.withValues(alpha: 0.90),
                                borderRadius: BorderRadius.circular(999),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(999),
                                  onTap: () => _promptSaveCurrentLocation(context, api!),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 6,
                                    ),
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(999),
                                      border: Border.all(
                                        color: colors.primary.withValues(alpha: 0.6),
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.add_location_alt_rounded,
                                          size: 14,
                                          color: colors.primary,
                                        ),
                                        const SizedBox(width: 5),
                                        Text(
                                          'Save Location',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: colors.textPrimary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        if (!goalSelectorActive) ...[
                          const SizedBox(height: AppSpacing.xs),
                          CompassHud(
                            compassHeadingRad: telemetry.compassHeadingRad,
                            bearingDeg: telemetry.compassBearingDeg,
                            cardinal: telemetry.compassCardinal,
                          ),
                        ],
                      ],
                    ),
                  )
                else if (api != null && !fleet.isFleetMode)
                  Positioned(
                    left: AppSpacing.sm,
                    right: AppSpacing.sm,
                    top: AppSpacing.sm,
                    child: NotLocalizedBanner(
                      api: api!,
                      onDecline: () {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: const Text(
                                'Open Map to set the initial pose.'),
                            action: SnackBarAction(
                              label: 'Open Map',
                              onPressed: () => Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => const MapViewScreen(
                                      initialPosePicking: true),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),

                // Top-Right: Idle Hint Chip (only when marker selector is not active)
                if (!goalSelectorActive)
                  Positioned(
                    top: AppSpacing.sm,
                    right: AppSpacing.sm,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: colors.surface.withValues(alpha: 0.82),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: colors.border.withValues(alpha: 0.6)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.touch_app_rounded, size: 13, color: colors.primary),
                          const SizedBox(width: 5),
                          Text(
                            'Long-press map to set goal',
                            style: TextStyle(
                              fontSize: 11,
                              color: colors.textSecondary,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                // Bottom-Left: Speed HUD
                if (!goalSelectorActive)
                  Positioned(
                    left: AppSpacing.sm,
                    bottom: AppSpacing.sm,
                    child: HudChip(
                      text: telemetry.linearSpeedMps != null
                          ? '${telemetry.linearSpeedMps!.abs().toStringAsFixed(2)} m/s'
                          : '— m/s',
                    ),
                  ),

                // Bottom-Center: Floating Goal Selector HUD Card
                if (goalSelectorActive && draftGoalPose != null)
                  Positioned(
                    left: AppSpacing.sm,
                    right: AppSpacing.sm,
                    bottom: AppSpacing.sm,
                    child: Center(
                      child: _GoalSelectorHud(
                        pose: draftGoalPose!,
                        validation: goalValidation,
                        sending: sendingGoal,
                        onSend: onSendGoal ?? () {},
                        onCancel: onCancelMarker ?? () {},
                      ),
                    ),
                  ),
              ],
            ),
    );

    final map = isDesktop
        ? mapContent
        : SizedBox(
            height: goalSelectorActive ? 320 : 280,
            width: double.infinity,
            child: mapContent,
          );
    if (fullBleed) return map;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
          AppSpacing.lg, AppSpacing.lg, AppSpacing.lg, 0),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppSpacing.cardRadius),
        child: map,
      ),
    );
  }
}

/// Floating HUD card overlaid on the live map when the operator long-presses to place a goal pose.
class _GoalSelectorHud extends StatelessWidget {
  const _GoalSelectorHud({
    required this.pose,
    required this.validation,
    required this.sending,
    required this.onSend,
    required this.onCancel,
  });

  final ({double x, double y, double theta}) pose;
  final GoalValidationResult? validation;
  final bool sending;
  final VoidCallback onSend;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final isValid = validation?.isValid ?? false;
    final valType = validation?.type ?? GoalSpaceValidationType.noMapLoaded;
    final valMessage = validation?.message ?? 'Validating destination...';

    // Formatted heading in degrees [0, 360)
    final deg = (((pose.theta * 180 / pi) % 360 + 360) % 360).round();

    return Container(
      constraints: const BoxConstraints(maxWidth: 480),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: colors.surface.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isValid ? colors.primary.withValues(alpha: 0.8) : valType.color,
          width: 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.28),
            blurRadius: 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Row 1: Target Coordinates & Dismiss Button
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: (isValid ? colors.primary : valType.color).withValues(alpha: 0.15),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.place_rounded,
                  size: 18,
                  color: isValid ? colors.primary : valType.color,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Manual Navigation Goal',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                        color: colors.textPrimary,
                      ),
                    ),
                    Text(
                      'x: ${pose.x.toStringAsFixed(2)}m  y: ${pose.y.toStringAsFixed(2)}m  θ: $deg°',
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.textSecondary,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close_rounded, size: 20),
                tooltip: 'Cancel Marker',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                onPressed: onCancel,
              ),
            ],
          ),
          const SizedBox(height: 8),

          // Row 2: Validation Status Badge
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: valType.color.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: valType.color.withValues(alpha: 0.4)),
            ),
            child: Row(
              children: [
                Icon(valType.icon, size: 16, color: valType.color),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    valMessage,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: valType.color,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),

          // Row 3: Action Buttons
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    side: BorderSide(color: colors.border),
                  ),
                  onPressed: onCancel,
                  child: const Text('Cancel Marker', style: TextStyle(fontSize: 12)),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                flex: 2,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    backgroundColor: colors.primary,
                    foregroundColor: colors.textOnPrimary,
                    padding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                  onPressed: (!isValid || sending) ? null : onSend,
                  icon: sending
                      ? SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2, color: colors.textOnPrimary),
                        )
                      : const Icon(Icons.send_rounded, size: 16),
                  label: Text(
                    sending ? 'Dispatching...' : 'Send Goal',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// A single pill split down the middle — Dock on the left half, Undock on
/// the right — rather than two separate buttons, since they're mutually
/// exclusive actions on the same control (the robot is either docking or
/// undocking, never both), and a shared pill makes that relationship clear
/// at a glance the way two independent OutlinedButtons wouldn't.
class _DockUndockControl extends StatelessWidget {
  const _DockUndockControl({
    required this.docking,
    required this.undocking,
    required this.onDock,
    required this.onUndock,
  });

  final bool docking;
  final bool undocking;
  final VoidCallback onDock;
  final VoidCallback onUndock;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    return Container(
      height: 52,
      decoration: BoxDecoration(
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(AppSpacing.buttonRadius),
      ),
      clipBehavior: Clip.antiAlias,
      child: Row(
        children: [
          Expanded(
            child: _DockUndockHalf(
              icon: Icons.ev_station_rounded,
              label: 'Dock',
              busy: docking,
              onTap: docking || undocking ? null : onDock,
            ),
          ),
          Container(width: 1, color: colors.border),
          Expanded(
            child: _DockUndockHalf(
              icon: Icons.logout_rounded,
              label: 'Undock',
              busy: undocking,
              onTap: docking || undocking ? null : onUndock,
            ),
          ),
        ],
      ),
    );
  }
}

class _DockUndockHalf extends StatelessWidget {
  const _DockUndockHalf({
    required this.icon,
    required this.label,
    required this.busy,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool busy;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    return InkWell(
      onTap: onTap,
      child: Center(
        child: busy
            ? const SizedBox(
                height: 16,
                width: 16,
                child: CircularProgressIndicator(strokeWidth: 2))
            : FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: 18, color: colors.textPrimary),
                    const SizedBox(width: 4),
                    Text(label,
                        style: TextStyle(
                            color: colors.textPrimary,
                            fontWeight: FontWeight.w600)),
                  ],
                ),
              ),
      ),
    );
  }
}

/// Model representing an individual destination option in the Direct Go dropdown.
class _DirectDestination {
  const _DirectDestination({
    required this.id,
    required this.label,
    required this.isNode,
    required this.data,
  });

  final String id;
  final String label;
  final bool isNode;
  final Map<String, dynamic> data;
}

/// Dual navigation dispatchers:
/// 1. Direct Go Dispatcher: direct compute and go to saved locations or road nodes.
/// 2. Road Network Dispatcher: topological route navigation along named road
///    network nodes and edges with Nav2 RouteServer blockage & reroute policy.
class _NavigationDispatcherCard extends StatefulWidget {
  const _NavigationDispatcherCard({
    required this.onDirectGo,
    required this.onDispatchRoute,
    this.selectedRoadNodeId,
  });

  final Future<void> Function(Map<String, dynamic> location) onDirectGo;
  final Future<void> Function({
    int? nodeId,
    String? waypointName,
    String reroutePolicy,
    double waitTimeoutSec,
  }) onDispatchRoute;
  final int? selectedRoadNodeId;

  @override
  State<_NavigationDispatcherCard> createState() =>
      _NavigationDispatcherCardState();
}

class _NavigationDispatcherCardState extends State<_NavigationDispatcherCard> {
  int _dispatcherMode = 0; // 0 = Direct Go (Locations & Nodes), 1 = Road Network Route
  String? _selectedDirectId;
  int? _selectedRoadNodeId;
  String _reroutePolicy = 'wait_then_reroute';
  double _waitTimeoutSec = 5.0;
  bool _dispatching = false;
  bool _directDispatching = false;

  @override
  void didUpdateWidget(covariant _NavigationDispatcherCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedRoadNodeId != null &&
        widget.selectedRoadNodeId != oldWidget.selectedRoadNodeId) {
      if (_dispatcherMode == 0) {
        _selectedDirectId = 'node:${widget.selectedRoadNodeId}';
      } else {
        _selectedRoadNodeId = widget.selectedRoadNodeId;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    return Card(
      elevation: 2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: colors.border.withValues(alpha: 0.7)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            // Mode Switcher Header with high-contrast active styling
            Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: colors.surfaceSunken,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: colors.border),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => setState(() => _dispatcherMode = 0),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 160),
                        curve: Curves.easeInOut,
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        decoration: BoxDecoration(
                          color: _dispatcherMode == 0
                              ? colors.primary
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(8),
                          boxShadow: _dispatcherMode == 0
                              ? [
                                  BoxShadow(
                                    color: colors.primary.withValues(alpha: 0.35),
                                    blurRadius: 4,
                                    offset: const Offset(0, 1),
                                  ),
                                ]
                              : null,
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              Icons.place_rounded,
                              size: 16,
                              color: _dispatcherMode == 0
                                  ? Colors.white
                                  : colors.textSecondary,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'Direct Go',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: _dispatcherMode == 0
                                    ? FontWeight.bold
                                    : FontWeight.w500,
                                color: _dispatcherMode == 0
                                    ? Colors.white
                                    : colors.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => setState(() => _dispatcherMode = 1),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 160),
                        curve: Curves.easeInOut,
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        decoration: BoxDecoration(
                          color: _dispatcherMode == 1
                              ? colors.primary
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(8),
                          boxShadow: _dispatcherMode == 1
                              ? [
                                  BoxShadow(
                                    color: colors.primary.withValues(alpha: 0.35),
                                    blurRadius: 4,
                                    offset: const Offset(0, 1),
                                  ),
                                ]
                              : null,
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              Icons.alt_route_rounded,
                              size: 16,
                              color: _dispatcherMode == 1
                                  ? Colors.white
                                  : colors.textSecondary,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'Road Route',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: _dispatcherMode == 1
                                    ? FontWeight.bold
                                    : FontWeight.w500,
                                color: _dispatcherMode == 1
                                    ? Colors.white
                                    : colors.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppSpacing.md),

            // Content for Mode 0: Direct Compute & Go (Saved Locations & Route Nodes)
            if (_dispatcherMode == 0) ...[
              ValueListenableBuilder<List<Map<String, dynamic>>?>(
                valueListenable: LocationsController.instance,
                builder: (context, locations, _) {
                  return ValueListenableBuilder<RoadNetwork?>(
                    valueListenable: RoadNetworkController.instance,
                    builder: (context, roadNetwork, _) {
                      final locList = locations ?? const <Map<String, dynamic>>[];
                      final nodesList = roadNetwork?.nodes ?? const <RoadNode>[];

                      final uniqueDestinations = <String, _DirectDestination>{};
                      for (final l in locList) {
                        final rawName = (l['name'] as String? ?? '').trim();
                        final lowerName = rawName.toLowerCase();
                        final locType = (l['type'] as String? ?? '').toLowerCase();
                        if (locType == 'dock' ||
                            lowerName == 'charging dock' ||
                            lowerName == 'dock standoff' ||
                            lowerName.contains('standoff') ||
                            lowerName.contains('dock zone')) {
                          continue;
                        }
                        final id = 'loc:$rawName';
                        if (!uniqueDestinations.containsKey(id)) {
                          uniqueDestinations[id] = _DirectDestination(
                            id: id,
                            label: rawName.isNotEmpty ? rawName : 'Unnamed Location',
                            isNode: false,
                            data: l,
                          );
                        }
                      }
                      for (final n in nodesList) {
                        final id = 'node:${n.id}';
                        if (!uniqueDestinations.containsKey(id)) {
                          uniqueDestinations[id] = _DirectDestination(
                            id: id,
                            label: '${n.name} (#${n.id})',
                            isNode: true,
                            data: {
                              'name': n.name,
                              'x': n.x,
                              'y': n.y,
                              'theta': 0.0,
                              'node_id': n.id,
                              'is_node': true,
                            },
                          );
                        }
                      }
                      final List<_DirectDestination> destinations = uniqueDestinations.values.toList();

                      if (_selectedDirectId != null &&
                          !destinations.any((d) => d.id == _selectedDirectId)) {
                        _selectedDirectId = null;
                      }

                      return Row(
                        children: [
                          Icon(Icons.place_rounded, color: colors.primary, size: 20),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: DropdownButtonFormField<String>(
                              initialValue: _selectedDirectId,
                              isExpanded: true,
                              dropdownColor: colors.surface,
                              iconEnabledColor: colors.primary,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w500,
                                color: colors.textPrimary,
                              ),
                              hint: Text(
                                destinations.isEmpty
                                    ? 'No locations or nodes available'
                                    : 'Select target (location or node)...',
                                style: TextStyle(
                                    color: colors.textSecondary, fontSize: 13),
                              ),
                              decoration: InputDecoration(
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 8),
                                isDense: true,
                                filled: true,
                                fillColor: colors.surfaceSunken,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(8),
                                  borderSide: BorderSide(color: colors.border),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(8),
                                  borderSide: BorderSide(color: colors.border),
                                ),
                              ),
                              items: [
                                for (final d in destinations)
                                  DropdownMenuItem<String>(
                                    value: d.id,
                                    child: Row(
                                      children: [
                                        Icon(
                                          d.isNode
                                              ? Icons.adjust_rounded
                                              : (d.label.toLowerCase().contains('dock')
                                                  ? Icons.ev_station_rounded
                                                  : Icons.place_rounded),
                                          size: 15,
                                          color: d.isNode
                                              ? colors.accent
                                              : colors.primary,
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            d.label,
                                            style: TextStyle(
                                                color: colors.textPrimary,
                                                fontSize: 13,
                                                fontWeight: FontWeight.w500),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: (d.isNode
                                                    ? colors.accent
                                                    : colors.primary)
                                                .withValues(alpha: 0.12),
                                            borderRadius:
                                                BorderRadius.circular(4),
                                            border: Border.all(
                                              color: (d.isNode
                                                      ? colors.accent
                                                      : colors.primary)
                                                  .withValues(alpha: 0.3),
                                              width: 0.8,
                                            ),
                                          ),
                                          child: Text(
                                            d.isNode ? 'Node' : 'Location',
                                            style: TextStyle(
                                              fontSize: 9.5,
                                              fontWeight: FontWeight.w600,
                                              color: d.isNode
                                                  ? colors.accent
                                                  : colors.primary,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                              onChanged: destinations.isEmpty || _directDispatching
                                  ? null
                                  : (v) => setState(() => _selectedDirectId = v),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          FilledButton.icon(
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 12),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(8)),
                            ),
                            onPressed: _selectedDirectId == null || _directDispatching
                                ? null
                                : () async {
                                    final dest = destinations.firstWhere(
                                        (d) => d.id == _selectedDirectId);
                                    setState(() => _directDispatching = true);
                                    try {
                                      await widget.onDirectGo(dest.data);
                                    } finally {
                                      if (mounted) {
                                        setState(() => _directDispatching = false);
                                      }
                                    }
                                  },
                            icon: _directDispatching
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Icon(Icons.near_me_rounded, size: 16),
                            label: Text(_directDispatching ? 'Going...' : 'Go'),
                          ),
                        ],
                      );
                    },
                  );
                },
              ),
              const SizedBox(height: 6),
              Text(
                'Direct compute & move to location or route node across free space.',
                style: TextStyle(fontSize: 11, color: colors.textSecondary),
              ),
            ]
            // Content for Mode 1: Road Network Route Dispatcher (Shows ONLY Road Nodes)
            else ...[
              ValueListenableBuilder<RoadNetwork?>(
                valueListenable: RoadNetworkController.instance,
                builder: (context, roadNetwork, _) {
                  final nodes = roadNetwork?.nodes ?? const <RoadNode>[];
                  if (_selectedRoadNodeId != null &&
                      !nodes.any((n) => n.id == _selectedRoadNodeId)) {
                    _selectedRoadNodeId = null;
                  }

                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      DropdownButtonFormField<int>(
                        initialValue: _selectedRoadNodeId,
                        isExpanded: true,
                        dropdownColor: colors.surface,
                        iconEnabledColor: colors.primary,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w500,
                          color: colors.textPrimary,
                        ),
                        hint: Text(
                          nodes.isEmpty
                              ? 'No route nodes on this map'
                              : 'Select junction node...',
                          style: TextStyle(
                              color: colors.textSecondary, fontSize: 13),
                        ),
                        decoration: InputDecoration(
                          labelText: 'Target Junction Node',
                          labelStyle: TextStyle(
                              fontSize: 12, color: colors.textSecondary),
                          prefixIcon: Icon(Icons.alt_route_rounded,
                              color: colors.primary, size: 20),
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 8),
                          isDense: true,
                          filled: true,
                          fillColor: colors.surfaceSunken,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8),
                            borderSide: BorderSide(color: colors.border),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8),
                            borderSide: BorderSide(color: colors.border),
                          ),
                        ),
                        items: [
                          for (final node in nodes)
                            DropdownMenuItem<int>(
                              value: node.id,
                              child: Row(
                                children: [
                                  Icon(Icons.adjust_rounded,
                                      size: 15, color: colors.primary),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      '${node.name} (#${node.id})',
                                      style: TextStyle(
                                          color: colors.textPrimary,
                                          fontSize: 13),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                        onChanged: nodes.isEmpty
                            ? null
                            : (v) =>
                                setState(() => _selectedRoadNodeId = v),
                      ),
                      const SizedBox(height: AppSpacing.sm),

                      // Route Options: Blockage Policy & Timeout
                      Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: DropdownButtonFormField<String>(
                              initialValue: _reroutePolicy,
                              isExpanded: true,
                              dropdownColor: colors.surface,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: colors.textPrimary,
                              ),
                              decoration: InputDecoration(
                                labelText: 'Obstacle Policy',
                                labelStyle: TextStyle(
                                    fontSize: 11,
                                    color: colors.textSecondary),
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 6),
                                isDense: true,
                                filled: true,
                                fillColor: colors.surfaceSunken,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(8),
                                  borderSide:
                                      BorderSide(color: colors.border),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(8),
                                  borderSide:
                                      BorderSide(color: colors.border),
                                ),
                              ),
                              items: const [
                                DropdownMenuItem(
                                  value: 'wait_then_reroute',
                                  child: Text('Wait 5s & Detour',
                                      style: TextStyle(fontSize: 12)),
                                ),
                                DropdownMenuItem(
                                  value: 'immediate',
                                  child: Text('Immediate Detour',
                                      style: TextStyle(fontSize: 12)),
                                ),
                                DropdownMenuItem(
                                  value: 'halt_only',
                                  child: Text('Wait Only (Strict)',
                                      style: TextStyle(fontSize: 12)),
                                ),
                              ],
                              onChanged: (v) {
                                if (v != null) {
                                  setState(() => _reroutePolicy = v);
                                }
                              },
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            flex: 2,
                            child: DropdownButtonFormField<double>(
                              initialValue: _waitTimeoutSec,
                              isExpanded: true,
                              dropdownColor: colors.surface,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: colors.textPrimary,
                              ),
                              decoration: InputDecoration(
                                labelText: 'Timeout',
                                labelStyle: TextStyle(
                                    fontSize: 11,
                                    color: colors.textSecondary),
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 6),
                                isDense: true,
                                filled: true,
                                fillColor: colors.surfaceSunken,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(8),
                                  borderSide:
                                      BorderSide(color: colors.border),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(8),
                                  borderSide:
                                      BorderSide(color: colors.border),
                                ),
                              ),
                              items: const [
                                DropdownMenuItem(
                                  value: 3.0,
                                  child: Text('3s',
                                      style: TextStyle(fontSize: 12)),
                                ),
                                DropdownMenuItem(
                                  value: 5.0,
                                  child: Text('5s',
                                      style: TextStyle(fontSize: 12)),
                                ),
                                DropdownMenuItem(
                                  value: 10.0,
                                  child: Text('10s',
                                      style: TextStyle(fontSize: 12)),
                                ),
                              ],
                              onChanged: (v) {
                                if (v != null) {
                                  setState(() => _waitTimeoutSec = v);
                                }
                              },
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: AppSpacing.sm),

                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 12),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8)),
                        ),
                        onPressed: _selectedRoadNodeId == null || _dispatching
                            ? null
                            : () async {
                                setState(() => _dispatching = true);
                                try {
                                  await widget.onDispatchRoute(
                                    nodeId: _selectedRoadNodeId!,
                                    reroutePolicy: _reroutePolicy,
                                    waitTimeoutSec: _waitTimeoutSec,
                                  );
                                } finally {
                                  if (mounted) {
                                    setState(() => _dispatching = false);
                                  }
                                }
                              },
                        icon: _dispatching
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(Icons.route_rounded, size: 18),
                        label: Text(_dispatching
                            ? 'Dispatching...'
                            : 'Dispatch Route'),
                      ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 6),
              Text(
                'Topological routing along road network nodes with reroute options.',
                style: TextStyle(fontSize: 11, color: colors.textSecondary),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Blocks the controls below the live map while a dock/undock is actually
/// in progress — a scrim over the whole controls area (not just disabling
/// individual buttons) is the simpler fix for a real problem: the joystick,
/// rotate buttons, STOP, and the go-to picker all publish real
/// velocity/navigation commands, and one firing mid-maneuver is a genuine
/// way to fight the dock/undock itself, not just a confusing UI state.
class _DockBusyOverlay extends StatelessWidget {
  const _DockBusyOverlay({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    return Container(
      color: colors.surface.withValues(alpha: 0.85),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              height: 32,
              width: 32,
              child: CircularProgressIndicator(strokeWidth: 3),
            ),
            const SizedBox(height: AppSpacing.md),
            Text(label,
                style:
                    TextStyle(fontWeight: FontWeight.w600, fontSize: 16, color: colors.textPrimary)),
            const SizedBox(height: AppSpacing.xs),
            Text('Controls are disabled until this finishes.',
                style: TextStyle(color: colors.textSecondary)),
          ],
        ),
      ),
    );
  }
}

/// Safety interlock banner displayed in the teleop cockpit whenever the robot is inside
/// the dock safety zone or parked at the charging dock. Keeps controls visible while
/// clearly informing the operator that teleop commands are locked to prevent disturbing
/// dock contacts, with an instant one-tap action to undock safely to standoff.
class _DockZoneSafetyBanner extends StatelessWidget {
  const _DockZoneSafetyBanner({
    required this.onUndock,
    this.undocking = false,
  });

  final VoidCallback onUndock;
  final bool undocking;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md, vertical: AppSpacing.sm),
      decoration: BoxDecoration(
        color: colors.warning.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: colors.warning.withValues(alpha: 0.40),
          width: 1.5,
        ),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isNarrow = constraints.maxWidth < 360;

          final iconWidget = Container(
            padding: const EdgeInsets.all(AppSpacing.sm),
            decoration: BoxDecoration(
              color: colors.warning.withValues(alpha: 0.20),
              shape: BoxShape.circle,
            ),
            child: Icon(Icons.lock_rounded, size: 20, color: colors.warning),
          );

          final textContent = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 6,
                runSpacing: 2,
                children: [
                  Text(
                    'Dock Zone Safety Interlock',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 13,
                      color: colors.textPrimary,
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: colors.warning.withValues(alpha: 0.25),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      'LOCKED',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        color: colors.warning,
                        letterSpacing: 0.5,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                'Teleop velocity is locked to protect charger contacts. Undock to drive.',
                style: TextStyle(fontSize: 11, color: colors.textSecondary),
              ),
            ],
          );

          final undockBtn = FilledButton.icon(
            onPressed: undocking ? null : onUndock,
            icon: undocking
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                  )
                : const Icon(Icons.logout_rounded, size: 15),
            label: Text(
              undocking ? 'Undocking…' : 'Undock',
              style: const TextStyle(fontSize: 12),
            ),
            style: FilledButton.styleFrom(
              backgroundColor: colors.primary,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              minimumSize: Size.zero,
            ),
          );

          if (isNarrow) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    iconWidget,
                    const SizedBox(width: AppSpacing.md),
                    Expanded(child: textContent),
                  ],
                ),
                const SizedBox(height: AppSpacing.sm),
                undockBtn,
              ],
            );
          }

          return Row(
            children: [
              iconWidget,
              const SizedBox(width: AppSpacing.md),
              Expanded(child: textContent),
              const SizedBox(width: AppSpacing.sm),
              undockBtn,
            ],
          );
        },
      ),
    );
  }
}

class _NavProgressCard extends StatelessWidget {
  const _NavProgressCard({
    required this.navStatus,
    required this.distanceTraveled,
    this.linearSpeed,
    required this.onCancel,
  });

  final Map<String, dynamic> navStatus;
  final double distanceTraveled;
  final double? linearSpeed;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final target = navStatus['target'] as Map<String, dynamic>?;
    final destName = (target?['waypoint'] as String?)?.isNotEmpty == true
        ? target!['waypoint'] as String
        : (target?['x'] != null
            ? '(${(target!['x'] as num).toStringAsFixed(2)}, ${(target['y'] as num).toStringAsFixed(2)})'
            : 'Active Goal');
    final distRem = (navStatus['distance_remaining'] as num?)?.toDouble();
    final elapsedSec = (navStatus['elapsed_sec'] as num?)?.toInt() ?? 0;
    final elapsedStr =
        '${(elapsedSec ~/ 60).toString().padLeft(2, '0')}:${(elapsedSec % 60).toString().padLeft(2, '0')}';

    return Card(
      elevation: 2,
      color: Theme.of(context).cardColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: colors.primary, width: 1.5),
      ),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: colors.primary.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 10,
                        height: 10,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: colors.primary,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        'NAVIGATING',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: colors.primary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    'To: $destName',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.bold,
                      color: colors.textPrimary,
                    ),
                  ),
                ),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.danger,
                    foregroundColor: Colors.white,
                    minimumSize: const Size(0, 32),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  onPressed: onCancel,
                  icon: const Icon(Icons.cancel_rounded, size: 16),
                  label: const Text(
                    'Cancel Goal',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            const Divider(height: 1),
            const SizedBox(height: AppSpacing.sm),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _ProgressMetric(
                  label: 'Traveled',
                  value: '${distanceTraveled.toStringAsFixed(2)} m',
                  icon: Icons.timeline_rounded,
                ),
                _ProgressMetric(
                  label: 'Remaining',
                  value:
                      distRem != null ? '${distRem.toStringAsFixed(2)} m' : '—',
                  icon: Icons.flag_rounded,
                ),
                _ProgressMetric(
                  label: 'Elapsed',
                  value: elapsedStr,
                  icon: Icons.timer_outlined,
                ),
                if (linearSpeed != null)
                  _ProgressMetric(
                    label: 'Speed',
                    value: '${linearSpeed!.abs().toStringAsFixed(2)} m/s',
                    icon: Icons.speed_rounded,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ProgressMetric extends StatelessWidget {
  const _ProgressMetric({
    required this.label,
    required this.value,
    required this.icon,
  });

  final String label;
  final String value;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 16, color: colors.primary),
        const SizedBox(width: 6),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style:
                  TextStyle(fontSize: 10, color: colors.textSecondary),
            ),
            Text(
              value,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: colors.textPrimary,
              ),
            ),
          ],
        ),
      ],
    );
  }
}
