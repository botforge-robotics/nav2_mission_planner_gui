import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geometry_msgs/msg.dart' as geometry_msgs;
import 'package:provider/provider.dart';
import 'package:ros2_api/ros2_api.dart';
import 'package:std_msgs/msg.dart' as std_msgs;

import '../../providers/connection_provider.dart';
import '../../providers/fleet_provider.dart';
import '../../providers/robot_telemetry_provider.dart';
import '../../providers/setup_flow_controller.dart';
import '../../services/active_map_controller.dart';
import '../../services/gamepad_service.dart';
import '../../services/map_layers_controller.dart';
import '../../services/mode_transition_tracker.dart';
import '../../services/sdk_api_service.dart';
import '../../theme/app_theme.dart';
import '../../theme/breakpoints.dart';
import '../../widgets/app_shell/app_shell.dart';
import '../../widgets/design/hud_chip.dart';
import '../../widgets/map/occupancy_grid_view.dart';
import '../../widgets/teleop/drive_pad.dart';
import '../setup/setup_complete_screen.dart';

/// The "Import / Create Map" flow: starts a real SLAM mapping session
/// (`POST /mode {mode: "mapping"}`), shows the map being built live off the
/// same `/map` topic every other map view uses, and finishes with the
/// atomic FINISH_MAPPING call (`POST /mapping/finish`) — stop SLAM, save,
/// switch navigation onto the new map, one call instead of three.
///
/// Mapping and navigation can't run at once (both own the map->odom
/// transform — see mode.py's own module docstring), so this screen
/// confirms before starting, and remembers whatever map was active before
/// so "Cancel" can put navigation back the way it found it rather than
/// just leaving the robot idle. The confirmation also nudges the operator to
/// place the robot at its dock before starting — wherever mapping begins is
/// what SLAM (and this app's own dock-pose save flow) will later treat as
/// the dock's position in the new map.
///
/// The live map view embeds the same [DrivePad] Teleop uses (driving the
/// robot around is the whole point of a mapping session) plus a small HUD —
/// live x/y/heading top-left, speed bottom-left — so the operator doesn't
/// have to glance at a different screen while building the map.
class CreateMapScreen extends StatefulWidget {
  const CreateMapScreen({
    super.key,
    this.fromSetup = false,
    this.alreadyMapping = false,
  });

  static bool isOpen = false;

  static DateTime? _suppressAutoOpenUntil;
  static bool get isSuppressingAutoOpen =>
      _suppressAutoOpenUntil != null &&
      DateTime.now().isBefore(_suppressAutoOpenUntil!);

  static void suppressAutoOpen({Duration duration = const Duration(seconds: 25)}) {
    _suppressAutoOpenUntil = DateTime.now().add(duration);
  }

  final bool fromSetup;

  /// When true, mapping is already running on the robot — skip the
  /// `setMode('mapping')` call and go straight to the live mapping view.
  /// Used when the screen is auto-opened by the `/robot_mode` topic
  /// subscription detecting that mapping started externally.
  final bool alreadyMapping;

  @override
  State<CreateMapScreen> createState() => _CreateMapScreenState();
}

class _CreateMapScreenState extends State<CreateMapScreen> {
  _Phase _phase = _Phase.confirming;
  String? _previousMap;
  String? _error;
  String? _selectedFleetRobotId;
  String? _selectedFleetLevelId;
  String? _selectedFleetLevelName;
  Timer? _fleetPollTimer;
  Uint8List? _fleetPreviewPng;
  String? _fleetLastPreviewTs;
  Map<String, dynamic>? _fleetMappingStatus;

  /// Non-null while a slow mode-switch (cancel → restore previous map, or
  /// finish → stop SLAM + save + switch navigation) is in flight — both can
  /// legitimately take up to a couple of minutes server-side (see
  /// SdkApiService's own timeout comments), so this drives a full busy
  /// overlay with a message specific to which one is running, rather than
  /// leaving the screen looking merely unresponsive.
  String? _busyMessage;
  bool get _busy => _busyMessage != null;

  /// When creating a new map, mapping begins at the charging dock facing
  /// outwards. The initial position of the robot in the map frame defines
  /// the dock position. As the robot drives away, the departure heading sets
  /// the dock angle and the standoff point (0.7m in front of dock).
  ({double x, double y, double theta})? _dockPose;
  ({double x, double y, double theta})? _standoffPose;
  bool _hasMovedAwayFromDock = false;
  double? _mappingStartRx;
  double? _mappingStartRy;
  double? _mappingAnchorYawRad;

  final FocusNode _keyboardFocusNode = FocusNode();
  bool _cockpitCollapsed = false;
  double _selectedSpeed = 0.25;

  SdkApiService? _api;

  SdkApiService? _apiFor(String? ip) {
    if (ip == null || ip.trim().isEmpty) return null;
    if (_api == null || _api!.robotIp != ip) _api = SdkApiService(ip);
    return _api;
  }

  @override
  void initState() {
    super.initState();
    CreateMapScreen.isOpen = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _confirmStart();
    });
  }

  String? _getRobotIp() {
    final fleet = context.read<FleetProvider>();
    final conn = context.read<ConnectionProvider>();
    if (fleet.isFleetMode && !conn.isConnected) return null;
    final connIp = conn.robot?.ip;
    if (connIp != null && connIp.isNotEmpty) return connIp;
    try {
      final setupIp = context.read<SetupFlowController>().selectedRobot?.ip;
      if (setupIp != null && setupIp.isNotEmpty) return setupIp;
    } catch (_) {}
    return null;
  }

  Future<void> _confirmStart() async {
    final ip = _getRobotIp();
    final api = _apiFor(ip);
    if (api == null) {
      final fleet = context.read<FleetProvider>();
      if (!fleet.isFleetMode || fleet.api == null) {
        if (mounted) {
          setState(() {
            _error = 'No robot connected and Fleet Server Mode is disabled.';
          });
        }
        return;
      }
      if (fleet.robots.isEmpty) {
        if (mounted) {
          setState(() {
            _error = 'No fleet robots available. Start Gazebo or add a robot first.';
          });
        }
        return;
      }
      String pickedRobotId = _selectedFleetRobotId ?? fleet.robots.first.id;
      String? pickedLevelId = _selectedFleetLevelId ??
          (fleet.levels.isNotEmpty ? fleet.levels.first.id : null);
      String? pickedLevel = _selectedFleetLevelName ??
          (fleet.levels.isNotEmpty ? fleet.levels.first.name : 'L1');

      final ok = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDlgState) {
            final currentLevels = ctx.watch<FleetProvider>().levels;
            return AlertDialog(
              title: const Text('Select Robot & Floor to Map'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  DropdownButtonFormField<String>(
                    initialValue: pickedRobotId,
                    decoration: const InputDecoration(
                      labelText: 'Robot',
                      prefixIcon: Icon(Icons.smart_toy_rounded),
                    ),
                    items: fleet.robots.map((r) {
                      return DropdownMenuItem<String>(
                        value: r.id,
                        child: Text('${r.name} (${r.levelName ?? "L1"})'),
                      );
                    }).toList(),
                    onChanged: (v) {
                      if (v != null) setDlgState(() => pickedRobotId = v);
                    },
                  ),
                  const SizedBox(height: 12),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: DropdownButtonFormField<String>(
                          key: ValueKey('lvl_${currentLevels.length}_$pickedLevel'),
                          initialValue: currentLevels.any((l) => l.name == pickedLevel)
                              ? pickedLevel
                              : (currentLevels.isNotEmpty ? currentLevels.first.name : null),
                          decoration: const InputDecoration(
                            labelText: 'Target Floor',
                            prefixIcon: Icon(Icons.layers_rounded),
                          ),
                          items: currentLevels.map((l) {
                            return DropdownMenuItem<String>(
                              value: l.name,
                              child: Text(l.elevation == 0
                                  ? '${l.name} (Ground Floor)'
                                  : '${l.name} (${l.elevation.toStringAsFixed(1)}m)'),
                            );
                          }).toList(),
                          onChanged: (v) {
                            setDlgState(() {
                              pickedLevel = v;
                              final lvl = currentLevels.where((l) => l.name == v).firstOrNull;
                              pickedLevelId = lvl?.id;
                            });
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        onPressed: () async {
                          final nameCtrl = TextEditingController();
                          final elevCtrl = TextEditingController(text: '8.0');
                          String? addErr;
                          bool saving = false;
                          final created = await showDialog<bool>(
                            context: ctx,
                            builder: (addCtx) => StatefulBuilder(
                              builder: (addCtx, setAddState) => AlertDialog(
                                title: const Text('Add New Floor / Level'),
                                content: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    TextField(
                                      controller: nameCtrl,
                                      autofocus: true,
                                      decoration: const InputDecoration(
                                        labelText: 'Level Name',
                                        hintText: 'e.g. L3, B1, L5, Mezzanine',
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    TextField(
                                      controller: elevCtrl,
                                      keyboardType: const TextInputType.numberWithOptions(signed: true, decimal: true),
                                      decoration: const InputDecoration(
                                        labelText: 'Elevation (meters)',
                                        hintText: 'e.g. 8.0 or -4.0',
                                      ),
                                    ),
                                    if (addErr != null) ...[
                                      const SizedBox(height: 8),
                                      Text(addErr!, style: const TextStyle(color: AppColors.danger, fontSize: 12)),
                                    ],
                                  ],
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: saving ? null : () => Navigator.pop(addCtx, false),
                                    child: const Text('Cancel'),
                                  ),
                                  ElevatedButton(
                                    onPressed: saving
                                        ? null
                                        : () async {
                                            final lvlName = nameCtrl.text.trim();
                                            final elev = double.tryParse(elevCtrl.text.trim()) ?? 0.0;
                                            if (lvlName.isEmpty) {
                                              setAddState(() => addErr = 'Enter a level name');
                                              return;
                                            }
                                            setAddState(() {
                                              saving = true;
                                              addErr = null;
                                            });
                                            try {
                                              final buildingId = currentLevels.isNotEmpty
                                                  ? currentLevels.first.buildingId
                                                  : null;
                                              final createdLvl = await fleet.api!.createLevel(
                                                name: lvlName,
                                                elevation: elev,
                                                buildingId: buildingId,
                                              );
                                              await fleet.refreshFleet();
                                              pickedLevel = createdLvl.name;
                                              pickedLevelId = createdLvl.id;
                                              if (addCtx.mounted) Navigator.pop(addCtx, true);
                                            } catch (e) {
                                              setAddState(() {
                                                saving = false;
                                                addErr = '$e';
                                              });
                                            }
                                          },
                                    child: Text(saving ? 'Adding…' : 'Create Level'),
                                  ),
                                ],
                              ),
                            ),
                          );
                          if (created == true && ctx.mounted) {
                            setDlgState(() {});
                          }
                        },
                        icon: const Icon(Icons.add_rounded, size: 18),
                        label: const Text('New'),
                      ),
                    ],
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Cancel'),
                ),
                ElevatedButton.icon(
                  onPressed: () => Navigator.pop(ctx, true),
                  icon: const Icon(Icons.map_rounded),
                  label: const Text('Start Mapping'),
                ),
              ],
            );
          },
        ),
      );

      if (!mounted) return;
      if (ok != true) {
        Navigator.of(context).pop();
        return;
      }
      _selectedFleetRobotId = pickedRobotId;
      _selectedFleetLevelId = pickedLevelId;
      _selectedFleetLevelName = pickedLevel;
      await _startMapping();
      return;
    }

    // Remember what's currently running so Cancel can restore it.
    try {
      final mode = await api.modeStatus();
      _previousMap = mode['map'] as String?;
    } on SdkApiException {
      // Non-fatal — Cancel just falls back to idle if this couldn't be read.
    }

    if (!mounted) return;

    // When launched from the onboarding setup flow, operator already reviewed
    // dock instructions on the dedicated setup screen and chose "Create Map".
    // When alreadyMapping, mapping was started externally — just show the view.
    if (widget.fromSetup || widget.alreadyMapping) {
      if (widget.alreadyMapping) {
        // Mapping is already running on the robot — skip setMode, just
        // show the live mapping view immediately.
        _refreshMappingAnchorYaw(api);
        setState(() {
          _phase = _Phase.mapping;
        });
      } else {
        await _startMapping();
      }
      return;
    }
    final isDesktop = MediaQuery.sizeOf(context).width >= 800 ||
        Breakpoints.of(context) == DeviceClass.desktop;
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => _DockInstructionDialog(
        previousMap: _previousMap,
        isDesktop: isDesktop,
      ),
    );

    if (!mounted) return;
    if (confirmed != true) {
      AppShell.selectTab(0);
      Navigator.of(context).popUntil((route) => route.isFirst);
      return;
    }
    await _startMapping();
  }

  Future<void> _startMapping() async {
    final ip = _getRobotIp();
    final api = _apiFor(ip);
    if (api == null) {
      final fleet = context.read<FleetProvider>();
      if (fleet.isFleetMode && fleet.api != null && fleet.robots.isNotEmpty) {
        final targetId = _selectedFleetRobotId ?? fleet.robots.first.id;
        _selectedFleetRobotId = targetId;
        final targetName = fleet.robots
                .where((r) => r.id == targetId)
                .map((r) => r.name)
                .firstOrNull ??
            fleet.robots.first.name;
        setState(() {
          _busyMessage = 'Starting fleet mapping on $targetName…';
          _error = null;
        });
        try {
          await fleet.api!.sendRobotMappingCommand(
            targetId,
            'start',
            levelId: _selectedFleetLevelId,
            levelName: _selectedFleetLevelName,
          );
          if (!mounted) return;
          _startFleetMappingPoll(targetId);
          setState(() {
            _phase = _Phase.mapping;
            _busyMessage = null;
          });
        } catch (e) {
          if (!mounted) return;
          setState(() {
            _busyMessage = null;
            _error = 'Fleet mapping start failed: $e';
          });
        }
        return;
      }
      setState(() {
        _busyMessage = null;
        _error = 'Robot IP address not found. Please ensure robot is connected.';
      });
      return;
    }
    setState(() {
      _busyMessage = 'Starting mapping…';
      _error = null;
    });
    try {
      const maxAttempts = 5;
      for (var attempt = 1; attempt <= maxAttempts; attempt++) {
        try {
          await api.setMode('mapping');
          break;
        } on SdkApiException catch (e) {
          final isBooting = e.isUnreachable ||
              e.code == 'service_unavailable' ||
              e.status == 503;
          if (!isBooting || attempt == maxAttempts) rethrow;
          if (mounted) {
            setState(() {
              _busyMessage =
                  'Waiting for robot services… (retry $attempt/$maxAttempts)';
            });
          }
          await Future.delayed(const Duration(seconds: 2));
          if (!mounted) return;
        }
      }
      if (!mounted) return;
      context.read<RobotTelemetryProvider>().resetForMapping();
      _dockPose = null;
      _standoffPose = null;
      _hasMovedAwayFromDock = false;
      _mappingStartRx = null;
      _mappingStartRy = null;
      await _refreshMappingAnchorYaw(api);
      setState(() {
        _phase = _Phase.mapping;
        _busyMessage = null;
      });
    } on SdkApiException catch (e) {
      if (!mounted) return;
      // If the robot actually succeeded in starting mapping (e.g. ROS call delayed or already active),
      // verify the robot mode before showing a failure.
      try {
        final currentMode = await api.modeStatus();
        if (currentMode['mode'] == 'mapping' && mounted) {
          context.read<RobotTelemetryProvider>().resetForMapping();
          setState(() {
            _phase = _Phase.mapping;
            _busyMessage = null;
            _error = null;
          });
          return;
        }
      } catch (_) {}

      setState(() {
        _busyMessage = null;
        _error = e.isUnreachable
            ? "Creating a map needs navpro-sdk.service — it isn't reachable right now."
            : e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyMessage = null;
        _error = 'Failed to start mapping: $e';
      });
    }
  }

  Future<void> _refreshMappingAnchorYaw(SdkApiService api) async {
    try {
      final res = await api.modeStatus();
      final raw = res['mapping_anchor_yaw'];
      if (raw is num && mounted) {
        setState(() => _mappingAnchorYawRad = raw.toDouble());
      }
    } catch (_) {}
  }

  Subscriber<std_msgs.StringMessage>? _modeSub;
  Ros2? _modeRos2;

  void _setupModeSubscription() {
    final ros2 = context.read<ConnectionProvider>().ros2;
    if (ros2 == null) {
      _modeSub?.unsubscribe();
      _modeSub = null;
      _modeRos2 = null;
      return;
    }
    if (_modeRos2 != ros2 || _modeSub == null) {
      _modeSub?.unsubscribe();
      _modeRos2 = ros2;
      _modeSub = Subscriber<std_msgs.StringMessage>(
        name: '/robot_mode',
        type: std_msgs.StringMessage().fullType,
        prototype: std_msgs.StringMessage(),
        qos: const {'durability': 'transient_local'},
        ros2: ros2,
        callback: (msg) {
          if (msg.data == 'mapping' && _phase == _Phase.confirming && mounted) {
            context.read<RobotTelemetryProvider>().resetForMapping();
            setState(() {
              _phase = _Phase.mapping;
              _busyMessage = null;
              _error = null;
            });
          }
        },
      );
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _setupModeSubscription();
  }

  Publisher<geometry_msgs.Twist>? _cmdVelPub;
  Ros2? _cmdVelRos2;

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

  void _startFleetMappingPoll(String robotId) {
    _fleetPollTimer?.cancel();
    _fleetPreviewPng = null;
    _fleetLastPreviewTs = null;
    _fleetMappingStatus = null;
    bool inFlight = false;
    _fleetPollTimer = Timer.periodic(const Duration(milliseconds: 500), (_) async {
      if (!mounted || inFlight) return;
      final fleet = context.read<FleetProvider>();
      final fApi = fleet.api;
      if (fApi == null) return;
      inFlight = true;
      try {
        final status = await fApi.getRobotMappingStatus(robotId);
        final ts = status['previewUpdatedAt'] as String?;
        Uint8List? png;
        if (ts != null && ts != _fleetLastPreviewTs) {
          png = await fApi.getRobotMappingPreviewBytes(robotId);
        }
        if (!mounted) return;
        setState(() {
          _fleetMappingStatus = status;
          if (png != null && png.isNotEmpty) {
            _fleetPreviewPng = png;
            _fleetLastPreviewTs = ts;
          }
        });
      } catch (_) {
        // Keep polling gracefully
      } finally {
        inFlight = false;
      }
    });
  }

  void _stopFleetMappingPoll() {
    _fleetPollTimer?.cancel();
    _fleetPollTimer = null;
  }

  @override
  void dispose() {
    CreateMapScreen.isOpen = false;
    _stopFleetMappingPoll();
    _modeSub?.unsubscribe();
    _modeSub = null;
    _cmdVelPub?.shutdown();
    _keyboardFocusNode.dispose();
    super.dispose();
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent || event is KeyRepeatEvent) {
      final key = event.logicalKey;
      if (key == LogicalKeyboardKey.keyW || key == LogicalKeyboardKey.arrowUp) {
        _onVelocity(_selectedSpeed, 0.0);
        return KeyEventResult.handled;
      } else if (key == LogicalKeyboardKey.keyS || key == LogicalKeyboardKey.arrowDown) {
        _onVelocity(-_selectedSpeed, 0.0);
        return KeyEventResult.handled;
      } else if (key == LogicalKeyboardKey.keyA || key == LogicalKeyboardKey.arrowLeft) {
        _onVelocity(0.0, 0.40);
        return KeyEventResult.handled;
      } else if (key == LogicalKeyboardKey.keyD || key == LogicalKeyboardKey.arrowRight) {
        _onVelocity(0.0, -0.40);
        return KeyEventResult.handled;
      } else if (key == LogicalKeyboardKey.space) {
        _stopMotion();
        return KeyEventResult.handled;
      }
    } else if (event is KeyUpEvent) {
      final key = event.logicalKey;
      if (key == LogicalKeyboardKey.keyW ||
          key == LogicalKeyboardKey.arrowUp ||
          key == LogicalKeyboardKey.keyS ||
          key == LogicalKeyboardKey.arrowDown ||
          key == LogicalKeyboardKey.keyA ||
          key == LogicalKeyboardKey.arrowLeft ||
          key == LogicalKeyboardKey.keyD ||
          key == LogicalKeyboardKey.arrowRight) {
        _stopMotion();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  void _openLayersPanel() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => Container(
        decoration: BoxDecoration(
          color: AppColors.of(context).surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(AppSpacing.cardRadius)),
        ),
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
        child: ValueListenableBuilder<Set<MapLayer>>(
          valueListenable: MapLayersController.instance,
          builder: (context, visible, _) {
            Widget tile(MapLayer layer, IconData icon, String title, String subtitle) {
              return CheckboxListTile(
                secondary: Icon(icon, color: AppColors.of(context).textSecondary),
                title: Text(title),
                subtitle: Text(subtitle),
                value: visible.contains(layer),
                onChanged: (checked) =>
                    MapLayersController.instance.setVisible(layer, checked ?? false),
              );
            }
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(AppSpacing.lg, 0, AppSpacing.lg, AppSpacing.sm),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text('Map Layers', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
                  ),
                ),
                tile(MapLayer.laserScan, Icons.radar_rounded, 'Laser Scan', 'Live 2D LiDAR points from /scan_filtered'),
                tile(MapLayer.globalCostmap, Icons.grid_on_rounded, 'Global Costmap', 'Inflation obstacles and planner cost field'),
                tile(MapLayer.localCostmap, Icons.grid_4x4_rounded, 'Local Costmap', 'Dynamic obstacles detected in real time'),
                tile(MapLayer.dock, Icons.ev_station_rounded, 'Charging Dock', 'Start and dock pose marker'),
                const SizedBox(height: AppSpacing.sm),
              ],
            );
          },
        ),
      ),
    );
  }

  bool _velocitySending = false;
  ({double linear, double angular})? _pendingVelocity;

  Future<void> _onVelocity(double linear, double angular) async {
    final pub = _getCmdVelPublisher();
    final ros2 = _cmdVelRos2;
    if (pub != null && ros2 != null && ros2.status == Status.connected) {
      final twist = geometry_msgs.Twist(
        linear: geometry_msgs.Vector3(x: linear, y: 0.0, z: 0.0),
        angular: geometry_msgs.Vector3(x: 0.0, y: 0.0, z: angular),
      );
      pub.publish(twist);
      return;
    }

    _pendingVelocity = (linear: linear, angular: angular);
    if (_velocitySending) return;
    _velocitySending = true;

    final api = _apiFor(_getRobotIp());
    final fleet = context.read<FleetProvider>();

    while (_pendingVelocity != null) {
      final cmd = _pendingVelocity!;
      _pendingVelocity = null;
      try {
        if (api != null) {
          await api.setVelocity(cmd.linear, cmd.angular);
        } else if (fleet.isFleetMode &&
            fleet.api != null &&
            _selectedFleetRobotId != null) {
          await fleet.api!.sendRobotTeleop(
            _selectedFleetRobotId!,
            cmd.linear,
            cmd.angular,
          );
        }
      } catch (_) {
        // Best-effort
      }
    }
    _velocitySending = false;
  }

  Future<void> _stopMotion() async {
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
    final api = _apiFor(_getRobotIp());
    try {
      if (api != null) {
        await api.stopMotion();
      } else {
        final fleet = context.read<FleetProvider>();
        if (fleet.isFleetMode &&
            fleet.api != null &&
            _selectedFleetRobotId != null) {
          await fleet.api!.sendRobotTeleop(_selectedFleetRobotId!, 0.0, 0.0);
        }
      }
    } catch (_) {
      // Best-effort
    }
  }

  Future<void> _cancel() async {
    _dockPose = null;
    _standoffPose = null;
    _hasMovedAwayFromDock = false;
    _mappingStartRx = null;
    _mappingStartRy = null;
    final ip = _getRobotIp();
    final api = _apiFor(ip);
    if (api == null) {
      final fleet = context.read<FleetProvider>();
      if (fleet.isFleetMode && fleet.api != null && fleet.robots.isNotEmpty) {
        try {
          await fleet.api!.sendRobotMappingCommand(
              _selectedFleetRobotId ?? fleet.robots.first.id, 'stop');
        } catch (_) {}
        _stopFleetMappingPoll();
        if (!mounted) return;
        context.read<RobotTelemetryProvider>().exitMappingMode();
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
      return;
    }
    final prevMap = (_previousMap != null &&
            _previousMap != 'default' &&
            _previousMap!.trim().isNotEmpty)
        ? _previousMap
        : null;
    setState(() => _busyMessage = prevMap != null
        ? 'Restoring "$prevMap"…'
        : 'Stopping mapping…');
    CreateMapScreen.suppressAutoOpen(duration: const Duration(seconds: 30));
    try {
      ModeTransitionTracker.instance.startStoppingMapping(
        targetMode: prevMap != null ? 'navigation' : 'idle',
        duration: const Duration(seconds: 35),
      );
      if (prevMap != null) {
        await api
            .setMode('navigation', map: prevMap)
            .timeout(const Duration(seconds: 25));
      } else {
        await api.setMode('idle').timeout(const Duration(seconds: 15));
      }

      if (mounted) {
        setState(() => _busyMessage = 'Completing mode transition…');
      }

      // Wait for robot mode to transition out of mapping
      for (int i = 0; i < 30; i++) {
        try {
          final res = await api.modeStatus().timeout(const Duration(seconds: 2));
          final m = res['mode'] as String?;
          if (m != null && m != 'mapping') {
            ModeTransitionTracker.instance.onSdkModeUpdated(m);
            break;
          }
        } catch (_) {}
        await Future.delayed(const Duration(milliseconds: 500));
      }

      ModeTransitionTracker.instance.clear();
      if (!mounted) return;
      context.read<RobotTelemetryProvider>().exitMappingMode();
      if (widget.fromSetup && ip != null) {
        api.dismissSetup().catchError((_) => <String, dynamic>{});
      }
      AppShell.selectTab(0);
      Navigator.of(context).popUntil((route) => route.isFirst);
    } on TimeoutException {
      ModeTransitionTracker.instance.clear();
      if (!mounted) return;
      context.read<RobotTelemetryProvider>().exitMappingMode();
      if (widget.fromSetup && ip != null) {
        api.dismissSetup().catchError((_) => <String, dynamic>{});
      }
      AppShell.selectTab(0);
      Navigator.of(context).popUntil((route) => route.isFirst);
    } on SdkApiException catch (e) {
      if (!mounted) return;
      ModeTransitionTracker.instance.clear();
      setState(() {
        _busyMessage = null;
        _error = e.message;
      });
    }
  }

  Future<void> _finish() async {
    final result = await showDialog<_SaveMapResult>(
      context: context,
      builder: (dialogContext) => _NameMapDialog(
        initialLevelId: _selectedFleetLevelId,
        initialMapName: _selectedFleetLevelName,
      ),
    );
    if (result == null || result.name.isEmpty || !mounted) return;
    if (result.levelId != null && result.levelId!.isNotEmpty) {
      _selectedFleetLevelId = result.levelId;
      final lvl = context
          .read<FleetProvider>()
          .levels
          .where((l) => l.id == result.levelId)
          .firstOrNull;
      if (lvl != null) _selectedFleetLevelName = lvl.name;
    }
    await _save(result.name, overwrite: false);
  }

  Future<void> _save(String name, {required bool overwrite}) async {
    final api = _apiFor(_getRobotIp());
    if (api == null) {
      final fleet = context.read<FleetProvider>();
      if (fleet.isFleetMode && fleet.api != null && fleet.robots.isNotEmpty) {
        final targetId = _selectedFleetRobotId ?? fleet.robots.first.id;
        final targetLevelId = _selectedFleetLevelId ??
            (fleet.levels.isNotEmpty ? fleet.levels.first.id : null);
        setState(() {
          _busyMessage = 'Saving "$name" to ${_selectedFleetLevelName ?? "floor"}…';
          _error = null;
        });
        try {
          await fleet.api!.sendRobotMappingCommand(
            targetId,
            'save',
            mapName: name,
            levelId: targetLevelId,
            levelName: _selectedFleetLevelName,
          );
          String finalState = 'saving';
          String? saveErr;
          for (int i = 0; i < 30; i++) {
            await Future.delayed(const Duration(milliseconds: 500));
            try {
              final st = await fleet.api!.getRobotMappingStatus(targetId);
              final s = st['state'] as String? ?? '';
              if (s == 'saved' || s == 'idle') {
                finalState = s;
                break;
              }
              if (s == 'error') {
                finalState = 'error';
                saveErr = st['error'] as String?;
                break;
              }
            } catch (_) {}
          }
          _stopFleetMappingPoll();
          await fleet.refreshFleet();
          if (!mounted) return;
          if (finalState == 'error') {
            setState(() {
              _busyMessage = null;
              _error = saveErr ?? 'Map save failed on fleet robot.';
            });
            return;
          }
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Map "$name" saved & uploaded to ${_selectedFleetLevelName ?? "floor"}!'),
              backgroundColor: Colors.green,
            ),
          );
          context.read<RobotTelemetryProvider>().exitMappingMode();
          Navigator.of(context).popUntil((route) => route.isFirst);
        } catch (e) {
          if (!mounted) return;
          setState(() {
            _busyMessage = null;
            _error = 'Failed to save fleet map: $e';
          });
        }
      }
      return;
    }
    setState(() {
      _busyMessage =
          'Saving "$name" and switching navigation onto it — this can take a few minutes…';
      _error = null;
    });
    CreateMapScreen.suppressAutoOpen(duration: const Duration(seconds: 45));
    try {
      ModeTransitionTracker.instance.startStoppingMapping(
        targetMode: 'navigation',
        duration: const Duration(seconds: 60),
      );

      // Persist dock pose and waypoints explicitly for the newly created map
      final dp = _dockPose ?? (x: 0.0, y: 0.0, theta: 0.0);
      final sp = _standoffPose ?? (
        x: dp.x + 0.70 * cos(dp.theta),
        y: dp.y + 0.70 * sin(dp.theta),
        theta: dp.theta,
      );
      final dockAngle = atan2(sp.y - dp.y, sp.x - dp.x);
      final standoffAngle = atan2(dp.y - sp.y, dp.x - sp.x);
      try {
        await api.saveWaypoint('Charging Dock',
            x: dp.x, y: dp.y, theta: dockAngle, type: 'dock', map: name);
        await api.saveWaypoint('Dock Standoff',
            x: sp.x, y: sp.y, theta: standoffAngle, type: 'dock', map: name);
        await api.setDockPose(x: dp.x, y: dp.y, theta: dockAngle, map: name);
      } catch (_) {}

      await api.finishMapping(name, overwrite: overwrite);
      try {
        await ActiveMapController.instance.switchMap(api, name);
      } catch (_) {}

      if (mounted) {
        setState(() {
          _busyMessage = 'Activating navigation mode…';
        });
      }

      // Wait for robot mode to transition out of mapping
      for (int i = 0; i < 30; i++) {
        try {
          final res = await api.modeStatus().timeout(const Duration(seconds: 2));
          final m = res['mode'] as String?;
          if (m != null && m != 'mapping') {
            ModeTransitionTracker.instance.onSdkModeUpdated(m);
            break;
          }
        } catch (_) {}
        await Future.delayed(const Duration(milliseconds: 500));
      }

      ModeTransitionTracker.instance.clear();
      if (!mounted) return;
      context.read<RobotTelemetryProvider>().exitMappingMode();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Saved "$name" and switched navigation onto it.')));
      if (widget.fromSetup) {
        Navigator.of(context).pushAndRemoveUntil(
          MaterialPageRoute(
            builder: (_) => SetupCompleteScreen(createdMapName: name),
          ),
          (route) => false,
        );
      } else {
        AppShell.selectTab(0);
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
    } on TimeoutException {
      ModeTransitionTracker.instance.clear();
      if (!mounted) return;
      context.read<RobotTelemetryProvider>().exitMappingMode();
      AppShell.selectTab(0);
      Navigator.of(context).popUntil((route) => route.isFirst);
    } on SdkApiException catch (e) {
      if (!mounted) return;
      ModeTransitionTracker.instance.clear();
      if (e.code == 'map_exists') {
        // finishMapping already stopped SLAM (mode → idle) and the map data
        // was physically saved by map_saver — only the "is it new?" check
        // failed. Re-calling finishMapping would fail with "not_mapping"
        // because SLAM is already down. Instead, re-save via the standalone
        // maps endpoint with overwrite, then activate the map.
        setState(() => _busyMessage = null);
        final overwriteConfirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Map Already Exists'),
            content: Text('A map named "$name" already exists. Replace it?'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(dialogContext, false),
                  child: const Text('Cancel')),
              FilledButton(
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: const Text('Replace')),
            ],
          ),
        );
        if (overwriteConfirmed == true && mounted) {
          await _save(name, overwrite: true);
        }
        return;
      }
      setState(() {
        _busyMessage = null;
        _error = e.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final connection = context.watch<ConnectionProvider>();
    final ros2 = connection.ros2;
    final telemetry = context.watch<RobotTelemetryProvider>();
    final ip = connection.robot?.ip;
    final api = _apiFor(ip);

    GamepadService.instance.updateConnection(
      ros2: ros2,
      sdkApi: api,
      isDockZoneLocked: false,
    );

    final rx = telemetry.poseX;
    final ry = telemetry.poseY;
    final rTheta = telemetry.poseTheta ?? 0.0;
    if (rx != null && ry != null) {
      if (_mappingStartRx == null || _mappingStartRy == null) {
        _mappingStartRx = rx;
        _mappingStartRy = ry;
        _dockPose = (x: rx, y: ry, theta: rTheta);
        _standoffPose = (
          x: rx + 0.70 * cos(rTheta),
          y: ry + 0.70 * sin(rTheta),
          theta: rTheta,
        );
      } else if (!_hasMovedAwayFromDock) {
        final dx = rx - _mappingStartRx!;
        final dy = ry - _mappingStartRy!;
        final dist = sqrt(dx * dx + dy * dy);
        if (dist >= 0.25) {
          final depAngle = atan2(dy, dx);
          final dockX = _mappingStartRx!;
          final dockY = _mappingStartRy!;
          _dockPose = (x: dockX, y: dockY, theta: depAngle);
          _standoffPose = (
            x: dockX + 0.70 * cos(depAngle),
            y: dockY + 0.70 * sin(depAngle),
            theta: depAngle,
          );
          _hasMovedAwayFromDock = true;
        }
      }
    }

    final isDesktop = Breakpoints.of(context) == DeviceClass.desktop ||
        (MediaQuery.of(context).orientation == Orientation.landscape &&
            MediaQuery.sizeOf(context).width >= 900);

    return PopScope(
      canPop: _phase != _Phase.mapping,
      child: Scaffold(
        appBar: (isDesktop && _phase == _Phase.mapping)
            ? null
            : AppBar(
                title: const Text('Create Map'),
                automaticallyImplyLeading: false,
              ),
        body: SafeArea(
          top: !(isDesktop && _phase == _Phase.mapping),
          bottom: !(isDesktop && _phase == _Phase.mapping),
          child: switch (_phase) {
            _Phase.confirming => Center(
                child: _error != null
                    ? Padding(
                        padding: const EdgeInsets.all(AppSpacing.lg),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.error_outline_rounded,
                                size: 48, color: AppColors.danger),
                            const SizedBox(height: AppSpacing.md),
                            Text(_error!,
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                    color: AppColors.textSecondary)),
                            const SizedBox(height: AppSpacing.md),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                TextButton(
                                    onPressed: () => Navigator.of(context).pop(),
                                    child: const Text('Back')),
                                const SizedBox(width: AppSpacing.md),
                                ElevatedButton(
                                    onPressed: _startMapping,
                                    child: const Text('Retry')),
                              ],
                            ),
                          ],
                        ),
                      )
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const CircularProgressIndicator(),
                          const SizedBox(height: AppSpacing.lg),
                          Text(
                            _busyMessage ?? 'Initializing SLAM mapping…',
                            style: const TextStyle(
                                color: AppColors.textSecondary,
                                fontSize: 14),
                          ),
                          const SizedBox(height: AppSpacing.lg),
                          TextButton(
                            onPressed: () {
                              if (!mounted) return;
                              Navigator.of(context).pop();
                            },
                            child: const Text('Cancel'),
                          ),
                        ],
                      ),
              ),
            _Phase.mapping => isDesktop
                ? _buildDesktopMappingView(context, ros2, telemetry, colors)
                : _buildMobileMappingView(context, ros2, telemetry, colors),
          },
        ),
      ),
    );
  }

  Widget _buildFleetMappingFallback(AppColorsTheme colors) {
    final fleet = context.watch<FleetProvider>();
    if (!fleet.isFleetMode) {
      return const Center(child: Text('Not connected.'));
    }
    final robot = fleet.robots
        .where((r) => r.id == _selectedFleetRobotId)
        .firstOrNull;
    final robotName = robot?.name ?? 'Fleet Robot';
    final levelName = _selectedFleetLevelName ?? robot?.levelName ?? 'L1';
    final state = (_fleetMappingStatus?['state'] as String?) ?? 'starting';
    final err = _fleetMappingStatus?['error'] as String?;
    final preview = _fleetMappingStatus?['preview'] as Map<String, dynamic>?;
    final poseMap = _fleetMappingStatus?['pose'] as Map<String, dynamic>?;
    final scanMap = _fleetMappingStatus?['scan'] as Map<String, dynamic>?;
    final px = (poseMap?['x'] as num?)?.toDouble() ?? robot?.x ?? 0.0;
    final py = (poseMap?['y'] as num?)?.toDouble() ?? robot?.y ?? 0.0;
    final pyaw = (poseMap?['yaw'] as num?)?.toDouble() ?? robot?.yaw ?? 0.0;

    return Container(
      color: colors.surfaceSunken,
      child: _fleetPreviewPng != null
          ? InteractiveViewer(
              minScale: 0.5,
              maxScale: 10.0,
              child: Center(
                child: AspectRatio(
                  aspectRatio: ((preview?['width'] as num?)?.toDouble() ?? 1.0) /
                      max(1.0, (preview?['height'] as num?)?.toDouble() ?? 1.0),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Image.memory(
                        _fleetPreviewPng!,
                        fit: BoxFit.contain,
                        gaplessPlayback: true,
                        filterQuality: FilterQuality.none,
                      ),
                      if (preview != null)
                        CustomPaint(
                          painter: _FleetMappingOverlayPainter(
                            meta: preview,
                            poseX: px,
                            poseY: py,
                            poseYaw: pyaw,
                            scanXy: (scanMap?['xy'] as List?)
                                    ?.map((e) => (e as num).toDouble())
                                    .toList() ??
                                const [],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            )
          : Center(
              child: Container(
                padding: const EdgeInsets.all(AppSpacing.lg),
                constraints: const BoxConstraints(maxWidth: 420),
                decoration: BoxDecoration(
                  color: colors.surface,
                  borderRadius: BorderRadius.circular(AppSpacing.cardRadius),
                  border: Border.all(color: colors.border),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.08),
                      blurRadius: 16,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (state != 'error')
                      CircularProgressIndicator(strokeWidth: 3, color: colors.accent)
                    else
                      const Icon(Icons.error_outline_rounded, size: 44, color: AppColors.danger),
                    const SizedBox(height: AppSpacing.md),
                    Text(
                      state == 'error'
                          ? 'Mapping Error on $robotName'
                          : 'Waiting for SLAM OccupancyGrid from $robotName…',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      err ?? 'Floor: $levelName  •  SLAM state: $state',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: colors.textSecondary, fontSize: 12),
                    ),
                  ],
                ),
              ),
            ),
    );
  }

  Widget _buildDesktopMappingView(
    BuildContext context,
    Ros2? ros2,
    RobotTelemetryProvider telemetry,
    AppColorsTheme colors,
  ) {
    final fleetPose = _fleetMappingStatus?['pose'] as Map<String, dynamic>?;
    final rx = telemetry.poseX ?? (fleetPose?['x'] as num?)?.toDouble();
    final ry = telemetry.poseY ?? (fleetPose?['y'] as num?)?.toDouble();
    final rTheta = telemetry.poseTheta ?? (fleetPose?['yaw'] as num?)?.toDouble() ?? 0.0;
    final speed = telemetry.linearSpeedMps;

    return Focus(
      focusNode: _keyboardFocusNode,
      autofocus: true,
      onKeyEvent: _handleKeyEvent,
      child: Stack(
        children: [
          // 1. Edge-to-Edge Full Screen Interactive Map Canvas
          Positioned.fill(
            child: Container(
              color: colors.surfaceSunken,
              child: ros2 == null
                  ? _buildFleetMappingFallback(colors)
                  : ValueListenableBuilder<Set<MapLayer>>(
                      valueListenable: MapLayersController.instance,
                      builder: (context, visibleLayers, _) => OccupancyGridView(
                        ros2: ros2,
                        interactive: true,
                        showRobot: true,
                        showLocalizationBadge: false,
                        isMapping: true,
                        slamAnchorYawRad: _mappingAnchorYawRad,
                        initialPose: null,
                        showDock: true,
                        showPath: visibleLayers.contains(MapLayer.path),
                        showGlobalCostmap: visibleLayers.contains(MapLayer.globalCostmap),
                        showLocalCostmap: visibleLayers.contains(MapLayer.localCostmap),
                        showLaserScan: true,
                        laserScanTopic: '/scan_filtered',
                        dockPoseOverride: _dockPose,
                        standoffPoseOverride: _standoffPose,
                      ),
                    ),
            ),
          ),

          // 2. Top Floating Cockpit HUD Header
          Positioned(
            top: AppSpacing.md,
            left: AppSpacing.lg,
            right: AppSpacing.lg,
            child: Container(
              padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.md, vertical: AppSpacing.sm),
              decoration: BoxDecoration(
                color: colors.surface.withValues(alpha: 0.92),
                borderRadius: BorderRadius.circular(AppSpacing.cardRadius),
                border: Border.all(color: colors.border.withValues(alpha: 0.7)),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.2),
                    blurRadius: 16,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Row(
                children: [
                  // Live SLAM Status Badge
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.sm, vertical: 4),
                    decoration: BoxDecoration(
                      color: AppColors.success.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(12),
                      border:
                          Border.all(color: AppColors.success.withValues(alpha: 0.4)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: AppColors.success,
                          ),
                        ),
                        const SizedBox(width: AppSpacing.xs),
                        const Text(
                          'SLAM MAPPING',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: AppColors.success,
                            letterSpacing: 0.6,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: AppSpacing.md),

                  // Telemetry Pose HUD Chip
                  HudChip(
                    text: rx != null && ry != null
                        ? 'X: ${rx.toStringAsFixed(2)}m   Y: ${ry.toStringAsFixed(2)}m   θ: ${(rTheta * 180 / pi).toStringAsFixed(1)}°'
                        : 'X: 0.00m   Y: 0.00m   θ: 0.0°',
                  ),
                  const SizedBox(width: AppSpacing.sm),

                  // Speed HUD Chip
                  HudChip(
                    text: speed != null
                        ? '${speed.abs().toStringAsFixed(2)} m/s'
                        : '0.00 m/s',
                  ),
                  const SizedBox(width: AppSpacing.sm),

                  // Map Layers Button
                  IconButton(
                    icon: const Icon(Icons.layers_outlined),
                    tooltip: 'Map Layers',
                    onPressed: _openLayersPanel,
                  ),

                  const Spacer(),

                  // Action Buttons
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _cancel,
                    icon: const Icon(Icons.close_rounded, size: 18),
                    label: const Text('Cancel Mapping'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: colors.textSecondary,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.md),
                  FilledButton.icon(
                    onPressed: _busy ? null : _finish,
                    icon: const Icon(Icons.check_circle_outline_rounded, size: 18),
                    label: const Text('Finish & Save Map'),
                    style: FilledButton.styleFrom(
                      backgroundColor: colors.primary,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.md, vertical: 12),
                    ),
                  ),
                ],
              ),
            ),
          ),

          // 3. Floating Bottom-Right Cockpit Drive Card
          Positioned(
            bottom: AppSpacing.lg,
            right: AppSpacing.lg,
            child: _buildDriveCockpitCard(colors),
          ),

          // 4. Floating Bottom-Left Guidance Hint
          Positioned(
            bottom: AppSpacing.lg,
            left: AppSpacing.lg,
            child: const HudChip(
              text: 'Drive robot slowly around walls and obstacles to expand the map',
            ),
          ),

          // 5. Busy Overlay
          if (_busyMessage != null) _buildBusyOverlay(colors),
        ],
      ),
    );
  }

  Widget _buildDriveCockpitCard(AppColorsTheme colors) {
    if (_cockpitCollapsed) {
      return InkWell(
        onTap: () => setState(() => _cockpitCollapsed = false),
        borderRadius: BorderRadius.circular(20),
        child: Container(
          padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md, vertical: AppSpacing.sm),
          decoration: BoxDecoration(
            color: colors.surface.withValues(alpha: 0.92),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: colors.border.withValues(alpha: 0.8)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.25),
                blurRadius: 12,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.sports_esports_rounded, size: 18, color: colors.primary),
              const SizedBox(width: AppSpacing.xs),
              const Text('Drive Controls',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
              const SizedBox(width: AppSpacing.xs),
              Icon(Icons.expand_less_rounded,
                  size: 18, color: colors.textSecondary),
            ],
          ),
        ),
      );
    }

    return Container(
      width: 320,
      decoration: BoxDecoration(
        color: colors.surface.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(AppSpacing.cardRadius),
        border: Border.all(color: colors.border.withValues(alpha: 0.8)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.25),
            blurRadius: 16,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Icon(Icons.sports_esports_rounded,
                      size: 18, color: colors.primary),
                  const SizedBox(width: AppSpacing.xs),
                  const Text(
                    'Drive Cockpit',
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                  ),
                ],
              ),
              IconButton(
                icon: const Icon(Icons.expand_more_rounded, size: 20),
                tooltip: 'Minimize Controls',
                visualDensity: VisualDensity.compact,
                onPressed: () => setState(() => _cockpitCollapsed = true),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          DrivePad(
            onVelocity: _onVelocity,
            onStop: _stopMotion,
            maxLinear: _selectedSpeed,
            maxAngular: 0.45,
            rotateAngular: 0.35,
          ),
          const SizedBox(height: AppSpacing.xs),
          Container(
            padding:
                const EdgeInsets.symmetric(horizontal: AppSpacing.sm, vertical: 4),
            decoration: BoxDecoration(
              color: colors.surfaceSunken.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.keyboard_rounded,
                    size: 14, color: colors.textSecondary),
                const SizedBox(width: AppSpacing.xs),
                Text(
                  'WASD / Arrows to drive • Space to stop',
                  style: TextStyle(fontSize: 10, color: colors.textSecondary),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text('Speed: ',
                  style: TextStyle(fontSize: 11, color: colors.textSecondary)),
              const SizedBox(width: 4),
              _speedChip('Slow', 0.12, colors),
              const SizedBox(width: 4),
              _speedChip('Norm', 0.20, colors),
              const SizedBox(width: 4),
              _speedChip('Brisk', 0.25, colors),
            ],
          ),
          if (_error != null) ...[
            const SizedBox(height: AppSpacing.xs),
            Text(_error!,
                style: const TextStyle(color: AppColors.danger, fontSize: 12)),
          ],
        ],
      ),
    );
  }

  Widget _speedChip(String label, double speed, AppColorsTheme colors) {
    final isSelected = (_selectedSpeed - speed).abs() < 0.01;
    return InkWell(
      onTap: () => setState(() => _selectedSpeed = speed),
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: isSelected
              ? colors.primary.withValues(alpha: 0.2)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isSelected
                ? colors.primary
                : colors.border.withValues(alpha: 0.5),
          ),
        ),
        child: Text(
          '$label ${speed.toStringAsFixed(2)}',
          style: TextStyle(
            fontSize: 10,
            fontWeight: isSelected ? FontWeight.w700 : FontWeight.normal,
            color: isSelected ? colors.primary : colors.textSecondary,
          ),
        ),
      ),
    );
  }

  Widget _buildMobileMappingView(
    BuildContext context,
    Ros2? ros2,
    RobotTelemetryProvider telemetry,
    AppColorsTheme colors,
  ) {
    return Stack(
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Container(
                color: colors.surfaceSunken,
                child: ros2 == null
                    ? _buildFleetMappingFallback(colors)
                    : Stack(
                        children: [
                          Positioned.fill(
                            child: ValueListenableBuilder<Set<MapLayer>>(
                              valueListenable: MapLayersController.instance,
                              builder: (context, visibleLayers, _) =>
                                  OccupancyGridView(
                                ros2: ros2,
                                interactive: true,
                                showRobot: true,
                                showLocalizationBadge: false,
                                isMapping: true,
                                initialPose: null,
                                showDock: true,
                                showPath: visibleLayers.contains(MapLayer.path),
                                showGlobalCostmap: visibleLayers
                                    .contains(MapLayer.globalCostmap),
                                showLocalCostmap: visibleLayers
                                    .contains(MapLayer.localCostmap),
                                showLaserScan: true,
                                laserScanTopic: '/scan_filtered',
                                dockPoseOverride: _dockPose,
                                standoffPoseOverride: _standoffPose,
                              ),
                            ),
                          ),
                          Positioned(
                            left: AppSpacing.sm,
                            top: AppSpacing.sm,
                            child: HudChip(
                              text: telemetry.poseX != null &&
                                      telemetry.poseY != null
                                  ? 'x: ${telemetry.poseX!.toStringAsFixed(2)}  '
                                      'y: ${telemetry.poseY!.toStringAsFixed(2)}  '
                                      'θ: ${(telemetry.poseTheta ?? 0).toStringAsFixed(2)} rad'
                                  : 'x: 0.00  y: 0.00  θ: 0.00 rad',
                            ),
                          ),
                          Positioned(
                            left: AppSpacing.sm,
                            bottom: AppSpacing.sm,
                            child: HudChip(
                              text: telemetry.linearSpeedMps != null
                                  ? '${telemetry.linearSpeedMps!.abs().toStringAsFixed(2)} m/s'
                                  : '— m/s',
                            ),
                          ),
                          Positioned(
                            right: AppSpacing.sm,
                            top: AppSpacing.sm,
                            child: IconButton.filledTonal(
                              icon: const Icon(Icons.layers_outlined, size: 20),
                              tooltip: 'Layers',
                              onPressed: _openLayersPanel,
                            ),
                          ),
                        ],
                      ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.md, vertical: AppSpacing.sm),
              child: Column(
                children: [
                  DrivePad(
                    onVelocity: _onVelocity,
                    onStop: _stopMotion,
                    maxLinear: _selectedSpeed,
                    maxAngular: 0.45,
                    rotateAngular: 0.35,
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: AppSpacing.xs),
                    Text(_error!,
                        style: const TextStyle(color: AppColors.danger)),
                  ],
                  const SizedBox(height: AppSpacing.sm),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: _busy ? null : _cancel,
                          child: const Text('Cancel Mapping'),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: ElevatedButton(
                          onPressed: _busy ? null : _finish,
                          child: const Text('Finish & Save'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        if (_busyMessage != null) _buildBusyOverlay(colors),
      ],
    );
  }

  Widget _buildBusyOverlay(AppColorsTheme colors) {
    return Container(
      color: colors.surface.withValues(alpha: 0.85),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: AppSpacing.md),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
              child: Text(
                _busyMessage!,
                textAlign: TextAlign.center,
                style: TextStyle(color: colors.textSecondary),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _Phase { confirming, mapping }

class _SaveMapResult {
  final String name;
  final String? levelId;
  final bool publishToFleet;
  _SaveMapResult({required this.name, this.levelId, this.publishToFleet = false});
}

class _NameMapDialog extends StatefulWidget {
  const _NameMapDialog({this.initialLevelId, this.initialMapName});

  final String? initialLevelId;
  final String? initialMapName;

  @override
  State<_NameMapDialog> createState() => _NameMapDialogState();
}

class _NameMapDialogState extends State<_NameMapDialog> {
  final _controller = TextEditingController();
  bool _publishToFleet = true;
  String? _selectedLevelId;

  @override
  void initState() {
    super.initState();
    _selectedLevelId = widget.initialLevelId;
    if (widget.initialMapName != null && widget.initialMapName!.isNotEmpty) {
      _controller.text = widget.initialMapName!;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final fleet = context.watch<FleetProvider>();
    if (fleet.isFleetMode && _selectedLevelId == null && fleet.levels.isNotEmpty) {
      _selectedLevelId = fleet.levels.first.id;
    }

    return AlertDialog(
      title: const Text('Save Map & Floor'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _controller,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Map Name',
                hintText: 'e.g. L1_floorplan or Ground Floor',
              ),
            ),
            if (fleet.isFleetMode) ...[
              const SizedBox(height: 16),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Publish to NavPro Mini Fleet Server', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                subtitle: const Text('Makes this map instantly available to all fleet robots', style: TextStyle(fontSize: 11)),
                value: _publishToFleet,
                onChanged: (val) => setState(() => _publishToFleet = val),
              ),
              if (_publishToFleet && fleet.levels.isNotEmpty) ...[
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  initialValue: _selectedLevelId,
                  decoration: const InputDecoration(labelText: 'Assign to Level / Floor'),
                  items: fleet.levels.map((l) {
                    return DropdownMenuItem<String>(
                      value: l.id,
                      child: Text(l.name),
                    );
                  }).toList(),
                  onChanged: (v) => setState(() => _selectedLevelId = v),
                ),
              ],
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () {
            final name = _controller.text.trim();
            if (name.isEmpty) return;
            Navigator.pop(
              context,
              _SaveMapResult(
                name: name,
                levelId: _selectedLevelId,
                publishToFleet: _publishToFleet,
              ),
            );
          },
          child: const Text('Save'),
        ),
      ],
    );
  }
}

class _DockInstructionDialog extends StatelessWidget {
  const _DockInstructionDialog({
    required this.previousMap,
    required this.isDesktop,
  });

  final String? previousMap;
  final bool isDesktop;

  Widget _buildTip(IconData icon, String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: AppColors.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 12.5,
                color: AppColors.textSecondary,
                height: 1.3,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    return Dialog(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: colors.border),
      ),
      backgroundColor: colors.surface,
      surfaceTintColor: Colors.transparent,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: isDesktop ? 900 : 480,
          maxHeight: MediaQuery.of(context).size.height * 0.90,
        ),
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: colors.primary.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(Icons.charging_station_rounded,
                        color: colors.primary, size: 22),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Place Robot at Dock',
                          style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.bold,
                                color: colors.textPrimary,
                              ),
                        ),
                        Text(
                          'Position robot before creating map',
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                color: colors.textSecondary,
                              ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.md),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: Container(
                          decoration: BoxDecoration(
                            color: colors.surfaceElevated,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: colors.border),
                          ),
                          child: Image.asset(
                            isDesktop
                                ? 'assets/desktopDock.png'
                                : 'assets/mobilDockInstruction.png',
                            fit: BoxFit.contain,
                            filterQuality: FilterQuality.high,
                          ),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.md),
                      Container(
                        padding: const EdgeInsets.all(AppSpacing.sm),
                        decoration: BoxDecoration(
                          color: colors.surfaceElevated,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: colors.border),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'CHECKLIST BEFORE STARTING:',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                                letterSpacing: 0.8,
                                color: colors.textSecondary,
                              ),
                            ),
                            const SizedBox(height: 6),
                            _buildTip(Icons.check_circle_outline_rounded,
                                'Charging dock placed flat against a rigid wall.'),
                            _buildTip(Icons.check_circle_outline_rounded,
                                'Robot positioned on/near dock facing outward into the room.'),
                            _buildTip(Icons.check_circle_outline_rounded,
                                'Leave ≥ 0.5m clearance on sides and 1.0m in front.'),
                          ],
                        ),
                      ),
                      if (previousMap != null) ...[
                        const SizedBox(height: AppSpacing.xs),
                        Text(
                          'Starting SLAM pauses navigation on "$previousMap". You can cancel later to restore it.',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: colors.textTertiary,
                            fontStyle: FontStyle.italic,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  OutlinedButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  FilledButton.icon(
                    onPressed: () => Navigator.pop(context, true),
                    icon: const Icon(Icons.play_arrow_rounded, size: 18),
                    label: const Text('Start Mapping'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FleetMappingOverlayPainter extends CustomPainter {
  const _FleetMappingOverlayPainter({
    required this.meta,
    required this.poseX,
    required this.poseY,
    required this.poseYaw,
    required this.scanXy,
  });

  final Map<String, dynamic> meta;
  final double poseX;
  final double poseY;
  final double poseYaw;
  final List<double> scanXy;

  @override
  void paint(Canvas canvas, Size size) {
    final res = (meta['resolution'] as num?)?.toDouble() ?? 0.05;
    final srcW = (meta['width'] as num?)?.toDouble() ?? 1.0;
    final srcH = (meta['height'] as num?)?.toDouble() ?? 1.0;
    double ox = (meta['originX'] as num?)?.toDouble() ?? 0.0;
    double oy = (meta['originY'] as num?)?.toDouble() ?? 0.0;
    final origin = meta['origin'];
    if (meta['originX'] == null && origin is Map) {
      ox = (origin['x'] as num?)?.toDouble() ?? 0.0;
      oy = (origin['y'] as num?)?.toDouble() ?? 0.0;
    } else if (meta['originX'] == null && origin is List && origin.length >= 2) {
      ox = (origin[0] as num).toDouble();
      oy = (origin[1] as num).toDouble();
    }
    if (res <= 0 || srcW <= 0 || srcH <= 0) return;

    Offset toCanvas(double wx, double wy) {
      final gx = (wx - ox) / res;
      final gy = (wy - oy) / res;
      // Y flipped for PNG (row 0 = top)
      return Offset(
        (gx / srcW) * size.width,
        ((srcH - gy) / srcH) * size.height,
      );
    }

    // LiDAR scan points
    if (scanXy.length >= 2) {
      final scanPaint = Paint()
        ..color = Colors.redAccent
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round;
      for (int i = 0; i + 1 < scanXy.length; i += 2) {
        final p = toCanvas(scanXy[i], scanXy[i + 1]);
        canvas.drawCircle(p, 1.8, scanPaint);
      }
    }

    // Robot marker matching OccupancyGridView._drawRobotMarker (dev branch style)
    final rp = toCanvas(poseX, poseY);
    const color = Color(0xFF2563EB);
    const r = 8.0;
    const coneR = 22.0;
    const coneHalfAngle = 0.52;
    const segments = 16;

    // 1. Soft wide orientation headlight cone
    final conePath = Path()..moveTo(rp.dx, rp.dy);
    for (var i = 0; i <= segments; i++) {
      final t = -coneHalfAngle + (2 * coneHalfAngle) * (i / segments);
      final angle = poseYaw + t;
      conePath.lineTo(rp.dx + coneR * cos(angle), rp.dy - coneR * sin(angle));
    }
    conePath.close();
    canvas.drawPath(conePath, Paint()..color = color.withValues(alpha: 0.25));

    // 2. Chassis outer shadow ring
    canvas.drawCircle(
      rp,
      r + 2.5,
      Paint()..color = Colors.black.withValues(alpha: 0.35),
    );

    // 3. Robot chassis body disc + white border
    canvas.drawCircle(rp, r, Paint()..color = color);
    canvas.drawCircle(
      rp,
      r,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0,
    );

    // 4. Prominent forward-pointing arrow chevron
    const arrowTipDist = r + 8.0;
    const arrowBaseDist = r * 0.15;
    const arrowWingDist = r * 0.95;
    const arrowWingAngle = 0.70;
    final tip = rp + Offset(arrowTipDist * cos(poseYaw), -arrowTipDist * sin(poseYaw));
    final leftWing = rp +
        Offset(arrowWingDist * cos(poseYaw + arrowWingAngle),
            -arrowWingDist * sin(poseYaw + arrowWingAngle));
    final rightWing = rp +
        Offset(arrowWingDist * cos(poseYaw - arrowWingAngle),
            -arrowWingDist * sin(poseYaw - arrowWingAngle));
    final base = rp + Offset(arrowBaseDist * cos(poseYaw), -arrowBaseDist * sin(poseYaw));
    final arrowPath = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(leftWing.dx, leftWing.dy)
      ..lineTo(base.dx, base.dy)
      ..lineTo(rightWing.dx, rightWing.dy)
      ..close();
    canvas.drawPath(
      arrowPath,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.5)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0,
    );
    canvas.drawPath(arrowPath, Paint()..color = Colors.white);
  }

  @override
  bool shouldRepaint(covariant _FleetMappingOverlayPainter old) =>
      old.poseX != poseX ||
      old.poseY != poseY ||
      old.poseYaw != poseYaw ||
      old.scanXy != scanXy ||
      old.meta != meta;
}

