import "package:flutter/services.dart";
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../providers/connection_provider.dart';
import '../../../providers/fleet_provider.dart';
import '../../../services/locations_controller.dart';
import '../../../services/sdk_api_service.dart';
import '../../../theme/app_theme.dart';
import 'mission_graph_canvas.dart';
import 'mission_graph_models.dart';
import 'mission_node_inspector.dart';
import 'ui_interaction_dialog.dart';
import 'ai_mission_assistant_widget.dart';
import '../../../services/ai_mission_agent_service.dart';

/// Validation outcome containing blocking errors and ignorable warnings.
class GraphValidationOutcome {
  const GraphValidationOutcome({
    this.errors = const [],
    this.warnings = const [],
  });

  final List<String> errors;
  final List<String> warnings;

  bool get hasErrors => errors.isNotEmpty;
  bool get hasWarnings => warnings.isNotEmpty;
  bool get isValid => !hasErrors && !hasWarnings;
}

/// Full-featured Visual Node-Based Mission Editor & Execution Shell.
class MissionGraphEditorScreen extends StatefulWidget {
  const MissionGraphEditorScreen({
    super.key,
    this.existingMission,
  });

  final Map<String, dynamic>? existingMission;

  @override
  State<MissionGraphEditorScreen> createState() => _MissionGraphEditorScreenState();
}

class _MissionGraphEditorScreenState extends State<MissionGraphEditorScreen> {
  late MissionGraph _graph;
  late final TextEditingController _nameController;
  late final FocusNode _nameFocusNode;
  bool _isEditingName = false;

  GraphNode? _selectedNode;
  GraphEdge? _selectedEdge;
  String? _activeNodeId;
  String? _missionState; // idle, running, waiting_for_user, paused, completed, failed
  int? _stepIndex;
  int? _stepTotal;
  int? _loopIndex;
  int? _loopTotal;
  String? _activeNodeLabel;
  String? _missionMessage;
  String? _currentMap;
  List<String> _availableMaps = [];
  List<Map<String, dynamic>> _availableMissions = [];
  bool _saving = false;
  bool _running = false;
  bool _isModalShowing = false;
  Map<String, dynamic>? _activeRobotInteraction;
  bool _submittingChoice = false;

  Timer? _statusPoller;

  int _leftTabIndex = 0; // 0 = Node Library, 1 = Variables
  String _nodeSearchQuery = '';
  String _variableSearchQuery = '';
  late final TextEditingController _nodeSearchController;
  late final TextEditingController _variableSearchController;

  final TransformationController _canvasTransformController = TransformationController();
  final GlobalKey _canvasContainerKey = GlobalKey();
  int _canvasRevision = 0;

  SdkApiService? get _api {
    final ip = context.read<ConnectionProvider>().robot?.ip;
    return ip == null ? null : SdkApiService(ip);
  }

  AppColorsTheme get colors => AppColors.of(context);

  void _setLandscapeOrientation() {
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  void _restoreAllOrientations() {
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  @override
  void initState() {
    super.initState();
    _setLandscapeOrientation();
    _initGraph();
    _nameController = TextEditingController(text: _graph.name);
    _nameFocusNode = FocusNode();
    _nodeSearchController = TextEditingController();
    _variableSearchController = TextEditingController();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadInitialData();
      _startExecutionPolling();
    });
  }

  void _initGraph() {
    if (widget.existingMission != null) {
      _graph = MissionGraph.fromJson(widget.existingMission!);
    } else {
      // Default initial graph with entrypoint and a waypoint node
      final startId = 'start_1';
      final wpId = 'nav_1';
      _graph = MissionGraph(
        id: 'graph_${DateTime.now().millisecondsSinceEpoch}',
        name: 'New Node Mission',
        entrypoint: startId,
        nodes: [
          GraphNode(
            id: startId,
            type: 'start',
            label: 'Mission Start',
            position: const Offset(100, 200),
          ),
          GraphNode(
            id: wpId,
            type: 'navigate_waypoint',
            label: 'Go to Waypoint',
            position: const Offset(360, 200),
            params: {'waypoint': '', 'tolerance_m': 0.25},
          ),
        ],
        edges: [
          GraphEdge(id: 'e1', fromNode: startId, fromPort: 'next', toNode: wpId, toPort: 'in'),
        ],
      );
    }
  }

  @override
  void dispose() {
    _restoreAllOrientations();
    _statusPoller?.cancel();
    _nameController.dispose();
    _nameFocusNode.dispose();
    _nodeSearchController.dispose();
    _variableSearchController.dispose();
    _canvasTransformController.dispose();
    super.dispose();
  }

  Future<void> _loadInitialData() async {
    final api = _api;
    if (api == null) return;

    try {
      final maps = await api.listMaps();
      final active = await api.getCurrentMap();
      final wps = await api.listWaypoints();
      final missions = await api.listMissions();
      LocationsController.instance.value = wps;

      if (mounted) {
        setState(() {
          _availableMaps = maps;
          _currentMap = active;
          _availableMissions = missions;
          _graph.map ??= active;
        });
      }
    } catch (_) {}
  }

  List<String> _getAvailableWaypointNames() {
    final list = LocationsController.instance.value;
    if (list != null && list.isNotEmpty) {
      return list
          .map((e) => (e['name'] ?? '').toString())
          .where((s) => s.isNotEmpty)
          .toList();
    }
    return const [];
  }

  void _startExecutionPolling({bool fast = false}) {
    _statusPoller?.cancel();
    final interval = fast
        ? const Duration(milliseconds: 600)
        : const Duration(seconds: 4);
    _statusPoller = Timer.periodic(interval, (t) async {
      final api = _api;
      if (api == null || !mounted) return;

      try {
        final status = await api.missionStatus();
        final state = status['state']?.toString() ?? 'idle';
        final isMissionActive = (state == 'running' || state == 'waiting_for_user' || state == 'paused');
        final activeNode = isMissionActive ? status['active_node_id']?.toString() : null;

        if (mounted) {
          final wasRunning = _running;
          setState(() {
            _missionState = state;
            _activeNodeId = activeNode;
            _running = isMissionActive;
            _stepIndex = (status['step_index'] as num?)?.toInt();
            _stepTotal = (status['step_total'] as num?)?.toInt() ??
                (status['step_count'] as num?)?.toInt();
            _loopIndex = (status['loop_index'] as num?)?.toInt();
            _loopTotal = (status['loop_total'] as num?)?.toInt();
            _activeNodeLabel = status['active_node_label']?.toString();
            _missionMessage = status['message']?.toString();
          });

          // Adapt polling speed dynamically: fast while running, relaxed while idle
          if (isMissionActive && !wasRunning) {
            _startExecutionPolling(fast: true);
            return;
          } else if (!isMissionActive && wasRunning) {
            _startExecutionPolling(fast: false);
            return;
          }
        }

        // Check if there's an active UI interaction prompt
        if (state == 'waiting_for_user') {
          final inter = await api.fetchActiveUiInteraction();
          if (inter != null && mounted) {
            final p = inter['params'] as Map<String, dynamic>?;
            final subtype = (inter['subtype'] ?? p?['subtype'] ?? '').toString().toLowerCase();
            final target = (inter['target'] ?? p?['target'] ?? 'robot_screen').toString().toLowerCase();

            // Browser node MUST ONLY run on the robot side UI!
            // In Mission Planner, we keep showing live mission progress on the graph canvas.
            if (subtype == 'browser' || target == 'robot_screen') {
              if (_activeRobotInteraction?['interaction_id'] != inter['interaction_id']) {
                setState(() => _activeRobotInteraction = inter);
              }
            } else if (!_isModalShowing) {
              setState(() => _activeRobotInteraction = null);
              _isModalShowing = true;
              await UiInteractionDialog.show(
                context,
                api: api,
                interaction: inter,
              );
              _isModalShowing = false;
            }
          }
        } else {
          if (_activeRobotInteraction != null && mounted) {
            setState(() => _activeRobotInteraction = null);
          }
        }

        if (state == 'completed' || state == 'failed' || state == 'cancelled') {
          _statusPoller?.cancel();
        }
      } catch (_) {}
    });
  }

  Future<void> _saveMission() async {
    final api = _api;
    final fleet = context.read<FleetProvider>();

    if (api == null && (!fleet.isFleetMode || fleet.api == null)) return;

    setState(() => _saving = true);
    _graph.name = _nameController.text.trim().isEmpty ? 'Untitled Graph' : _nameController.text.trim();

    try {
      // 1. If fleet server is connected, save as Fleet Workflow
      if (fleet.isFleetMode && fleet.api != null) {
        await fleet.api!.saveWorkflow(_graph.toJson());
      }

      // 2. Also save to connected robot if available (best-effort in fleet mode)
      if (api != null) {
        try {
          await api.putGraphMission(_graph.toJson());
        } catch (_) {
          if (!fleet.isFleetMode || fleet.api == null) rethrow;
        }
      }

      // Auto-sync start node trigger/schedule to robot schedule store
      final startNode = _graph.nodes.cast<GraphNode?>().firstWhere(
        (n) => n?.type == 'start',
        orElse: () => null,
      );
      if (startNode != null) {
        final trigger = startNode.params['trigger'] as String? ?? 'manual';
        final enabled = startNode.params['enabled'] as bool? ?? true;
        final schedId = 'sched_${_graph.id}';

        if (trigger != 'manual' && enabled) {
          final isInterval = trigger == 'interval';
          final schedType = isInterval ? 'interval' : (startNode.params['schedule_type'] as String? ?? 'daily');
          final intervalMins = (startNode.params['interval_minutes'] as num?)?.toInt() ?? 30;
          final hour = isInterval ? 0 : ((startNode.params['schedule_hour'] as num?)?.toInt() ?? 9);
          final minute = isInterval ? intervalMins : ((startNode.params['schedule_minute'] as num?)?.toInt() ?? 0);
          final weekdays = ((startNode.params['weekdays'] as List?)?.cast<int>() ?? const []).toList();
          final date = startNode.params['schedule_date'] as String?;

          try {
            await api?.putSchedule(
              schedId,
              missionId: _graph.id,
              name: '${_graph.name} (${isInterval ? "Every ${intervalMins}m" : schedType})',
              hour: hour,
              minute: minute,
              repeat: schedType,
              intervalMinutes: isInterval ? intervalMins : null,
              date: schedType == 'once' ? date : null,
              weekdays: schedType == 'weekly' ? weekdays : const [],
              enabled: true,
            );
          } catch (schedErr) {
            debugPrint('Note: schedule sync result: $schedErr');
          }
        } else {
          // If trigger is manual or disabled, remove any existing schedule record
          try {
            await api?.deleteSchedule(schedId);
          } catch (_) {}
        }
      }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Node mission graph saved successfully!'),
            backgroundColor: Color(0xFF00C853),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Save failed: $e'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _runMission() async {
    final api = _api;
    if (api == null) return;

    // Validate graph first
    final validation = _validateGraph();
    if (validation.hasErrors) {
      await _showValidationDialog(
        errors: validation.errors,
        warnings: validation.warnings,
        canProceed: false,
      );
      return;
    }

    if (validation.hasWarnings) {
      final proceed = await _showValidationDialog(
        errors: const [],
        warnings: validation.warnings,
        canProceed: true,
      );
      if (proceed != true) return;
    }

    // Save first then execute
    await _saveMission();

    try {
      await api.startMission(_graph.id);
      setState(() {
        _running = true;
        _missionState = 'running';
      });
      _startExecutionPolling(fast: true);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to execute mission: $e'), backgroundColor: Colors.redAccent),
        );
      }
    }
  }

  Future<void> _cancelMission() async {
    final api = _api;
    if (api == null) return;
    try {
      await api.cancelMission(_graph.id);
      setState(() {
        _running = false;
        _missionState = 'cancelled';
        _activeNodeId = null;
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to cancel mission: $e')),
        );
      }
    }
  }

  Future<void> _deleteMission() async {
    final api = _api;
    if (api == null) return;
    if (_running) {
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: colors.surface,
          icon: Icon(Icons.warning_amber_rounded, color: colors.warning, size: 36),
          title: Text('Mission is Running', style: TextStyle(color: colors.textPrimary)),
          content: Text('Cannot delete this mission while it is actively executing. Please abort or cancel first.', style: TextStyle(color: colors.textSecondary)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('OK', style: TextStyle(color: colors.textPrimary)),
            ),
          ],
        ),
      );
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.surface,
        icon: Icon(Icons.delete_outline_rounded, color: colors.danger, size: 36),
        title: Text('Delete Mission?', style: TextStyle(color: colors.textPrimary)),
        content: Text(
          'Are you sure you want to permanently delete "${_graph.name}"?\n\nThis will remove the entire visual node graph and all configured nodes.',
          style: TextStyle(color: colors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('Cancel', style: TextStyle(color: colors.textSecondary)),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: colors.danger),
            icon: const Icon(Icons.delete_forever_rounded, size: 18),
            label: const Text('Delete Mission'),
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    try {
      await api.deleteMission(_graph.id);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Mission "${_graph.name}" deleted')),
        );
        _restoreAllOrientations();
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to delete mission: $e'), backgroundColor: colors.danger),
        );
      }
    }
  }

  GraphValidationOutcome _validateGraph() {
    final errors = <String>[];
    final warnings = <String>[];

    if (_graph.nodes.isEmpty) {
      errors.add('The graph contains no nodes.');
      return GraphValidationOutcome(errors: errors, warnings: warnings);
    }

    // Check entrypoint
    if (_graph.entrypoint == null || !_graph.nodes.any((n) => n.id == _graph.entrypoint)) {
      errors.add('No valid entrypoint node specified.');
    }

    // Check for duplicate node IDs
    final ids = <String>{};
    for (final n in _graph.nodes) {
      if (ids.contains(n.id)) {
        errors.add('Duplicate node ID found: "${n.id}".');
      }
      ids.add(n.id);
    }

    // Check for edge endpoint validity
    for (final e in _graph.edges) {
      if (!ids.contains(e.fromNode)) {
        errors.add('Edge connects from non-existent node: "${e.fromNode}".');
      }
      if (!ids.contains(e.toNode)) {
        errors.add('Edge connects to non-existent node: "${e.toNode}".');
      }
    }

    // Safety validation: Prevent simultaneous conflicting drive/motion actions ONLY in parallel branches
    const motionTypes = {'navigate_waypoint', 'navigate_coordinates', 'patrol_loop', 'dock', 'undock', 'jog_motion'};
    for (final node in _graph.nodes) {
      // NOTE: UI forms (ui_interaction), choices (ui_choice), conditions (condition), etc.
      // execute mutually exclusive branches (user taps ONE button/choice).
      // Motion conflict can ONLY occur if the step is an actual parallel fork!
      final isParallelFork = node.type == 'parallel' || node.type == 'parallel_fork';
      if (!isParallelFork) {
        continue;
      }

      final outgoing = _graph.edges.where((e) => e.fromNode == node.id).toList();
      if (outgoing.length > 1) {
        // Deduplicate target node IDs (in case multiple edges point to the same destination)
        final targetNodeIds = outgoing.map((e) => e.toNode).toSet();
        final targetNodes = targetNodeIds
            .map((id) => _graph.nodes.firstWhere((n) => n.id == id, orElse: () => node))
            .where((n) => n.id != node.id)
            .toList();
        final motionTargets = targetNodes.where((n) => motionTypes.contains(n.type)).toList();
        if (motionTargets.length > 1) {
          final names = motionTargets.map((n) => n.label.isNotEmpty ? n.label : n.id).join(', ');
          final nodeName = node.label.isNotEmpty ? node.label : node.id;
          warnings.add('Parallel Conflict Warning: Step "$nodeName" branches into multiple driving actions ($names) simultaneously. Robot can only drive in one direction at a time.');
        }
      }
    }

    return GraphValidationOutcome(errors: errors, warnings: warnings);
  }

  Future<bool?> _showValidationDialog({
    required List<String> errors,
    required List<String> warnings,
    bool canProceed = false,
  }) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(
            color: errors.isNotEmpty ? colors.danger : colors.warning,
            width: 1.5,
          ),
        ),
        title: Row(
          children: [
            Icon(
              errors.isNotEmpty ? Icons.error_outline : Icons.warning_amber_rounded,
              color: errors.isNotEmpty ? colors.danger : colors.warning,
              size: 24,
            ),
            const SizedBox(width: 10),
            Text(
              errors.isNotEmpty ? 'Validation Errors' : 'Validation Warnings',
              style: TextStyle(color: colors.textPrimary, fontSize: 16, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (errors.isNotEmpty) ...[
                Text(
                  'The following critical issues must be resolved before running:',
                  style: TextStyle(color: colors.danger, fontSize: 12.5, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                for (final err in errors)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('• ', style: TextStyle(color: colors.danger, fontWeight: FontWeight.bold)),
                        Expanded(
                          child: Text(err, style: TextStyle(color: colors.textPrimary, fontSize: 12.5)),
                        ),
                      ],
                    ),
                  ),
                if (warnings.isNotEmpty) const SizedBox(height: 12),
              ],
              if (warnings.isNotEmpty) ...[
                Text(
                  errors.isEmpty
                      ? 'The mission planner detected potential warnings. You can safely ignore these warnings if this behavior is intentional (e.g. mutually exclusive buttons or choices):'
                      : 'Additional warnings:',
                  style: TextStyle(
                    color: errors.isEmpty ? colors.warning : colors.textSecondary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 8),
                for (final warn in warnings)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('• ', style: TextStyle(color: colors.warning, fontWeight: FontWeight.bold)),
                        Expanded(
                          child: Text(warn, style: TextStyle(color: colors.textPrimary, fontSize: 12.5)),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(
              canProceed ? 'Cancel' : 'OK',
              style: TextStyle(color: colors.textSecondary),
            ),
          ),
          if (canProceed && errors.isEmpty)
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: colors.warning,
                foregroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              ),
              icon: const Icon(Icons.play_arrow_rounded, size: 18),
              label: const Text('Proceed Anyway / Ignore Warning', style: TextStyle(fontWeight: FontWeight.bold)),
              onPressed: () => Navigator.of(ctx).pop(true),
            ),
        ],
      ),
    );
  }

  void _addNodeFromCatalog(String type, {Offset? position}) {
    final timestamp = DateTime.now().millisecondsSinceEpoch.remainder(10000);
    final isAbort = type == 'abort' || type == 'abort_and_end';
    final nodeType = isAbort ? 'end' : type;
    final newId = '${isAbort ? 'abort' : type}_$timestamp';
    Offset pos;

    if (position != null) {
      pos = position;
    } else {
      final containerBox = _canvasContainerKey.currentContext?.findRenderObject() as RenderBox?;
      if (containerBox != null && containerBox.hasSize) {
        final vpCenter = Offset(containerBox.size.width / 2.0, containerBox.size.height / 2.0);
        final sceneCenter = _canvasTransformController.toScene(vpCenter);
        final jitter = (_graph.nodes.length % 5) * 16.0;
        pos = Offset(sceneCenter.dx - 110 + jitter, sceneCenter.dy - 35 + jitter);
      } else if (_graph.nodes.isNotEmpty) {
        final last = _graph.nodes.last;
        pos = Offset(last.position.dx + 40, last.position.dy + 40);
      } else {
        pos = const Offset(280, 200);
      }
    }

    Map<String, dynamic> defaultParams = {};
    String defaultLabel = type;

    switch (type) {
      case 'start':
        defaultLabel = 'Start Mission';
        defaultParams = {
          'trigger': 'manual',
          'enabled': true,
          'interval_minutes': 30,
          'schedule_type': 'daily',
          'schedule_hour': 9,
          'schedule_minute': 0,
          'weekdays': [0, 1, 2, 3, 4],
          'min_battery': 20.0,
          'skip_if_busy': true,
          'require_active_map': true,
        };
        break;
      case 'dock_and_end':
        defaultLabel = 'Dock & Finish';
        defaultParams = {'status': 'success', 'dock_on_end': true, 'message': 'Mission finished and docked safely.'};
        break;
      case 'end':
      case 'mission_end':
        defaultLabel = 'Finish Mission';
        defaultParams = {'status': 'success', 'message': 'Mission completed successfully.', 'dock_on_end': false};
        break;
      case 'abort':
      case 'abort_and_end':
        defaultLabel = 'Abort Mission';
        defaultParams = {'status': 'aborted', 'dock_on_end': false, 'message': 'Mission aborted on error.'};
        break;
      case 'loop':
      case 'loop_counter':
        defaultLabel = 'Repeat Steps';
        defaultParams = {'count': 3, 'variable_name': 'loop_index', 'max_iterations': 50};
        break;
      case 'parallel':
      case 'parallel_fork':
        defaultLabel = 'Run in Parallel';
        defaultParams = {'branch_count': 2};
        break;
      case 'battery_guard':
        defaultLabel = 'Check Battery Level';
        defaultParams = {'min_battery_pct': 20.0, 'require_charging': false};
        break;
      case 'patrol_loop':
        defaultLabel = 'Patrol Route';
        defaultParams = {'waypoints': <String>[], 'laps': 1, 'dwell_sec': 2.0};
        break;
      case 'navigate_waypoint':
        defaultLabel = 'Drive to Saved Place';
        defaultParams = {'waypoint': '', 'tolerance_m': 0.25};
        break;
      case 'navigate_coordinates':
        defaultLabel = 'Drive to Coordinates';
        defaultParams = {'x': 0.0, 'y': 0.0, 'theta': 0.0, 'tolerance_m': 0.25};
        break;
      case 'relocalize':
        defaultLabel = 'Find My Position';
        defaultParams = {'mode': 'global_scan'};
        break;
      case 'cancel_navigation':
        defaultLabel = 'Stop Driving';
        defaultParams = {'halt_type': 'abort_goal'};
        break;
      case 'dock':
        defaultLabel = 'Go to Charger';
        defaultParams = {'timeout_sec': 60.0};
        break;
      case 'undock':
        defaultLabel = 'Leave Charger';
        break;
      case 'jog_motion':
        defaultLabel = 'Nudge / Turn Wheels';
        defaultParams = {'linear_vel': 0.0, 'angular_vel': 0.0, 'duration_sec': 1.0};
        break;
      case 'emergency_stop':
        defaultLabel = 'Safety Stop';
        defaultParams = {'sound_alert': true};
        break;
      case 'wait':
        defaultLabel = 'Pause & Wait';
        defaultParams = {'duration': 5.0};
        break;
      case 'condition':
        defaultLabel = 'Check / If-Else';
        defaultParams = {'expression': "form['status'] == 'Pass'"};
        break;
      case 'ui_interaction':
        defaultLabel = 'Ask for Information';
        defaultParams = {
          'target': 'robot_screen',
          'subtype': 'dynamic_form',
          'title': 'Inspection Checklist',
          'message': 'Please complete the field checklist before proceeding.',
          'timeout_sec': 60.0,
          'fields': [
            {'key': 'inspector_name', 'label': 'Your Name', 'type': 'text', 'required': true},
            {'key': 'status', 'label': 'Checklist Status', 'type': 'select', 'options': ['Pass', 'Fail']},
          ],
        };
        break;
      case 'ui_notification':
        defaultLabel = 'Show Notification';
        defaultParams = {
          'target': 'robot_screen',
          'subtype': 'notification',
          'title': 'Notice',
          'message': 'Robot arrived at destination. Please confirm to proceed.',
          'button_text': 'OK',
          'timeout_sec': 30.0,
          'sound_alert': true,
        };
        break;
      case 'ui_choice':
        defaultLabel = 'Ask Choice (Buttons)';
        defaultParams = {
          'target': 'robot_screen',
          'subtype': 'choice',
          'title': 'Make a Choice',
          'timeout_sec': 60.0,
          'options': ['Yes', 'No']
        };
        break;
      case 'ui_media':
        defaultLabel = 'Show Picture / Video';
        defaultParams = {
          'media_type': 'image',
          'url': 'https://images.unsplash.com/photo-1485827404703-89b55fcc595e',
          'duration_sec': 15.0,
          'show_skip': true,
          'target': 'robot_screen',
        };
        break;
      case 'ui_browser':
        defaultLabel = 'Open Web Page (Browser)';
        defaultParams = {
          'url': '',
          'title': 'Web Browser',
          'target': 'robot_screen',
          'timeout_sec': 0.0,
        };
        break;
      case 'ui_speech':
        defaultLabel = 'Speak Aloud';
        defaultParams = {'text': 'NavPro Mini has arrived at your station.', 'wait_completion': true};
        break;
      case 'call_api':
        defaultLabel = 'REST API';
        defaultParams = {
          'method': 'POST',
          'url': 'https://api.example.com/log',
          'bearer_token': '',
          'headers': '{}',
          'payload': '{}',
          'timeout_sec': 10.0
        };
        break;
      case 'call_service':
        defaultLabel = 'Call ROS Service';
        defaultParams = {
          'service_name': '/set_mode',
          'service_type': 'std_srvs/srv/SetBool',
          'payload': '{"data": true}',
          'timeout_sec': 5.0
        };
        break;
      case 'call_action':
        defaultLabel = 'Send ROS Action';
        defaultParams = {
          'action_name': '/navigate_to_pose',
          'action_type': 'nav2_msgs/action/NavigateToPose',
          'payload': '{}',
          'timeout_sec': 60.0
        };
        break;
      case 'publish_topic':
        defaultLabel = 'Publish ROS Topic';
        defaultParams = {
          'topic_name': '/cmd_vel',
          'message_type': 'geometry_msgs/msg/Twist',
          'payload': '{}'
        };
        break;
      case 'notify':
        defaultLabel = 'Lights & Chime Signal';
        defaultParams = {'line1': 'Station Arrived', 'line2': 'Status OK', 'led_color': '#00E5FF'};
        break;
      case 'set_variable':
        defaultLabel = 'Remember a Value';
        defaultParams = {'key': 'inspected', 'value': true};
        break;
      case 'switch_mission':
      case 'redirect_mission':
        defaultLabel = 'Switch Mission';
        defaultParams = {'target_mission_id': '', 'transfer_context': true};
        break;
      default:
        defaultLabel = type;
    }

    final newNode = GraphNode(
      id: newId,
      type: nodeType,
      label: defaultLabel,
      position: pos,
      params: defaultParams,
    );

    setState(() {
      _graph.nodes.add(newNode);
      _selectedNode = newNode;
    });
  }

  Widget _buildRobotInteractionBanner() {
    final title = _activeRobotInteraction?['title'] ?? 'Operator Action';
    final subtype = (_activeRobotInteraction?['subtype'] ?? 'form').toString().toLowerCase();
    final isBrowser = subtype == 'browser';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
      decoration: BoxDecoration(
        color: isBrowser ? const Color(0xFFF0FDFA) : const Color(0xFFFFF3EE),
        border: Border(
          bottom: BorderSide(
            color: isBrowser ? const Color(0xFF99F6E4) : const Color(0xFFFFD4C2),
            width: 1.2,
          ),
        ),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: (isBrowser ? (colors.isDark ? const Color(0xFF2DD4BF) : const Color(0xFF0D9488)) : colors.primary).withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              isBrowser ? Icons.language_rounded : Icons.tablet_mac_rounded,
              color: isBrowser ? (colors.isDark ? const Color(0xFF2DD4BF) : const Color(0xFF0D9488)) : colors.primary,
              size: 18,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isBrowser ? 'Active on Robot Screen (Browser): $title' : 'Active on Robot Screen ($subtype): $title',
                  style: TextStyle(
                    color: isBrowser ? (colors.isDark ? const Color(0xFF2DD4BF) : const Color(0xFF0F766E)) : colors.textPrimary,
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  isBrowser
                      ? 'Embedded browser is open on the robot touchscreen. Mission will automatically resume once closed on the robot.'
                      : 'Awaiting physical interaction from on-site user on the robot screen terminal.',
                  style: TextStyle(color: colors.textSecondary, fontSize: 11),
                ),
              ],
            ),
          ),
          if (isBrowser)
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 32),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                side: const BorderSide(color: Color(0xFF0D9488)),
                foregroundColor: const Color(0xFF0D9488),
              ),
              icon: const Icon(Icons.skip_next_rounded, size: 16),
              label: const Text('Bypass Step', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
              onPressed: () async {
                final api = _api;
                final inter = _activeRobotInteraction;
                if (api != null && inter != null) {
                  final id = inter['interaction_id']?.toString() ?? inter['node_id']?.toString() ?? '';
                  if (id.isNotEmpty) {
                    await api.submitUiResponse(id, action: 'closed');
                  }
                }
              },
            )
          else ...[
            if (subtype == 'choice' || subtype == 'choices' || subtype == 'ui_choice') ...[
              Builder(builder: (context) {
                final rawOpts = _activeRobotInteraction?['options'] ??
                    _activeRobotInteraction?['choices'] ??
                    _activeRobotInteraction?['buttons'] ??
                    (_activeRobotInteraction?['params'] as Map?)?['options'] ??
                    (_activeRobotInteraction?['params'] as Map?)?['choices'] ??
                    ['Yes', 'No'];
                final choiceList = (rawOpts is List ? rawOpts : ['Yes', 'No']).map((e) => e.toString()).toList();
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final choice in choiceList) ...[
                      FilledButton(
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(0, 34),
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          backgroundColor: (choice.toLowerCase() == 'no' || choice.toLowerCase() == 'cancel')
                              ? colors.danger
                              : colors.primary,
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                        onPressed: _submittingChoice
                            ? null
                            : () async {
                                final api = _api;
                                final inter = _activeRobotInteraction;
                                if (api != null && inter != null) {
                                  final id = inter['interaction_id']?.toString() ?? inter['node_id']?.toString() ?? '';
                                  if (id.isNotEmpty) {
                                    if (mounted) {
                                      setState(() => _submittingChoice = true);
                                    }
                                    try {
                                      await api.submitUiResponse(id, action: choice, selected: choice);
                                    } catch (_) {}
                                    if (mounted) {
                                      setState(() {
                                        _submittingChoice = false;
                                        _activeRobotInteraction = null;
                                      });
                                    }
                                    _startExecutionPolling(fast: true);
                                  }
                                }
                              },
                        child: _submittingChoice
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                              )
                            : Text(
                                choice,
                                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
                              ),
                      ),
                      const SizedBox(width: 8),
                    ],
                  ],
                );
              }),
            ],
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 32),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                side: BorderSide(color: colors.primary),
                foregroundColor: colors.primary,
              ),
              icon: const Icon(Icons.open_in_new, size: 14),
              label: const Text('Open Modal', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
              onPressed: () async {
                final api = _api;
                final inter = _activeRobotInteraction;
                if (api != null && inter != null) {
                  await UiInteractionDialog.show(context, api: api, interaction: inter);
                }
              },
            ),
          ],
        ],
      ),
    );
  }

  void _deleteNode(GraphNode node) {
    if (node.type == 'start') return;
    setState(() {
      _graph.nodes.removeWhere((n) => n.id == node.id);
      _graph.edges.removeWhere((e) => e.fromNode == node.id || e.toNode == node.id);
      if (_graph.entrypoint == node.id) {
        _graph.entrypoint = _graph.nodes.isNotEmpty ? _graph.nodes.first.id : null;
      }
      if (_selectedNode?.id == node.id) {
        _selectedNode = null;
      }
    });
  }

  (IconData, Color) _getNodeVisuals(String type) {
    for (final cat in _catalogCategories) {
      final items = cat['items'] as List<_PaletteItem>;
      for (final item in items) {
        if (item.type == type) {
          return (item.icon, item.color);
        }
      }
    }
    return (Icons.account_tree_outlined, colors.primary);
  }

  void _openNodeLibraryModal() {
    _leftTabIndex = 0;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: colors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppSpacing.cardRadius)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            return SafeArea(
              child: SizedBox(
                height: MediaQuery.of(context).size.height * 0.85,
                child: _buildLeftSidebarContent(isModal: true),
              ),
            );
          },
        );
      },
    );
  }

  void _openVariablesModal() {
    _leftTabIndex = 1;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: colors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppSpacing.cardRadius)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            return SafeArea(
              child: SizedBox(
                height: MediaQuery.of(context).size.height * 0.85,
                child: _buildLeftSidebarContent(isModal: true),
              ),
            );
          },
        );
      },
    );
  }

  void _openNodeInspectorSheet(GraphNode selectedNode) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: colors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppSpacing.cardRadius)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            return SafeArea(
              child: SizedBox(
                height: MediaQuery.of(context).size.height * 0.85,
                child: Column(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      decoration: BoxDecoration(
                        border: Border(bottom: BorderSide(color: colors.border)),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 36,
                            height: 4,
                            decoration: BoxDecoration(
                              color: colors.border,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                          const Spacer(),
                          Text(
                            selectedNode.label.isNotEmpty ? selectedNode.label : selectedNode.id,
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                          ),
                          const Spacer(),
                          TextButton(
                            onPressed: () => Navigator.of(context).pop(),
                            child: const Text('Done', style: TextStyle(fontWeight: FontWeight.bold)),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: MissionNodeInspector(
                        node: selectedNode,
                        graph: _graph,
                        onChanged: () {
                          setState(() {});
                          setSheetState(() {});
                        },
                        onDelete: () {
                          Navigator.of(context).pop();
                          _deleteNode(selectedNode);
                        },
                        availableMissions: _availableMissions,
                        api: _api,
                        ros2: context.read<ConnectionProvider>().ros2,
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildMobileSelectedNodeBar(GraphNode node) {
    final (icon, color) = _getNodeVisuals(node.type);
    return Positioned(
      top: 12,
      left: 12,
      right: 12,
      child: Card(
        color: colors.surface,
        elevation: 6,
        shadowColor: colors.shadowTint.withValues(alpha: 0.18),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: colors.primary, width: 1.5),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(icon, size: 18, color: color),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: InkWell(
                  onTap: () => _openNodeInspectorSheet(node),
                  borderRadius: BorderRadius.circular(6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        node.label.isNotEmpty ? node.label : node.id,
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: colors.textPrimary),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        'Tap to configure properties',
                        style: TextStyle(fontSize: 10.5, color: colors.primary, fontWeight: FontWeight.w500),
                      ),
                    ],
                  ),
                ),
              ),
              FilledButton.tonal(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  minimumSize: const Size(0, 32),
                ),
                onPressed: () => _openNodeInspectorSheet(node),
                child: const Text('Edit', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
              ),
              const SizedBox(width: 2),
              IconButton(
                icon: Icon(Icons.rotate_right_rounded, size: 19, color: colors.textSecondary),
                tooltip: 'Rotate 90°',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                onPressed: () {
                  setState(() {
                    node.rotationDegrees = (node.rotationDegrees + 90) % 360;
                    _canvasRevision++;
                  });
                },
              ),
              if (node.type != 'start')
                IconButton(
                  icon: Icon(Icons.delete_outline_rounded, size: 19, color: colors.danger),
                  tooltip: 'Delete Node',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                  onPressed: () => _deleteNode(node),
                ),
              IconButton(
                icon: Icon(Icons.close_rounded, size: 18, color: colors.textSecondary),
                tooltip: 'Deselect',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                onPressed: () => setState(() => _selectedNode = null),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showRenameMissionDialog() {
    _nameController.text = _graph.name;
    showDialog(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: colors.surface,
          title: const Text('Rename Mission', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
          content: TextField(
            controller: _nameController,
            autofocus: true,
            decoration: InputDecoration(
              hintText: 'Mission Name',
              filled: true,
              fillColor: colors.surfaceSunken,
            ),
            onSubmitted: (val) {
              setState(() {
                final name = val.trim();
                _graph.name = name.isNotEmpty ? name : 'Untitled Mission';
              });
              Navigator.of(ctx).pop();
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                setState(() {
                  final name = _nameController.text.trim();
                  _graph.name = name.isNotEmpty ? name : 'Untitled Mission';
                });
                Navigator.of(ctx).pop();
              },
              child: const Text('Save'),
            ),
          ],
        );
      },
    );
  }

  void _showMapPickerDialog() {
    final mapSet = <String>{
      ..._availableMaps,
      if (_currentMap != null && _currentMap!.isNotEmpty) _currentMap!,
      if (_graph.map != null && _graph.map!.isNotEmpty) _graph.map!,
    };
    final mapList = mapSet.toList();
    final selectedMap = mapSet.contains(_graph.map)
        ? _graph.map
        : (mapSet.contains(_currentMap)
            ? _currentMap
            : (mapList.isNotEmpty ? mapList.first : null));

    showDialog(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: colors.surface,
          title: Row(
            children: [
              Icon(Icons.map_outlined, color: colors.primary, size: 20),
              const SizedBox(width: 8),
              Text('Select Mission Map', style: TextStyle(color: colors.textPrimary, fontSize: 16, fontWeight: FontWeight.bold)),
            ],
          ),
          content: SizedBox(
            width: double.maxFinite,
            child: mapList.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text('No maps available.', style: TextStyle(color: colors.textSecondary)),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: mapList.length,
                    itemBuilder: (context, i) {
                      final m = mapList[i];
                      final isSelected = m == selectedMap;
                      return ListTile(
                        leading: Icon(
                          isSelected ? Icons.radio_button_checked : Icons.radio_button_off,
                          color: isSelected ? colors.primary : colors.textSecondary,
                        ),
                        title: Text(m, style: TextStyle(color: colors.textPrimary, fontWeight: isSelected ? FontWeight.bold : FontWeight.normal)),
                        onTap: () {
                          setState(() => _graph.map = m);
                          Navigator.of(ctx).pop();
                        },
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('Close', style: TextStyle(color: colors.textSecondary)),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);
    final screenWidth = mediaQuery.size.width;
    final isCompact = screenWidth < 960;

    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) {
          _restoreAllOrientations();
        }
      },
      child: Scaffold(
        backgroundColor: colors.background,
        appBar: _buildAppBar(isCompact: isCompact),
      body: Row(
        children: [
          // Left Sidebar with Tabs (Node Library & Variables) - only on desktop
          if (!isCompact) _buildLeftSidebar(),

          // Center Graph Canvas with robot interaction banner
          Expanded(
            child: Focus(
              autofocus: true,
              onKeyEvent: (node, event) {
                if (event is KeyDownEvent) {
                  if (event.logicalKey == LogicalKeyboardKey.delete || event.logicalKey == LogicalKeyboardKey.backspace) {
                    if (_selectedEdge != null && !_running) {
                      setState(() {
                        _graph.edges.remove(_selectedEdge);
                        _selectedEdge = null;
                      });
                      return KeyEventResult.handled;
                    }
                    if (_selectedNode != null && _selectedNode!.type != 'start' && !_running) {
                      _deleteNode(_selectedNode!);
                      return KeyEventResult.handled;
                    }
                  }
                  if (event.logicalKey == LogicalKeyboardKey.keyR) {
                    if (_selectedNode != null && !_running) {
                      setState(() {
                        _selectedNode!.rotationDegrees = (_selectedNode!.rotationDegrees + 90) % 360;
                        _canvasRevision++;
                      });
                      return KeyEventResult.handled;
                    }
                  }
                }
                return KeyEventResult.ignored;
              },
              child: Column(
                children: [
                  if (_activeRobotInteraction != null)
                    _buildRobotInteractionBanner(),
                  Expanded(
                    child: Stack(
                      key: _canvasContainerKey,
                      children: [
                        Positioned.fill(
                          child: DragTarget<String>(
                            onWillAcceptWithDetails: (details) => true,
                            onAcceptWithDetails: (details) {
                              final containerBox = _canvasContainerKey.currentContext?.findRenderObject() as RenderBox?;
                              if (containerBox != null && containerBox.hasSize) {
                                final localOffset = containerBox.globalToLocal(details.offset);
                                final scenePos = _canvasTransformController.toScene(localOffset);
                                _addNodeFromCatalog(details.data, position: scenePos);
                              } else {
                                _addNodeFromCatalog(details.data);
                              }
                            },
                            builder: (context, candidateData, rejectedData) {
                              return MissionGraphCanvas(
                                key: ValueKey('${_graph.id}_$_canvasRevision'),
                                transformController: _canvasTransformController,
                                graph: _graph,
                                selectedNode: _selectedNode,
                                selectedEdge: _selectedEdge,
                                activeNodeId: _activeNodeId,
                                isRunning: _running,
                                onSelectNode: (node) => setState(() {
                                  _selectedNode = node;
                                  if (node != null) _selectedEdge = null;
                                }),
                                onSelectEdge: (edge) => setState(() {
                                  _selectedEdge = edge;
                                  if (edge != null) _selectedNode = null;
                                }),
                                onDeleteEdge: (edge) => setState(() {
                                  _graph.edges.remove(edge);
                                  _selectedEdge = null;
                                }),
                                onGraphChanged: () {
                                  setState(() {});
                                },
                              );
                            },
                          ),
                        ),
                        // Floating Bottom-Right AI Assistant Widget (Desktop/Tablet only)
                        if (!isCompact)
                          Positioned(
                            right: 16,
                            bottom: 16,
                            child: AiMissionAssistantWidget(
                            availableWaypoints: _getAvailableWaypointNames(),
                            existingGraph: _graph,
                            isCompact: isCompact,
                            onGraphGenerated: (newGraph) {
                              setState(() {
                                _graph = newGraph;
                                _nameController.text = newGraph.name;
                                _selectedNode = null;
                                _selectedEdge = null;
                              });
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  backgroundColor: colors.surface,
                                  behavior: SnackBarBehavior.floating,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(AppSpacing.cardRadius),
                                    side: BorderSide(color: colors.border, width: 1.2),
                                  ),
                                  elevation: 6,
                                  content: Row(
                                    children: [
                                      Container(
                                        padding: const EdgeInsets.all(6),
                                        decoration: BoxDecoration(
                                          color: colors.primary.withValues(alpha: 0.1),
                                          borderRadius: BorderRadius.circular(8),
                                        ),
                                        child: Icon(Icons.auto_awesome, color: colors.primary, size: 18),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Text(
                                          'Workflow generated: "${newGraph.name}" (${newGraph.nodes.length} nodes, ${newGraph.edges.length} edges).',
                                          style: TextStyle(
                                            color: colors.textPrimary,
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                        // On mobile: Floating "+ Add Node" button next to Zoom controls
                        if (isCompact)
                          Positioned(
                            bottom: 16,
                            left: 72,
                            child: Material(
                              color: Colors.transparent,
                              child: InkWell(
                                onTap: _openNodeLibraryModal,
                                borderRadius: BorderRadius.circular(20),
                                child: Container(
                                  height: 38,
                                  padding: const EdgeInsets.symmetric(horizontal: 12),
                                  decoration: BoxDecoration(
                                    color: colors.surface,
                                    borderRadius: BorderRadius.circular(20),
                                    border: Border.all(color: colors.primary.withValues(alpha: 0.45), width: 1.2),
                                    boxShadow: [
                                      BoxShadow(
                                        color: colors.shadowTint.withValues(alpha: 0.12),
                                        blurRadius: 10,
                                        offset: const Offset(0, 3),
                                      ),
                                    ],
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.add_rounded, color: colors.primary, size: 18),
                                      const SizedBox(width: 4),
                                      Text(
                                        'Add Node',
                                        style: TextStyle(
                                          color: colors.primary,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        // On mobile: Floating Selected Node Card at top when a node is selected
                        if (isCompact && _selectedNode != null)
                          _buildMobileSelectedNodeBar(_selectedNode!),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Right Inspector - only on desktop
          if (!isCompact) _buildRightSidebar(_selectedNode),
        ],
      ),
      ),
    );
  }

  PreferredSizeWidget _buildAppBar({required bool isCompact}) {
    if (isCompact) {
      return AppBar(
        toolbarHeight: 40,
        backgroundColor: colors.surface,
        elevation: 0,
        scrolledUnderElevation: 0.5,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: colors.border),
        ),
        leading: IconButton(
          icon: Icon(Icons.arrow_back, color: colors.textPrimary),
          onPressed: () {
            _restoreAllOrientations();
            Navigator.of(context).pop();
          },
        ),
        titleSpacing: 0,
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.account_tree_outlined, color: colors.primary, size: 20),
            const SizedBox(width: 6),
            Flexible(
              child: InkWell(
                onTap: _showRenameMissionDialog,
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          _graph.name.isNotEmpty ? _graph.name : 'Untitled',
                          style: TextStyle(
                            color: colors.textPrimary,
                            fontWeight: FontWeight.bold,
                            fontSize: 13.5,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(Icons.edit_outlined, size: 12, color: colors.primary),
                    ],
                  ),
                ),
              ),
            ),
            if (_missionState != null && _missionState != 'idle') ...[
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: _running ? colors.primary.withValues(alpha: 0.12) : colors.success.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: _running ? colors.primary : colors.success,
                    width: 1.0,
                  ),
                ),
                child: Text(
                  _missionState!.toUpperCase(),
                  style: TextStyle(
                    color: _running ? colors.primary : colors.success,
                    fontSize: 9,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ],
        ),
        actions: [
          IconButton(
            icon: Icon(Icons.add_circle_outline_rounded, color: colors.primary),
            tooltip: 'Add Node',
            onPressed: _openNodeLibraryModal,
          ),
          IconButton(
            icon: _saving
                ? SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2, color: colors.primary),
                  )
                : Icon(Icons.save_outlined, color: colors.textPrimary),
            tooltip: 'Save Mission',
            onPressed: _saving ? null : _saveMission,
          ),
          if (_running)
            FilledButton.icon(
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 32),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                backgroundColor: colors.danger,
                foregroundColor: Colors.white,
              ),
              icon: const Icon(Icons.stop_rounded, size: 16),
              label: const Text('Abort', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold)),
              onPressed: _cancelMission,
            )
          else
            FilledButton.icon(
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 32),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                backgroundColor: colors.primary,
                foregroundColor: colors.textOnPrimary,
              ),
              icon: const Icon(Icons.play_arrow_rounded, size: 16),
              label: const Text('Run', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold)),
              onPressed: _runMission,
            ),
          const SizedBox(width: 2),
          PopupMenuButton<String>(
            icon: Icon(Icons.more_vert, color: colors.textPrimary),
            tooltip: 'More actions',
            color: colors.surface,
            onSelected: (val) {
              switch (val) {
                case 'map':
                  _showMapPickerDialog();
                  break;
                case 'auto_align':
                  setState(() {
                    AiMissionAgentService.applyCleanGraphLayout(_graph);
                    _canvasRevision++;
                  });
                  _centerCanvasOnMission();
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Graph layout neatly aligned and reorganized.'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                  break;
                case 'validate':
                  final validation = _validateGraph();
                  if (validation.isValid) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: const Text('Graph structure is valid!'), backgroundColor: colors.success),
                    );
                  } else {
                    _showValidationDialog(
                      errors: validation.errors,
                      warnings: validation.warnings,
                      canProceed: !validation.hasErrors,
                    );
                  }
                  break;
                case 'variables':
                  _openVariablesModal();
                  break;
                case 'delete':
                  _deleteMission();
                  break;
              }
            },
            itemBuilder: (ctx) => [
              PopupMenuItem(
                value: 'map',
                child: Row(
                  children: [
                    Icon(Icons.map_outlined, size: 18, color: colors.textSecondary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Map: ${_graph.map?.isNotEmpty == true ? _graph.map : (_currentMap ?? "None")}',
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'auto_align',
                child: Row(
                  children: [
                    Icon(Icons.auto_fix_high_rounded, size: 18, color: colors.primary),
                    const SizedBox(width: 10),
                    const Text('Auto-Align Layout', style: TextStyle(fontSize: 13)),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'validate',
                child: Row(
                  children: [
                    Icon(Icons.verified_outlined, size: 18, color: colors.textSecondary),
                    const SizedBox(width: 10),
                    const Text('Validate Graph', style: TextStyle(fontSize: 13)),
                  ],
                ),
              ),
              const PopupMenuItem(
                value: 'variables',
                child: Row(
                  children: [
                    Icon(Icons.data_object_rounded, size: 18, color: Color(0xFF9333EA)),
                    SizedBox(width: 10),
                    Text('Variables & Context', style: TextStyle(fontSize: 13)),
                  ],
                ),
              ),
              if (widget.existingMission != null)
                PopupMenuItem(
                  value: 'delete',
                  child: Row(
                    children: [
                      Icon(Icons.delete_outline_rounded, size: 18, color: colors.danger),
                      const SizedBox(width: 10),
                      Text('Delete Mission', style: TextStyle(fontSize: 13, color: colors.danger)),
                    ],
                  ),
                ),
            ],
          ),
          const SizedBox(width: 4),
        ],
      );
    }

    return AppBar(
      toolbarHeight: 46,
      backgroundColor: colors.surface,
      elevation: 0,
      scrolledUnderElevation: 0.5,
      bottom: PreferredSize(
        preferredSize: const Size.fromHeight(1),
        child: Divider(height: 1, thickness: 1, color: colors.border),
      ),
      leading: IconButton(
        icon: Icon(Icons.arrow_back, color: colors.textPrimary),
        onPressed: () {
          _restoreAllOrientations();
          Navigator.of(context).pop();
        },
      ),
      title: Row(
        children: [
          Icon(Icons.account_tree_outlined, color: colors.primary, size: 22),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
            decoration: BoxDecoration(
              color: colors.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              'Workflow Editor',
              style: TextStyle(
                color: colors.primary,
                fontSize: 11,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          const SizedBox(width: 10),

          // Mission Name: Display as text with pen icon, enters edit mode on click
          !_isEditingName
              ? Tooltip(
                  message: 'Click to edit mission name',
                  child: InkWell(
                    onTap: () {
                      _nameController.text = _graph.name;
                      setState(() => _isEditingName = true);
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        _nameFocusNode.requestFocus();
                        _nameController.selection = TextSelection(
                          baseOffset: 0,
                          extentOffset: _nameController.text.length,
                        );
                      });
                    },
                    borderRadius: BorderRadius.circular(8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: colors.surfaceElevated.withValues(alpha: 0.6),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: colors.border.withValues(alpha: 0.6)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 240),
                            child: Text(
                              _graph.name.isNotEmpty ? _graph.name : 'Untitled Mission',
                              style: TextStyle(
                                color: colors.textPrimary,
                                fontWeight: FontWeight.bold,
                                fontSize: 15,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Icon(
                            Icons.edit_outlined,
                            size: 15,
                            color: colors.primary,
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 220,
                      height: 36,
                      child: TextField(
                        controller: _nameController,
                        focusNode: _nameFocusNode,
                        style: TextStyle(
                          color: colors.textPrimary,
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                        decoration: InputDecoration(
                          hintText: 'Mission Name',
                          hintStyle: TextStyle(color: colors.textTertiary),
                          filled: true,
                          fillColor: colors.surfaceSunken,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(6),
                            borderSide: BorderSide(color: colors.primary),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(6),
                            borderSide: BorderSide(color: colors.primary),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(6),
                            borderSide: BorderSide(color: colors.primary, width: 1.5),
                          ),
                        ),
                        onSubmitted: (val) {
                          setState(() {
                            final name = val.trim();
                            _graph.name = name.isNotEmpty ? name : 'Untitled Mission';
                            _isEditingName = false;
                          });
                        },
                      ),
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      icon: Icon(Icons.check_circle_rounded, color: colors.success, size: 22),
                      tooltip: 'Save Name',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                      onPressed: () {
                        setState(() {
                          final name = _nameController.text.trim();
                          _graph.name = name.isNotEmpty ? name : 'Untitled Mission';
                          _isEditingName = false;
                        });
                      },
                    ),
                  ],
                ),
          const SizedBox(width: 14),

          // Map Selector (Explicitly labeled)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
            decoration: BoxDecoration(
              color: colors.surfaceSunken,
              borderRadius: BorderRadius.circular(AppSpacing.inputRadius),
              border: Border.all(color: colors.border),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.map_outlined, size: 15, color: colors.textSecondary),
                const SizedBox(width: 6),
                Text(
                  'Map:',
                  style: TextStyle(
                    color: colors.textSecondary,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 6),
                DropdownButtonHideUnderline(
                  child: Builder(
                    builder: (context) {
                      final mapSet = <String>{
                        ..._availableMaps,
                        if (_currentMap != null && _currentMap!.isNotEmpty) _currentMap!,
                        if (_graph.map != null && _graph.map!.isNotEmpty) _graph.map!,
                      };
                      final mapList = mapSet.toList();
                      final selectedMap = mapSet.contains(_graph.map)
                          ? _graph.map
                          : (mapSet.contains(_currentMap)
                              ? _currentMap
                              : (mapList.isNotEmpty ? mapList.first : null));

                      return DropdownButton<String>(
                        value: selectedMap,
                        dropdownColor: colors.surface,
                        style: TextStyle(color: colors.textPrimary, fontSize: 13, fontWeight: FontWeight.w500),
                        hint: Text('Select Map', style: TextStyle(color: colors.textSecondary, fontSize: 12)),
                        items: [
                          for (final m in mapList)
                            DropdownMenuItem(value: m, child: Text(m)),
                        ],
                        onChanged: (val) {
                          setState(() {
                            _graph.map = val;
                          });
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      actions: [
        // Execution Status Pill
        if (_missionState != null && _missionState != 'idle')
          Tooltip(
            message: _activeNodeLabel ?? _missionMessage ?? '',
            child: Container(
              margin: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              decoration: BoxDecoration(
                color: _running
                    ? colors.primary.withValues(alpha: 0.15)
                    : (_missionState == 'failed'
                        ? colors.danger.withValues(alpha: 0.15)
                        : colors.success.withValues(alpha: 0.15)),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: _running
                      ? colors.primary
                      : (_missionState == 'failed'
                          ? colors.danger
                          : colors.success),
                  width: 1.2,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_running)
                    SizedBox(
                      width: 10,
                      height: 10,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: colors.primary),
                    )
                  else if (_missionState == 'failed')
                    Icon(Icons.error_outline_rounded,
                        size: 14, color: colors.danger)
                  else
                    Icon(Icons.check_circle_outline,
                        size: 14, color: colors.success),
                  const SizedBox(width: 8),
                  Text(
                    () {
                      final parts = <String>[_missionState!.toUpperCase()];
                      if (_stepIndex != null && _stepIndex! >= 0) {
                        final stepNum = _stepIndex! + 1;
                        final total = _stepTotal;
                        parts.add(total != null && total > 0
                            ? 'Step $stepNum/$total'
                            : 'Step $stepNum');
                      }
                      if (_loopIndex != null) {
                        final loopNum = _loopIndex! + 1;
                        final lTotal = _loopTotal;
                        if (lTotal != null && lTotal > 1) {
                          parts.add('Lap $loopNum/$lTotal');
                        } else if (lTotal == null) {
                          parts.add('Lap $loopNum (∞)');
                        }
                      }
                      return parts.join(' · ');
                    }(),
                    style: TextStyle(
                      color: _running
                          ? colors.primary
                          : (_missionState == 'failed'
                              ? colors.danger
                              : colors.success),
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
          ),

        // Delete Mission Button (when editing an existing saved mission)
        if (widget.existingMission != null) ...[
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(0, 36),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              foregroundColor: colors.danger,
              side: BorderSide(color: colors.danger.withValues(alpha: 0.4)),
            ),
            icon: const Icon(Icons.delete_outline_rounded, size: 18),
            label: const Text('Delete'),
            onPressed: _deleteMission,
          ),
          const SizedBox(width: 8),
        ],

        // Validate Button
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 36),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            foregroundColor: colors.textSecondary,
            side: BorderSide(color: colors.border),
          ),
          icon: const Icon(Icons.verified_outlined, size: 18),
          label: const Text('Validate'),
          onPressed: () {
            final validation = _validateGraph();
            if (validation.isValid) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: const Text('Graph structure is valid!'), backgroundColor: colors.success),
              );
            } else {
              _showValidationDialog(
                errors: validation.errors,
                warnings: validation.warnings,
                canProceed: !validation.hasErrors,
              );
            }
          },
        ),
        const SizedBox(width: 8),

        // Auto-Align Button
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 36),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            foregroundColor: colors.textSecondary,
            side: BorderSide(color: colors.border),
          ),
          icon: Icon(Icons.auto_fix_high_rounded, size: 17, color: colors.primary),
          label: const Text('Auto-Align'),
          onPressed: () {
            setState(() {
              AiMissionAgentService.applyCleanGraphLayout(_graph);
              _canvasRevision++;
            });
            _centerCanvasOnMission();
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Graph layout neatly aligned and reorganized.'),
                duration: Duration(seconds: 2),
              ),
            );
          },
        ),
        const SizedBox(width: 8),

        // Save Button
        FilledButton.tonalIcon(
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 36),
            padding: const EdgeInsets.symmetric(horizontal: 14),
            backgroundColor: colors.surfaceSunken,
            foregroundColor: colors.textPrimary,
          ),
          icon: _saving
              ? SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: colors.primary))
              : const Icon(Icons.save_outlined, size: 18),
          label: const Text('Save'),
          onPressed: _saving ? null : _saveMission,
        ),
        const SizedBox(width: 10),

        // Run / Cancel Button
        if (_running)
          FilledButton.icon(
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 36),
              padding: const EdgeInsets.symmetric(horizontal: 16),
              backgroundColor: colors.danger,
              foregroundColor: Colors.white,
            ),
            icon: const Icon(Icons.stop_rounded, size: 18),
            label: const Text('Abort Mission'),
            onPressed: _cancelMission,
          )
        else
          FilledButton.icon(
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 36),
              padding: const EdgeInsets.symmetric(horizontal: 16),
              backgroundColor: colors.primary,
              foregroundColor: colors.textOnPrimary,
            ),
            icon: const Icon(Icons.play_arrow_rounded, size: 18),
            label: const Text('Execute Graph'),
            onPressed: _runMission,
          ),
        const SizedBox(width: 16),
      ],
    );
  }

  void _centerCanvasOnMission() {
    final startNode = _graph.nodes.cast<GraphNode?>().firstWhere(
      (n) => n?.type == 'start',
      orElse: () => _graph.nodes.isNotEmpty ? _graph.nodes.first : null,
    );
    if (startNode != null) {
      final containerBox = _canvasContainerKey.currentContext?.findRenderObject() as RenderBox?;
      final vpH = (containerBox != null && containerBox.hasSize) ? containerBox.size.height : 600.0;
      final targetTx = 80.0 - startNode.position.dx;
      final targetTy = (vpH / 2.0) - startNode.position.dy;
      final matrix = Matrix4.identity();
      matrix.storage[12] = targetTx;
      matrix.storage[13] = targetTy;
      _canvasTransformController.value = matrix;
    }
  }

  static const List<Map<String, dynamic>> _catalogCategories = [
    {
      'title': 'Where to Drive',
      'items': [
        _PaletteItem('navigate_waypoint', 'Drive to Saved Place', 'Go to named room or spot', Icons.navigation_rounded, Color(0xFF2563EB)),
        _PaletteItem('navigate_coordinates', 'Drive to Coordinates', 'Drive to exact (X, Y) map spot', Icons.explore_rounded, Color(0xFF2563EB)),
        _PaletteItem('patrol_loop', 'Patrol Route', 'Visit places in sequence (rounds)', Icons.sync_rounded, Color(0xFF3B82F6)),
        _PaletteItem('relocalize', 'Find My Position', 'Scan room with laser to locate self', Icons.my_location_rounded, Color(0xFF0284C7)),
        _PaletteItem('cancel_navigation', 'Stop Driving', 'Cancel current drive & halt', Icons.cancel_rounded, Color(0xFFDC2626)),
      ],
    },
    {
      'title': 'Charging & Movement',
      'items': [
        _PaletteItem('dock_and_end', 'Dock & Finish', 'Dock at charger and complete mission', Icons.charging_station_rounded, Color(0xFF10B981)),
        _PaletteItem('dock', 'Go to Charger', 'Drive to dock and start charging', Icons.charging_station_rounded, Color(0xFF16A34A)),
        _PaletteItem('undock', 'Leave Charger', 'Safely back away from dock', Icons.power_settings_new_rounded, Color(0xFF059669)),
        _PaletteItem('jog_motion', 'Nudge / Turn Wheels', 'Drive forward/back or turn briefly', Icons.gamepad_outlined, Color(0xFFD97706)),
        _PaletteItem('emergency_stop', 'Safety Stop (E-Stop)', 'Immediately cut motor power', Icons.emergency_rounded, Color(0xFFDC2626)),
      ],
    },
    {
      'title': 'Rules & Flow Control',
      'items': [
        _PaletteItem('start', 'Start Mission', 'Where the mission begins', Icons.play_arrow_rounded, Color(0xFF16A34A)),
        _PaletteItem('dock_and_end', 'Dock & Finish', 'Dock at charger and complete mission', Icons.charging_station_rounded, Color(0xFF10B981)),
        _PaletteItem('end', 'Finish Mission', 'Complete mission and stop safely', Icons.task_alt_rounded, Color(0xFF0D9488)),
        _PaletteItem('abort', 'Abort / Stop Flow', 'Halt workflow immediately on failure', Icons.stop_rounded, Color(0xFFEF4444)),
        _PaletteItem('loop', 'Repeat Steps', 'Repeat connected steps multiple times', Icons.loop_rounded, Color(0xFF7C3AED)),
        _PaletteItem('parallel', 'Run in Parallel', 'Execute multiple steps simultaneously', Icons.call_split_rounded, Color(0xFF00ACC1)),
        _PaletteItem('condition', 'Check / If-Else', 'Branch path based on condition', Icons.alt_route_rounded, Color(0xFFEA580C)),
        _PaletteItem('wait', 'Pause & Wait', 'Wait a few seconds before next step', Icons.timer_outlined, Color(0xFFD97706)),
        _PaletteItem('battery_guard', 'Check Battery Level', 'Recharge if battery drops too low', Icons.battery_saver_rounded, Color(0xFF059669)),
        _PaletteItem('set_variable', 'Remember a Value', 'Save a number, text, or counter', Icons.data_object_rounded, Color(0xFF9333EA)),
        _PaletteItem('switch_mission', 'Switch Mission', 'Hand off to another saved mission', Icons.shuffle_rounded, Color(0xFF009688)),
      ],
    },
    {
      'title': 'Screen, Voice & Signals',
      'items': [
        _PaletteItem('ui_notification', 'Show Notification', 'Show notice banner with OK button', Icons.notifications_active_rounded, Color(0xFF0284C7)),
        _PaletteItem('ui_interaction', 'Ask for Information', 'Show form on screen to fill out', Icons.touch_app_rounded, Color(0xFF2563EB)),
        _PaletteItem('ui_choice', 'Ask Choice (Buttons)', 'Show tap buttons on robot screen', Icons.ads_click_rounded, Color(0xFF2563EB)),
        _PaletteItem('ui_media', 'Show Picture or Video', 'Display image/video on robot screen', Icons.smart_display_rounded, Color(0xFF0284C7)),
        _PaletteItem('ui_browser', 'Open Web Page (Browser)', 'Display interactive web page on robot screen', Icons.language_rounded, Color(0xFF0D9488)),
        _PaletteItem('ui_speech', 'Speak Aloud', 'Say message aloud via speakers', Icons.record_voice_over_rounded, Color(0xFF8B5CF6)),
        _PaletteItem('notify', 'Lights & Chime Signal', 'Play chime or flash LED lights', Icons.lightbulb_rounded, Color(0xFF0D9488)),
      ],
    },
    {
      'title': 'REST API & ROS Integration',
      'items': [
        _PaletteItem('call_api', 'REST API', 'Send HTTP GET/POST/PUT/DELETE request to an API', Icons.http_rounded, Color(0xFF7C3AED)),
        _PaletteItem('call_service', 'Call ROS Service', 'Call ROS 2 service with custom request', Icons.precision_manufacturing_rounded, Color(0xFF4F46E5)),
        _PaletteItem('call_action', 'Send ROS Action', 'Send ROS 2 action goal and await result', Icons.settings_input_component_rounded, Color(0xFF4F46E5)),
        _PaletteItem('publish_topic', 'Publish ROS Topic', 'Broadcast message to a ROS 2 topic', Icons.podcasts_rounded, Color(0xFF4F46E5)),
      ],
    },
  ];

  Widget _buildLeftSidebar() {
    return Container(
      width: 320,
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(right: BorderSide(color: colors.border, width: 1.0)),
      ),
      child: _buildLeftSidebarContent(isModal: false),
    );
  }

  Widget _buildLeftSidebarContent({bool isModal = false}) {
    final allVars = _graph.getAllVariables();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (isModal)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: colors.border)),
            ),
            child: Row(
              children: [
                Icon(Icons.widgets_outlined, color: colors.primary, size: 20),
                const SizedBox(width: 8),
                Text(
                  'Add Node & Variables',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15, color: colors.textPrimary),
                ),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),

        // Segmented Tab Switcher (Node Library vs Variables)
        Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: colors.border)),
          ),
          child: Container(
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: colors.surfaceSunken,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: colors.border),
            ),
            child: Row(
              children: [
                // Tab 0: Node Library
                Expanded(
                  child: InkWell(
                    onTap: () => setState(() => _leftTabIndex = 0),
                    borderRadius: BorderRadius.circular(8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        color: _leftTabIndex == 0 ? colors.surface : Colors.transparent,
                        borderRadius: BorderRadius.circular(8),
                        boxShadow: _leftTabIndex == 0
                            ? [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.08),
                                  blurRadius: 4,
                                  offset: const Offset(0, 1),
                                )
                              ]
                            : null,
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.widgets_outlined,
                            size: 16,
                            color: _leftTabIndex == 0 ? colors.primary : colors.textSecondary,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'Node Library',
                            style: TextStyle(
                              color: _leftTabIndex == 0 ? colors.textPrimary : colors.textSecondary,
                              fontWeight: _leftTabIndex == 0 ? FontWeight.bold : FontWeight.w600,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                // Tab 1: Variables
                Expanded(
                  child: InkWell(
                    onTap: () => setState(() => _leftTabIndex = 1),
                    borderRadius: BorderRadius.circular(8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        color: _leftTabIndex == 1 ? colors.surface : Colors.transparent,
                        borderRadius: BorderRadius.circular(8),
                        boxShadow: _leftTabIndex == 1
                            ? [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.08),
                                  blurRadius: 4,
                                  offset: const Offset(0, 1),
                                )
                              ]
                            : null,
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.data_object_rounded,
                            size: 16,
                            color: _leftTabIndex == 1 ? const Color(0xFF9333EA) : colors.textSecondary,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'Variables',
                            style: TextStyle(
                              color: _leftTabIndex == 1 ? colors.textPrimary : colors.textSecondary,
                              fontWeight: _leftTabIndex == 1 ? FontWeight.bold : FontWeight.w600,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                            decoration: BoxDecoration(
                              color: _leftTabIndex == 1
                                  ? (colors.isDark ? const Color(0xFFC084FC) : const Color(0xFF9333EA)).withValues(alpha: 0.15)
                                  : colors.surfaceSunken,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              '${allVars.length}',
                              style: TextStyle(
                                color: _leftTabIndex == 1
                                    ? (colors.isDark ? const Color(0xFFC084FC) : const Color(0xFF9333EA))
                                    : colors.textTertiary,
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                              ),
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
        ),

        // Body: Tab 0 or Tab 1
        Expanded(
          child: _leftTabIndex == 0 ? _buildNodeLibraryTab(isModal: isModal) : _buildVariablesTab(),
        ),
      ],
    );
  }

  Widget _buildNodeLibraryTab({bool isModal = false}) {
    final query = _nodeSearchQuery.trim().toLowerCase();

    final allCategories = _catalogCategories;
    final List<_PaletteItem> filteredItems = [];
    if (query.isNotEmpty) {
      for (final cat in allCategories) {
        final items = cat['items'] as List<_PaletteItem>;
        for (final item in items) {
          if (item.title.toLowerCase().contains(query) ||
              item.subtitle.toLowerCase().contains(query) ||
              item.type.toLowerCase().contains(query)) {
            filteredItems.add(item);
          }
        }
      }
    }

    return Column(
      children: [
        // Search Input
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: TextField(
            controller: _nodeSearchController,
            style: TextStyle(color: colors.textPrimary, fontSize: 12),
            onChanged: (val) => setState(() => _nodeSearchQuery = val),
            decoration: InputDecoration(
              hintText: 'Search blocks...',
              hintStyle: TextStyle(color: colors.textTertiary, fontSize: 12),
              prefixIcon: Icon(Icons.search, size: 16, color: colors.textSecondary),
              suffixIcon: _nodeSearchQuery.isNotEmpty
                  ? IconButton(
                      icon: Icon(Icons.clear, size: 16, color: colors.textTertiary),
                      onPressed: () {
                        _nodeSearchController.clear();
                        setState(() => _nodeSearchQuery = '');
                      },
                    )
                  : null,
              filled: true,
              fillColor: colors.surfaceSunken,
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(AppSpacing.inputRadius),
                borderSide: BorderSide(color: colors.border),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(AppSpacing.inputRadius),
                borderSide: BorderSide(color: colors.border),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(AppSpacing.inputRadius),
                borderSide: BorderSide(color: colors.primary, width: 1.5),
              ),
            ),
          ),
        ),

        // Node Catalog List
        Expanded(
          child: query.isNotEmpty
              ? (filteredItems.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.search_off_rounded, size: 36, color: colors.textTertiary),
                            const SizedBox(height: 8),
                            Text(
                              'No blocks matching "$query"',
                              style: TextStyle(color: colors.textSecondary, fontSize: 12),
                            ),
                          ],
                        ),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 10),
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(6, 6, 6, 6),
                          child: Text(
                            'SEARCH RESULTS (${filteredItems.length})',
                            style: TextStyle(color: colors.textTertiary, fontSize: 10, fontWeight: FontWeight.bold, letterSpacing: 0.8),
                          ),
                        ),
                        for (final item in filteredItems) _buildPaletteCard(item, isModal: isModal),
                      ],
                    ))
              : ListView(
                  padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 10),
                  children: [
                    for (final cat in allCategories)
                      _buildPaletteCategory(
                        cat['title'] as String,
                        cat['items'] as List<_PaletteItem>,
                        isModal: isModal,
                      ),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _buildPaletteCategory(String title, List<_PaletteItem> items, {bool isModal = false}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 12, 6, 6),
          child: Text(
            title.toUpperCase(),
            style: TextStyle(color: colors.textTertiary, fontSize: 10, fontWeight: FontWeight.bold, letterSpacing: 0.8),
          ),
        ),
        for (final item in items) _buildPaletteCard(item, isModal: isModal),
      ],
    );
  }

  Widget _buildPaletteCardContent(_PaletteItem item) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
      margin: const EdgeInsets.symmetric(vertical: 2.5),
      decoration: BoxDecoration(
        color: colors.surfaceElevated,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.border),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: item.color.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Icon(item.icon, size: 16, color: item.color),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(item.title, style: TextStyle(color: colors.textPrimary, fontSize: 12, fontWeight: FontWeight.w600)),
                Text(item.subtitle, style: TextStyle(color: colors.textSecondary, fontSize: 10)),
              ],
            ),
          ),
          Icon(Icons.add_rounded, size: 18, color: colors.textTertiary),
        ],
      ),
    );
  }

  Widget _buildPaletteCard(_PaletteItem item, {bool isModal = false}) {
    final cardContent = InkWell(
      onTap: () {
        _addNodeFromCatalog(item.type);
        if (isModal) {
          Navigator.of(context).pop();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Added "${item.title}" to canvas'),
              duration: const Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      },
      borderRadius: BorderRadius.circular(10),
      hoverColor: colors.surfaceSunken,
      child: _buildPaletteCardContent(item),
    );

    // On mobile modal bottom sheet, tapping adds the node immediately, and
    // returning InkWell directly allows vertical swipe gestures to scroll smoothly
    // without Draggable intercepting and blocking scrolling!
    if (isModal) {
      return cardContent;
    }

    return LongPressDraggable<String>(
      data: item.type,
      delay: const Duration(milliseconds: 150),
      feedback: Material(
        color: Colors.transparent,
        child: Container(
          width: 210,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: colors.surface,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: item.color, width: 2),
            boxShadow: [
              BoxShadow(
                color: item.color.withValues(alpha: 0.35),
                blurRadius: 16,
                spreadRadius: 2,
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: item.color.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Icon(item.icon, size: 18, color: item.color),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.title,
                      style: TextStyle(color: colors.textPrimary, fontSize: 13, fontWeight: FontWeight.bold),
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      item.subtitle,
                      style: TextStyle(color: colors.textSecondary, fontSize: 10),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      childWhenDragging: Opacity(
        opacity: 0.35,
        child: _buildPaletteCardContent(item),
      ),
      child: cardContent,
    );
  }

  Widget _buildVariablesTab() {
    final query = _variableSearchQuery.trim().toLowerCase();

    // 1. Initial Custom Variables
    final rawInitVars = _graph.initialVariables;
    final List<MapEntry<String, dynamic>> initVarEntries = rawInitVars.entries.where((e) {
      if (query.isEmpty) return true;
      return e.key.toLowerCase().contains(query);
    }).toList();

    // 2. Node Generated Variables
    final allNodeVars = _graph.getAllVariables().where((v) => !v.isSystem && v.sourceNodeId != null).toList();
    final filteredNodeVars = allNodeVars.where((v) {
      if (query.isEmpty) return true;
      return v.name.toLowerCase().contains(query) || v.source.toLowerCase().contains(query);
    }).toList();

    // 3. System Variables
    final allSysVars = _graph.getAllVariables().where((v) => v.isSystem).toList();
    final filteredSysVars = allSysVars.where((v) {
      if (query.isEmpty) return true;
      return v.name.toLowerCase().contains(query) || (v.description?.toLowerCase().contains(query) ?? false);
    }).toList();

    return Column(
      children: [
        // Action & Filter Bar
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _variableSearchController,
                  style: TextStyle(color: colors.textPrimary, fontSize: 12),
                  onChanged: (val) => setState(() => _variableSearchQuery = val),
                  decoration: InputDecoration(
                    hintText: 'Filter variables...',
                    hintStyle: TextStyle(color: colors.textTertiary, fontSize: 12),
                    prefixIcon: Icon(Icons.search, size: 16, color: colors.textSecondary),
                    suffixIcon: _variableSearchQuery.isNotEmpty
                        ? IconButton(
                            icon: Icon(Icons.clear, size: 16, color: colors.textTertiary),
                            onPressed: () {
                              _variableSearchController.clear();
                              setState(() => _variableSearchQuery = '');
                            },
                          )
                        : null,
                    filled: true,
                    fillColor: colors.surfaceSunken,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppSpacing.inputRadius),
                      borderSide: BorderSide(color: colors.border),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppSpacing.inputRadius),
                      borderSide: BorderSide(color: colors.border),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppSpacing.inputRadius),
                      borderSide: BorderSide(color: colors.primary, width: 1.5),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF9333EA),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  minimumSize: const Size(0, 36),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppSpacing.buttonRadius)),
                ),
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text('New', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                onPressed: () => _showAddEditVariableDialog(),
              ),
            ],
          ),
        ),

        // Variables Scrollable List
        Expanded(
          child: ListView(
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 10),
            children: [
              // SECTION 1: CUSTOM MISSION VARIABLES
              _buildVariableSectionHeader(
                icon: Icons.tune_rounded,
                title: 'MISSION VARIABLES',
                count: initVarEntries.length,
                color: const Color(0xFF9333EA),
                subtitle: 'Initial defaults configured for this mission',
                trailingAction: IconButton(
                  icon: const Icon(Icons.add_circle_outline, size: 18, color: Color(0xFF9333EA)),
                  tooltip: 'Add Mission Variable',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                  onPressed: () => _showAddEditVariableDialog(),
                ),
              ),
              if (initVarEntries.isEmpty)
                Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: colors.surfaceSunken,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: colors.border.withValues(alpha: 0.6)),
                  ),
                  child: Column(
                    children: [
                      Text(
                        'No custom variables defined yet.',
                        style: TextStyle(color: colors.textSecondary, fontSize: 11.5, fontWeight: FontWeight.w500),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 6),
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          foregroundColor: const Color(0xFF9333EA),
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        ),
                        icon: const Icon(Icons.add, size: 15),
                        label: const Text('Add Variable', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold)),
                        onPressed: () => _showAddEditVariableDialog(),
                      ),
                    ],
                  ),
                )
              else
                for (final entry in initVarEntries) _buildCustomVariableCard(entry),

              const SizedBox(height: 8),

              // SECTION 2: STEP OUTPUT VARIABLES
              _buildVariableSectionHeader(
                icon: Icons.alt_route_rounded,
                title: 'STEP OUTPUT VARIABLES',
                count: filteredNodeVars.length,
                color: const Color(0xFF0284C7),
                subtitle: 'Produced dynamically during execution',
              ),
              if (filteredNodeVars.isEmpty)
                Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: colors.surfaceSunken,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: colors.border.withValues(alpha: 0.6)),
                  ),
                  child: Column(
                    children: [
                      Text(
                        'No step variables detected in graph.',
                        style: TextStyle(color: colors.textSecondary, fontSize: 11.5, fontWeight: FontWeight.w500),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 6),
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: const Color(0xFF0284C7),
                          side: const BorderSide(color: Color(0xFF0284C7)),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        ),
                        icon: const Icon(Icons.add_rounded, size: 14),
                        label: const Text('Add "Remember a Value" Block', style: TextStyle(fontSize: 11)),
                        onPressed: () => _addNodeFromCatalog('set_variable'),
                      ),
                    ],
                  ),
                )
              else
                for (final v in filteredNodeVars) _buildNodeVariableCard(v),

              const SizedBox(height: 8),

              // SECTION 3: SYSTEM TELEMETRY VARIABLES
              _buildVariableSectionHeader(
                icon: Icons.sensors_rounded,
                title: 'SYSTEM TELEMETRY',
                count: filteredSysVars.length,
                color: const Color(0xFF16A34A),
                subtitle: 'Automatic live robot state variables',
              ),
              for (final v in filteredSysVars) _buildSystemVariableCard(v),

              const SizedBox(height: 14),

              // SECTION 4: USAGE TIPS CARD
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colors.surfaceElevated,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: colors.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.lightbulb_outline_rounded, size: 16, color: Color(0xFFEAB308)),
                        const SizedBox(width: 6),
                        Text(
                          'HOW TO USE VARIABLES',
                          style: TextStyle(color: colors.textPrimary, fontSize: 10.5, fontWeight: FontWeight.bold, letterSpacing: 0.6),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Wrap any variable name in curly braces to inject it into any field:\n'
                      '• Voice Speech: "Hello {guest_name}!"\n'
                      '• Screen Form: Room {target_room}\n'
                      '• Web URL: /status?batt={battery_pct}\n'
                      '• Condition: {battery_pct} < 20',
                      style: TextStyle(color: colors.textSecondary, fontSize: 11, height: 1.45),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildCustomVariableCard(MapEntry<String, dynamic> entry) {
    final key = entry.key;
    final val = entry.value;
    dynamic actualVal = val;
    String valType = 'string';
    String? desc;
    if (val is Map) {
      actualVal = val['value'] ?? val['default_value'] ?? '';
      valType = val['type']?.toString() ?? 'string';
      desc = val['description']?.toString();
    } else if (val is num) {
      valType = 'number';
    } else if (val is bool) {
      valType = 'boolean';
    }

    final purpleColor = colors.isDark ? const Color(0xFFC084FC) : const Color(0xFF9333EA);

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.surfaceElevated,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: purpleColor.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '{$key}',
                  style: TextStyle(
                    color: purpleColor,
                    fontSize: 12,
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: colors.surfaceSunken,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  valType.toUpperCase(),
                  style: TextStyle(color: colors.textTertiary, fontSize: 9.5, fontWeight: FontWeight.w700),
                ),
              ),
              const Spacer(),
              // Copy Button
              IconButton(
                icon: Icon(Icons.copy_rounded, size: 15, color: colors.textSecondary),
                tooltip: 'Copy {$key}',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                onPressed: () => _copyVariableToClipboard(key),
              ),
              // Edit Button
              IconButton(
                icon: Icon(Icons.edit_outlined, size: 15, color: colors.textSecondary),
                tooltip: 'Edit Variable',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                onPressed: () => _showAddEditVariableDialog(
                  initialKey: key,
                  initialValue: actualVal,
                  initialType: valType,
                  initialDesc: desc,
                ),
              ),
              // Delete Button
              IconButton(
                icon: Icon(Icons.delete_outline_rounded, size: 15, color: colors.danger),
                tooltip: 'Delete Variable',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                onPressed: () => _deleteVariable(key),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Text('Value: ', style: TextStyle(color: colors.textTertiary, fontSize: 11)),
              Expanded(
                child: Text(
                  '$actualVal',
                  style: TextStyle(color: colors.textPrimary, fontSize: 11.5, fontWeight: FontWeight.w600, fontFamily: 'monospace'),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          if (desc != null && desc.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(desc, style: TextStyle(color: colors.textSecondary, fontSize: 10.5, fontStyle: FontStyle.italic)),
          ],
        ],
      ),
    );
  }

  Widget _buildNodeVariableCard(AvailableVariable v) {
    final blueColor = colors.isDark ? const Color(0xFF38BDF8) : const Color(0xFF0284C7);

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.surfaceElevated,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: blueColor.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '{${v.name}}',
                  style: TextStyle(
                    color: blueColor,
                    fontSize: 12,
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              const Spacer(),
              // Copy Button
              IconButton(
                icon: Icon(Icons.copy_rounded, size: 15, color: colors.textSecondary),
                tooltip: 'Copy {${v.name}}',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                onPressed: () => _copyVariableToClipboard(v.name),
              ),
              // Focus Node on Canvas Button
              if (v.sourceNodeId != null)
                IconButton(
                  icon: Icon(Icons.filter_center_focus_rounded, size: 15, color: colors.primary),
                  tooltip: 'Focus step on canvas',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  onPressed: () => _focusNodeOnCanvas(v.sourceNodeId!),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Icon(Icons.account_tree_outlined, size: 13, color: colors.textTertiary),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  v.source,
                  style: TextStyle(color: colors.textSecondary, fontSize: 11),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSystemVariableCard(AvailableVariable v) {
    final greenColor = colors.isDark ? const Color(0xFF4ADE80) : const Color(0xFF16A34A);

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.surfaceElevated,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.border),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: greenColor.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '{${v.name}}',
                    style: TextStyle(
                      color: greenColor,
                      fontSize: 11.5,
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  v.description ?? v.source,
                  style: TextStyle(color: colors.textSecondary, fontSize: 10.5),
                ),
              ],
            ),
          ),
          IconButton(
            icon: Icon(Icons.copy_rounded, size: 15, color: colors.textSecondary),
            tooltip: 'Copy {${v.name}}',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            onPressed: () => _copyVariableToClipboard(v.name),
          ),
        ],
      ),
    );
  }

  Widget _buildVariableSectionHeader({
    required IconData icon,
    required String title,
    required int count,
    required Color color,
    required String subtitle,
    Widget? trailingAction,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 10, 4, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 6),
              Text(
                title,
                style: TextStyle(color: color, fontSize: 10.5, fontWeight: FontWeight.bold, letterSpacing: 0.7),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  '$count',
                  style: TextStyle(color: color, fontSize: 9.5, fontWeight: FontWeight.bold),
                ),
              ),
              const Spacer(),
              if (trailingAction != null) trailingAction,
            ],
          ),
          const SizedBox(height: 2),
          Text(
            subtitle,
            style: TextStyle(color: colors.textTertiary, fontSize: 10),
          ),
        ],
      ),
    );
  }

  void _showAddEditVariableDialog({
    String? initialKey,
    dynamic initialValue,
    String? initialType,
    String? initialDesc,
  }) {
    final keyController = TextEditingController(text: initialKey ?? '');
    final valController = TextEditingController(text: initialValue != null ? '$initialValue' : '');
    final descController = TextEditingController(text: initialDesc ?? '');
    String selectedType = initialType ?? (initialValue is num ? 'number' : (initialValue is bool ? 'boolean' : 'string'));

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) {
          final colors = AppColors.of(ctx);
          return AlertDialog(
            backgroundColor: colors.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppSpacing.cardRadius),
              side: BorderSide(color: colors.border),
            ),
            title: Row(
              children: [
                const Icon(Icons.data_object_rounded, color: Color(0xFF9333EA), size: 22),
                const SizedBox(width: 10),
                Text(
                  initialKey != null ? 'Edit Variable' : 'New Mission Variable',
                  style: TextStyle(color: colors.textPrimary, fontSize: 16, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            content: SizedBox(
              width: 380,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Variable Name (Key)',
                    style: TextStyle(color: colors.textSecondary, fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: keyController,
                    style: TextStyle(color: colors.textPrimary, fontSize: 13, fontFamily: 'monospace'),
                    decoration: InputDecoration(
                      hintText: 'e.g. guest_name, target_room, retry_count',
                      hintStyle: TextStyle(color: colors.textTertiary, fontSize: 12),
                      filled: true,
                      fillColor: colors.surfaceSunken,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(AppSpacing.inputRadius), borderSide: BorderSide(color: colors.border)),
                      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(AppSpacing.inputRadius), borderSide: BorderSide(color: colors.border)),
                      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(AppSpacing.inputRadius), borderSide: BorderSide(color: colors.primary, width: 1.5)),
                    ),
                  ),
                  const SizedBox(height: 14),

                  Text(
                    'Data Type',
                    style: TextStyle(color: colors.textSecondary, fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    decoration: BoxDecoration(
                      color: colors.surfaceSunken,
                      borderRadius: BorderRadius.circular(AppSpacing.inputRadius),
                      border: Border.all(color: colors.border),
                    ),
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<String>(
                        isExpanded: true,
                        value: selectedType,
                        dropdownColor: colors.surface,
                        style: TextStyle(color: colors.textPrimary, fontSize: 13),
                        items: const [
                          DropdownMenuItem(value: 'string', child: Text('Text (String)')),
                          DropdownMenuItem(value: 'number', child: Text('Number (Integer / Decimal)')),
                          DropdownMenuItem(value: 'boolean', child: Text('Boolean (True / False)')),
                        ],
                        onChanged: (val) {
                          if (val != null) {
                            setDlgState(() => selectedType = val);
                          }
                        },
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),

                  Text(
                    'Default / Initial Value',
                    style: TextStyle(color: colors.textSecondary, fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: valController,
                    keyboardType: selectedType == 'number' ? const TextInputType.numberWithOptions(decimal: true) : TextInputType.text,
                    style: TextStyle(color: colors.textPrimary, fontSize: 13),
                    decoration: InputDecoration(
                      hintText: selectedType == 'boolean' ? 'true or false' : (selectedType == 'number' ? '0' : 'Default text...'),
                      hintStyle: TextStyle(color: colors.textTertiary, fontSize: 12),
                      filled: true,
                      fillColor: colors.surfaceSunken,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(AppSpacing.inputRadius), borderSide: BorderSide(color: colors.border)),
                      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(AppSpacing.inputRadius), borderSide: BorderSide(color: colors.border)),
                      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(AppSpacing.inputRadius), borderSide: BorderSide(color: colors.primary, width: 1.5)),
                    ),
                  ),
                  const SizedBox(height: 14),

                  Text(
                    'Description / Note (Optional)',
                    style: TextStyle(color: colors.textSecondary, fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: descController,
                    style: TextStyle(color: colors.textPrimary, fontSize: 13),
                    decoration: InputDecoration(
                      hintText: 'What is this variable used for?',
                      hintStyle: TextStyle(color: colors.textTertiary, fontSize: 12),
                      filled: true,
                      fillColor: colors.surfaceSunken,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(AppSpacing.inputRadius), borderSide: BorderSide(color: colors.border)),
                      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(AppSpacing.inputRadius), borderSide: BorderSide(color: colors.border)),
                      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(AppSpacing.inputRadius), borderSide: BorderSide(color: colors.primary, width: 1.5)),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text('Cancel', style: TextStyle(color: colors.textSecondary)),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF9333EA),
                  foregroundColor: Colors.white,
                ),
                onPressed: () {
                  final key = keyController.text.trim().replaceAll(RegExp(r'[^a-zA-Z0-9_]'), '_');
                  if (key.isEmpty) return;

                  final rawVal = valController.text.trim();
                  dynamic parsedVal = rawVal;
                  if (selectedType == 'number') {
                    parsedVal = num.tryParse(rawVal) ?? 0;
                  } else if (selectedType == 'boolean') {
                    parsedVal = rawVal.toLowerCase() == 'true';
                  }

                  final vars = Map<String, dynamic>.from(_graph.initialVariables);
                  if (initialKey != null && initialKey != key) {
                    vars.remove(initialKey);
                  }
                  vars[key] = {
                    'value': parsedVal,
                    'type': selectedType,
                    'description': descController.text.trim(),
                  };

                  setState(() {
                    _graph.initialVariables = vars;
                  });
                  Navigator.of(ctx).pop();
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text('Variable {$key} saved'),
                      backgroundColor: colors.success,
                      duration: const Duration(seconds: 2),
                      behavior: SnackBarBehavior.floating,
                    ),
                  );
                },
                child: const Text('Save Variable'),
              ),
            ],
          );
        },
      ),
    );
  }

  void _copyVariableToClipboard(String varName) {
    Clipboard.setData(ClipboardData(text: '{$varName}'));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Copied {$varName} to clipboard!'),
        backgroundColor: colors.success,
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  void _deleteVariable(String key) {
    showDialog(
      context: context,
      builder: (ctx) {
        final colors = AppColors.of(ctx);
        return AlertDialog(
          backgroundColor: colors.surface,
          title: Text('Delete Variable?', style: TextStyle(color: colors.textPrimary, fontSize: 16)),
          content: Text('Are you sure you want to delete variable "{$key}"? Steps referencing this variable might fail.', style: TextStyle(color: colors.textSecondary)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('Cancel', style: TextStyle(color: colors.textSecondary)),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: colors.danger),
              onPressed: () {
                Navigator.of(ctx).pop();
                final vars = Map<String, dynamic>.from(_graph.initialVariables);
                vars.remove(key);
                setState(() {
                  _graph.initialVariables = vars;
                });
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Variable {$key} removed'), backgroundColor: colors.danger),
                );
              },
              child: const Text('Delete'),
            ),
          ],
        );
      },
    );
  }

  void _focusNodeOnCanvas(String nodeId) {
    final target = _graph.nodes.where((n) => n.id == nodeId).firstOrNull;
    if (target != null) {
      setState(() {
        _selectedNode = target;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Focused on "${target.label.isNotEmpty ? target.label : target.id}"'),
          duration: const Duration(seconds: 1),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Widget _buildRightSidebar(GraphNode? selectedNode) {
    final colors = AppColors.of(context);
    return Material(
      color: colors.surface,
      child: Container(
        width: 320,
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: colors.border, width: 1.0)),
        ),
        child: selectedNode != null
            ? Column(
                children: [
                  Expanded(
                    child: MissionNodeInspector(
                      node: selectedNode,
                      graph: _graph,
                      onChanged: () => setState(() {}),
                      onDelete: () => _deleteNode(selectedNode),
                      availableMissions: _availableMissions,
                      api: _api,
                      ros2: context.read<ConnectionProvider>().ros2,
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: colors.surfaceSunken,
                      border: Border(top: BorderSide(color: colors.border)),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: colors.danger,
                              side: BorderSide(color: colors.danger),
                              minimumSize: const Size(0, 36),
                              padding: const EdgeInsets.symmetric(horizontal: 10),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppSpacing.buttonRadius)),
                            ),
                            icon: const Icon(Icons.delete_outline, size: 16),
                            label: const Text('Delete Node', style: TextStyle(fontSize: 12)),
                            onPressed: () => _deleteNode(selectedNode),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton(
                          tooltip: 'Set as Entrypoint',
                          icon: Icon(
                            _graph.entrypoint == selectedNode.id ? Icons.flag : Icons.outlined_flag,
                            color: colors.primary,
                          ),
                          onPressed: () {
                            setState(() {
                              _graph.entrypoint = selectedNode.id;
                            });
                          },
                        ),
                      ],
                    ),
                  ),
                ],
              )
            : (_selectedEdge != null ? _buildEdgeInspector(_selectedEdge!) : _buildGraphOverview()),
      ),
    );
  }

  Widget _buildEdgeInspector(GraphEdge edge) {
    final colors = AppColors.of(context);
    final fromNode = _graph.nodes.firstWhere(
      (n) => n.id == edge.fromNode,
      orElse: () => GraphNode(id: edge.fromNode, type: 'unknown', position: Offset.zero),
    );
    final toNode = _graph.nodes.firstWhere(
      (n) => n.id == edge.toNode,
      orElse: () => GraphNode(id: edge.toNode, type: 'unknown', position: Offset.zero),
    );
    final fromName = fromNode.label.isNotEmpty ? fromNode.label : fromNode.id;
    final toName = toNode.label.isNotEmpty ? toNode.label : toNode.id;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.alt_route, size: 20, color: colors.primary),
              const SizedBox(width: 8),
              Text(
                'Connection Line',
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const Spacer(),
              IconButton(
                icon: Icon(Icons.close, size: 18, color: colors.textSecondary),
                tooltip: 'Deselect line',
                onPressed: () => setState(() => _selectedEdge = null),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: colors.surfaceSunken,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: colors.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'SOURCE STEP (OUT)',
                  style: TextStyle(color: colors.textSecondary, fontSize: 10, fontWeight: FontWeight.bold, letterSpacing: 0.5),
                ),
                const SizedBox(height: 4),
                Text(
                  fromName,
                  style: TextStyle(color: colors.textPrimary, fontSize: 13, fontWeight: FontWeight.w600),
                ),
                Text(
                  'Port: ${edge.fromPort}',
                  style: TextStyle(color: colors.primary, fontSize: 11),
                ),
                const SizedBox(height: 12),
                Center(
                  child: Icon(Icons.south, size: 18, color: colors.textSecondary),
                ),
                const SizedBox(height: 12),
                Text(
                  'TARGET STEP (IN)',
                  style: TextStyle(color: colors.textSecondary, fontSize: 10, fontWeight: FontWeight.bold, letterSpacing: 0.5),
                ),
                const SizedBox(height: 4),
                Text(
                  toName,
                  style: TextStyle(color: colors.textPrimary, fontSize: 13, fontWeight: FontWeight.w600),
                ),
                Text(
                  'Port: ${edge.toPort}',
                  style: TextStyle(color: colors.success, fontSize: 11),
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),
          if (!_running)
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: colors.danger,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppSpacing.buttonRadius)),
                ),
                icon: const Icon(Icons.delete_forever, size: 18),
                label: const Text('Delete Connection Line'),
                onPressed: () {
                  setState(() {
                    _graph.edges.remove(edge);
                    _selectedEdge = null;
                  });
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildGraphOverview() {
    final colors = AppColors.of(context);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('MISSION OVERVIEW', style: TextStyle(color: colors.textSecondary, fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 0.6)),
          const SizedBox(height: 16),

          _buildStatCard('Total Nodes', '${_graph.nodes.length}', Icons.grid_view),
          const SizedBox(height: 8),
          _buildStatCard('Total Connections', '${_graph.edges.length}', Icons.alt_route),
          const SizedBox(height: 16),

          Text('Entrypoint Node', style: TextStyle(color: colors.textSecondary, fontSize: 12, fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          Builder(
            builder: (context) {
              final nodeIds = _graph.nodes.map((n) => n.id).toSet();
              final validEntrypoint = nodeIds.contains(_graph.entrypoint)
                  ? _graph.entrypoint
                  : (_graph.nodes.isNotEmpty ? _graph.nodes.first.id : null);
              if (_graph.entrypoint != validEntrypoint && validEntrypoint != null) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && _graph.entrypoint != validEntrypoint) {
                    setState(() => _graph.entrypoint = validEntrypoint);
                  }
                });
              }

              return DropdownButtonFormField<String>(
                key: ValueKey('entrypoint_${validEntrypoint}_${_graph.nodes.length}'),
                isExpanded: true,
                initialValue: validEntrypoint,
                dropdownColor: colors.surface,
                style: TextStyle(color: colors.textPrimary, fontSize: 13, fontWeight: FontWeight.w500),
                decoration: InputDecoration(
                  filled: true,
                  fillColor: colors.surfaceSunken,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(AppSpacing.inputRadius), borderSide: BorderSide(color: colors.border)),
                  enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(AppSpacing.inputRadius), borderSide: BorderSide(color: colors.border)),
                  focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(AppSpacing.inputRadius), borderSide: BorderSide(color: colors.primary, width: 1.5)),
                ),
                hint: Text('No entrypoint selected', style: TextStyle(color: colors.textSecondary, fontSize: 12)),
                items: [
                  for (final n in _graph.nodes)
                    DropdownMenuItem(
                      value: n.id,
                      child: Text(
                        '${n.label} (${n.id})',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (v) => setState(() => _graph.entrypoint = v),
              );
            },
          ),
          const SizedBox(height: 20),

          Divider(color: colors.border),
          const SizedBox(height: 10),
          Text('TIPS', style: TextStyle(color: colors.textSecondary, fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 0.6)),
          const SizedBox(height: 8),
          Text(
            '• Drag from any output port circle to an input port circle to create a connection wire.\n'
            '• Click on any connection wire to delete it.\n'
            '• Pan the canvas using mouse drag or scroll wheel.\n'
            '• Use the Node Library on the left to add new action blocks.',
            style: TextStyle(color: colors.textSecondary, fontSize: 12, height: 1.4),
          ),
        ],
      ),
    );
  }

  Widget _buildStatCard(String label, String value, IconData icon) {
    final colors = AppColors.of(context);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colors.surfaceSunken,
        borderRadius: BorderRadius.circular(AppSpacing.inputRadius),
        border: Border.all(color: colors.border),
      ),
      child: Row(
        children: [
          Icon(icon, size: 20, color: colors.primary),
          const SizedBox(width: 12),
          Text(label, style: TextStyle(color: colors.textSecondary, fontSize: 12)),
          const Spacer(),
          Text(value, style: TextStyle(color: colors.textPrimary, fontWeight: FontWeight.bold, fontSize: 16)),
        ],
      ),
    );
  }
}

class _PaletteItem {
  const _PaletteItem(this.type, this.title, this.subtitle, this.icon, this.color);
  final String type;
  final String title;
  final String subtitle;
  final IconData icon;
  final Color color;
}
