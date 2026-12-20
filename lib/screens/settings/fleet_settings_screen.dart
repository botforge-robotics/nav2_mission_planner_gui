import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../models/fleet_models.dart';
import '../../providers/connection_provider.dart';
import '../../providers/fleet_provider.dart';
import '../../services/sdk_api_service.dart';
import '../../theme/app_theme.dart';
import '../../widgets/app_shell/app_shell.dart';
import '../../widgets/fleet/add_fleet_robot_dialog.dart';
import '../../widgets/fleet/dispatch_fleet_task_dialog.dart';

class FleetSettingsScreen extends StatefulWidget {
  const FleetSettingsScreen({super.key, this.fromStartup = false});

  final bool fromStartup;

  @override
  State<FleetSettingsScreen> createState() => _FleetSettingsScreenState();
}

class _FleetSettingsScreenState extends State<FleetSettingsScreen> {
  final _hostController = TextEditingController(text: 'localhost');
  final _portController = TextEditingController(text: '80');
  final _userController = TextEditingController(text: 'admin');
  final _passController = TextEditingController(text: 'navpro-admin');
  bool _obscurePassword = true;
  bool _isConnecting = false;
  List<Map<String, dynamic>> _buildingDocks = [];
  bool _docksLoaded = false;
  List<Map<String, dynamic>> _devices = [];
  bool _devicesLoaded = false;

  @override
  void initState() {
    super.initState();
    final fleet = context.read<FleetProvider>();
    _hostController.text = (fleet.fleetServerHost != null && fleet.fleetServerHost!.isNotEmpty)
        ? fleet.fleetServerHost!
        : 'localhost';
    _portController.text = fleet.fleetServerPort.toString();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadBuildingDocks();
      _loadDevices();
    });
  }

  Future<void> _loadDevices() async {
    final fleet = context.read<FleetProvider>();
    if (!fleet.isFleetMode || fleet.api == null || !fleet.isAuthenticated) return;
    try {
      final list = await fleet.api!.getDevices();
      if (mounted) {
        setState(() {
          _devices = list;
          _devicesLoaded = true;
        });
      }
    } catch (_) {}
  }

  Future<void> _loadBuildingDocks() async {
    final fleet = context.read<FleetProvider>();
    if (!fleet.isFleetMode || fleet.api == null || !fleet.isAuthenticated) return;
    try {
      final buildings = await fleet.api!.getBuildings();
      if (buildings.isEmpty) return;
      final graph = await fleet.api!.getBuildingGraph(buildings.first['id'] as String);
      final raw = graph['waypoints'] as List? ?? const [];
      final docks = <Map<String, dynamic>>[];
      for (final item in raw) {
        if (item is! Map) continue;
        final w = Map<String, dynamic>.from(item);
        final name = (w['name'] ?? '').toString();
        final lower = name.toLowerCase();
        final isCharger = w['is_charger'] == true ||
            w['isCharger'] == true ||
            lower.contains('dock') ||
            lower.contains('charge');
        if (!isCharger) continue;
        docks.add({
          'name': name,
          'dockName': (w['dock_name'] ?? w['dockName'])?.toString(),
          'levelName': (w['levelName'] ?? w['level_name'] ?? w['level'] ?? 'L1').toString(),
          'x': (w['x'] as num?)?.toDouble() ?? 0.0,
          'y': (w['y'] as num?)?.toDouble() ?? 0.0,
        });
      }
      if (mounted) {
        setState(() {
          _buildingDocks = docks;
          _docksLoaded = true;
        });
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _hostController.dispose();
    _portController.dispose();
    _userController.dispose();
    _passController.dispose();
    super.dispose();
  }

  Future<void> _connectAndLogin() async {
    final host = _hostController.text.trim();
    final port = int.tryParse(_portController.text.trim()) ?? 80;
    final user = _userController.text.trim();
    final pass = _passController.text.trim();
    final fleet = context.read<FleetProvider>();

    setState(() => _isConnecting = true);
    fleet.setFleetMode(true, host: host, port: port);

    final ok = await fleet.login(user, pass);
    if (!mounted) return;
    setState(() => _isConnecting = false);

    if (ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Connected & signed in to Fleet Server at $host:$port'),
          backgroundColor: Colors.green,
        ),
      );
      if (widget.fromStartup) {
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(builder: (_) => const AppShell()),
        );
      }
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(fleet.error ?? 'Failed to sign in to $host:$port'),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  Widget _buildConnectionForm(FleetProvider fleet) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(
              Icons.hub_rounded,
              size: 26,
              color: fleet.isAuthenticated ? Colors.green : AppColors.primary,
            ),
            const SizedBox(width: 10),
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Fleet Server Connection',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17),
                  ),
                  Text(
                    'Enter Fleet Server host/IP and credentials to connect',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ],
              ),
            ),
            if (fleet.isAuthenticated)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.green.shade50,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.green.shade200),
                ),
                child: const Text(
                  'SIGNED IN',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                    color: Colors.green,
                  ),
                ),
              ),
          ],
        ),
        const Divider(height: 24),
        if (fleet.isAuthenticated) ...[
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.green.shade50,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.green.shade200),
            ),
            child: Row(
              children: [
                const Icon(Icons.check_circle_rounded, color: Colors.green, size: 22),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Connected to Fleet Server',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Colors.green),
                      ),
                      Text(
                        '${fleet.fleetServerHost ?? _hostController.text}:${fleet.fleetServerPort}',
                        style: TextStyle(fontSize: 12, color: Colors.green.shade800),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            height: 46,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                side: BorderSide(color: Colors.red.shade300),
              ),
              onPressed: () {
                fleet.setFleetMode(false, token: '');
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Signed out of Fleet Server')),
                );
                Navigator.of(context).pushAndRemoveUntil(
                  MaterialPageRoute(
                    builder: (_) => const FleetSettingsScreen(fromStartup: true),
                  ),
                  (_) => false,
                );
              },
              icon: const Icon(Icons.logout_rounded, color: Colors.red),
              label: const Text(
                'Sign Out',
                style: TextStyle(color: Colors.red, fontWeight: FontWeight.bold),
              ),
            ),
          ),
        ] else ...[
          TextField(
            controller: _hostController,
            decoration: const InputDecoration(
              labelText: 'Fleet Server IP / Hostname',
              hintText: 'e.g. 192.168.1.100 or localhost',
              prefixIcon: Icon(Icons.dns_rounded),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _portController,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: 'Port',
              hintText: '80',
              prefixIcon: Icon(Icons.numbers_rounded),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _userController,
            decoration: const InputDecoration(
              labelText: 'User ID',
              hintText: 'admin',
              prefixIcon: Icon(Icons.person_rounded),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _passController,
            obscureText: _obscurePassword,
            onSubmitted: (_) => _isConnecting ? null : _connectAndLogin(),
            decoration: InputDecoration(
              labelText: 'Password',
              hintText: 'navpro-admin',
              prefixIcon: const Icon(Icons.lock_rounded),
              suffixIcon: IconButton(
                icon: Icon(
                  _obscurePassword ? Icons.visibility_rounded : Icons.visibility_off_rounded,
                ),
                onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
              ),
            ),
          ),
          const SizedBox(height: 20),
          SizedBox(
            height: 46,
            child: ElevatedButton.icon(
              onPressed: _isConnecting ? null : _connectAndLogin,
              icon: _isConnecting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : Icon(widget.fromStartup
                      ? Icons.rocket_launch_rounded
                      : Icons.login_rounded),
              label: Text(
                _isConnecting
                    ? 'Connecting…'
                    : (widget.fromStartup
                        ? 'Connect & Open Dashboard'
                        : 'Connect & Sign In'),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildStartupHeroShowcase(bool compact) {
    return Container(
      padding: EdgeInsets.all(compact ? 24 : 36),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF0F172A), Color(0xFF1E293B), Color(0xFF0F3460)],
        ),
        borderRadius: compact
            ? const BorderRadius.vertical(top: Radius.circular(20))
            : const BorderRadius.horizontal(left: Radius.circular(20)),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Image.asset(
            'assets/botforgeWhite-V.png',
            height: 30,
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const SizedBox.shrink(),
          ),
          SizedBox(height: compact ? 16 : 28),
          Center(
            child: Stack(
              alignment: Alignment.center,
              children: [
                Container(
                  width: compact ? 150 : 210,
                  height: compact ? 150 : 210,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [
                        Colors.cyanAccent.withValues(alpha: 0.22),
                        Colors.blue.withValues(alpha: 0.05),
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
                Image.asset(
                  'assets/robot_photo.png',
                  height: compact ? 140 : 195,
                  fit: BoxFit.contain,
                ),
                Positioned(
                  right: 0,
                  bottom: 0,
                  child: Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.white.withValues(alpha: 0.2)),
                    ),
                    child: Image.asset(
                      'assets/desktopDock.png',
                      height: compact ? 40 : 54,
                      fit: BoxFit.contain,
                    ),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(height: compact ? 16 : 28),
          const Text(
            'NavPro Mini Fleet',
            style: TextStyle(
              color: Colors.white,
              fontSize: 24,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.4,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Multi-floor autonomous fleet orchestration, SLAM mapping, traffic lanes, and live telemetry.',
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.78),
              fontSize: 13,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _featurePill(Icons.layers_rounded, 'Multi-Floor RMF'),
              _featurePill(Icons.ev_station_rounded, 'Auto-Docking'),
              _featurePill(Icons.sensors_rounded, 'Live Telemetry'),
            ],
          ),
        ],
      ),
    );
  }

  Widget _featurePill(IconData icon, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white.withValues(alpha: 0.18)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: Colors.cyanAccent),
          const SizedBox(width: 5),
          Text(
            label,
            style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<FleetProvider>(
      builder: (context, fleet, _) {
        if (widget.fromStartup) {
          final wide = MediaQuery.sizeOf(context).width >= 820;
          return Scaffold(
            body: Stack(
              fit: StackFit.expand,
              children: [
                Container(
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xFF090D16), Color(0xFF131C2E), Color(0xFF0B192C)],
                    ),
                  ),
                ),
                Positioned(
                  right: -60,
                  bottom: -40,
                  child: IgnorePointer(
                    child: Opacity(
                      opacity: 0.08,
                      child: Image.asset(
                        'assets/robot_photo.png',
                        height: 440,
                        fit: BoxFit.contain,
                      ),
                    ),
                  ),
                ),
                SafeArea(
                  child: Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(24),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: wide ? 920 : 480),
                        child: Material(
                          elevation: 18,
                          shadowColor: Colors.black54,
                          borderRadius: BorderRadius.circular(20),
                          clipBehavior: Clip.antiAlias,
                          color: Theme.of(context).cardColor,
                          child: wide
                              ? IntrinsicHeight(
                                  child: Row(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: [
                                      Expanded(flex: 5, child: _buildStartupHeroShowcase(false)),
                                      Expanded(
                                        flex: 6,
                                        child: Padding(
                                          padding: const EdgeInsets.all(32),
                                          child: Center(child: _buildConnectionForm(fleet)),
                                        ),
                                      ),
                                    ],
                                  ),
                                )
                              : Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    _buildStartupHeroShowcase(true),
                                    Padding(
                                      padding: const EdgeInsets.all(24),
                                      child: _buildConnectionForm(fleet),
                                    ),
                                  ],
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        return Scaffold(
          appBar: AppBar(
            title: const Text('NavPro Mini Fleet Management'),
            actions: [
              IconButton(
                icon: const Icon(Icons.refresh),
                tooltip: 'Refresh Fleet',
                onPressed: fleet.isFleetMode ? fleet.refreshFleet : null,
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.all(AppSpacing.lg),
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: _buildConnectionForm(fleet),
                ),
              ),

              const SizedBox(height: 20),

              if (fleet.isFleetMode) ...[
                if (fleet.error != null)
                  Card(
                    color: Colors.red.shade50,
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Row(
                        children: [
                          const Icon(Icons.error_outline, color: Colors.red),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Fleet Error: ${fleet.error}',
                              style: const TextStyle(color: Colors.red, fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                const SizedBox(height: 12),
                const Text(
                  'Active Fleet Overview',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: _buildMetricCard(
                        'Total Robots',
                        '${fleet.robots.length}',
                        Icons.smart_toy_rounded,
                        Colors.blue,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _buildMetricCard(
                        'Building Levels',
                        '${fleet.levels.length}',
                        Icons.layers_rounded,
                        Colors.orange,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _buildMetricCard(
                        'Active Tasks',
                        '${fleet.activeMissions.length}',
                        Icons.alt_route_rounded,
                        Colors.green,
                      ),
                    ),
                  ],
                ),

                const SizedBox(height: 20),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Connected Robots',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                    ),
                    FilledButton.icon(
                      onPressed: () => AddFleetRobotDialog.show(context),
                      icon: const Icon(Icons.add_rounded, size: 16),
                      label: const Text('Add Robot'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (fleet.robots.isEmpty)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        children: [
                          const Icon(Icons.smart_toy_outlined, size: 36, color: Colors.grey),
                          const SizedBox(height: 8),
                          const Text('No robots found on Fleet Server.'),
                          const SizedBox(height: 12),
                          OutlinedButton.icon(
                            onPressed: () => AddFleetRobotDialog.show(context),
                            icon: const Icon(Icons.add),
                            label: const Text('Register a Robot Now'),
                          ),
                        ],
                      ),
                    ),
                  )
                else
                  ...fleet.robots.map((r) => _buildRobotTile(context, fleet, r)),

                const SizedBox(height: 24),
                _buildDocksSection(context, fleet),

                const SizedBox(height: 24),
                _buildLiftsSection(context, fleet),

                const SizedBox(height: 24),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Fleet Tasks & Workflows',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: () => DispatchFleetTaskDialog.show(context),
                      icon: const Icon(Icons.alt_route_rounded, size: 16),
                      label: const Text('Dispatch Task'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (fleet.activeMissions.isEmpty)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Center(
                        child: Column(
                          children: [
                            const Text('No active fleet tasks running.'),
                            const SizedBox(height: 8),
                            OutlinedButton.icon(
                              onPressed: () => DispatchFleetTaskDialog.show(context),
                              icon: const Icon(Icons.send_rounded, size: 16),
                              label: const Text('Dispatch Open-RMF Task'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                else
                  ...fleet.activeMissions.map((t) => _buildTaskTile(context, fleet, t)),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildMetricCard(String title, String value, IconData icon, Color color) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
        child: Column(
          children: [
            Icon(icon, color: color, size: 24),
            const SizedBox(height: 6),
            Text(value, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
            const SizedBox(height: 2),
            Text(title, style: const TextStyle(fontSize: 11, color: Colors.grey)),
          ],
        ),
      ),
    );
  }

  Widget _buildRobotTile(BuildContext context, FleetProvider fleet, FleetRobotInfo robot) {
    final isSelected = fleet.selectedRobotId == robot.id;
    return Card(
      elevation: isSelected ? 2 : 1,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: isSelected ? const BorderSide(color: Colors.blue, width: 2) : BorderSide.none,
      ),
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: robot.isPending
              ? Colors.amber.shade100
              : (robot.isOnline ? Colors.green.shade100 : Colors.grey.shade200),
          child: Icon(
            Icons.smart_toy_rounded,
            color: robot.isPending
                ? Colors.amber.shade800
                : (robot.isOnline ? Colors.green.shade800 : Colors.grey.shade600),
          ),
        ),
        title: Row(
          children: [
            Text(robot.name, style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: robot.isPending
                    ? Colors.amber.shade100
                    : (robot.isOnline ? Colors.green.shade100 : Colors.grey.shade200),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                robot.isPending
                    ? 'PENDING'
                    : (robot.isOnline ? 'ONLINE' : 'OFFLINE'),
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  color: robot.isPending
                      ? Colors.amber.shade900
                      : (robot.isOnline ? Colors.green.shade900 : Colors.grey.shade700),
                ),
              ),
            ),
          ],
        ),
        subtitle: Text(
          'Level: ${robot.levelName ?? robot.levelId ?? 'Unassigned'} • Charger: ${robot.dockWaypoint ?? 'None'} • Mode: ${robot.navMode ?? 'OFFLINE'}',
          style: const TextStyle(fontSize: 11),
        ),
        trailing: robot.isPending
            ? ElevatedButton(
                onPressed: () => _showCommissionDialog(context, fleet, robot),
                style: ElevatedButton.styleFrom(backgroundColor: Colors.blue),
                child: const Text('Commission', style: TextStyle(color: Colors.white, fontSize: 12)),
              )
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    icon: const Icon(Icons.ev_station_rounded, color: Colors.amber),
                    tooltip: 'Send ${robot.name} to Dock',
                    onPressed: () async {
                      final dockWp = robot.dockWaypoint?.trim();
                      if (dockWp == null || dockWp.isEmpty) {
                        DispatchFleetTaskDialog.show(
                          context,
                          initialCategory: 'dock',
                          initialRobotId: robot.id,
                        );
                        return;
                      }
                      try {
                        await fleet.dispatchRmfTask(
                          category: 'patrol',
                          description: {
                            'places': [dockWp],
                            'rounds': 1,
                          },
                          fleetName: robot.fleet ??
                              (fleet.fleets.isNotEmpty
                                  ? fleet.fleets.first.name
                                  : 'navpromini'),
                          robotName: robot.name,
                        );
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('Sending ${robot.name} to $dockWp')),
                          );
                        }
                      } catch (e) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('Dock dispatch failed: $e')),
                          );
                        }
                      }
                    },
                  ),
                  IconButton(
                    icon: const Icon(Icons.settings_outlined),
                    onPressed: () => _showRobotDetailsSheet(context, fleet, robot),
                  ),
                ],
              ),
        onTap: () {
          fleet.selectRobot(robot.id);
        },
      ),
    );
  }

  Widget _buildLiftsSection(BuildContext context, FleetProvider fleet) {
    if (!_devicesLoaded && fleet.isAuthenticated) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadDevices());
    }
    final devices = _devices.where((d) => d['type'] == 'lift' || d['type'] == 'door').toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Text(
              'Lifts & Doors Configuration',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
            ),
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                IconButton(
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  tooltip: 'Refresh lifts & doors',
                  onPressed: _loadDevices,
                ),
                FilledButton.tonalIcon(
                  onPressed: () => _showLinkDeviceDialog(context, fleet, defaultType: 'lift'),
                  icon: const Icon(Icons.elevator_rounded, size: 16),
                  label: const Text('Add Lift'),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: () => _showLinkDeviceDialog(context, fleet, defaultType: 'door'),
                  icon: const Icon(Icons.sensor_door_outlined, size: 16),
                  label: const Text('Add Door'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (devices.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'No lifts or doors configured yet. Add an RMF or physical HTTP/MQTT lift or door here; live controls appear beside Task Overview on the Dashboard.',
                style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
              ),
            ),
          )
        else
          ...devices.map((dev) {
            final id = dev['id']?.toString() ?? '';
            final name = dev['name']?.toString() ?? 'Device';
            final type = dev['type']?.toString() ?? 'lift';
            final isLift = type == 'lift';
            final cfg = dev['config'] is Map ? Map<String, dynamic>.from(dev['config'] as Map) : <String, dynamic>{};
            final transport = (cfg['transport'] ?? 'rmf-only').toString();
            final endpoint = (cfg['endpointUrl'] ?? cfg['brokerUrl'] ?? '').toString();
            final autoCloseSec = (cfg['doorCloseTimeoutSec'] as num?)?.toDouble();

            return Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                leading: CircleAvatar(
                  backgroundColor: isLift ? const Color(0xFFE0F2FE) : const Color(0xFFFEF3C7),
                  child: Icon(
                    isLift ? Icons.elevator_rounded : Icons.sensor_door_outlined,
                    color: isLift ? const Color(0xFF0284C7) : const Color(0xFFD97706),
                  ),
                ),
                title: Row(
                  children: [
                    Text(name, style: const TextStyle(fontWeight: FontWeight.w700)),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.blueGrey.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(type.toUpperCase(), style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w600)),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.blue.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(transport.toUpperCase(), style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w600)),
                    ),
                  ],
                ),
                subtitle: Text(
                  '${endpoint.isNotEmpty ? endpoint : 'RMF internal / simulated'}'
                  '${autoCloseSec != null ? ' • Auto-close: ${autoCloseSec == 0 ? 'Off' : '${autoCloseSec.toStringAsFixed(0)}s'}' : ''}',
                  style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.tune_rounded, size: 18),
                      tooltip: 'Configure hardware',
                      onPressed: () => _showLinkDeviceDialog(context, fleet, existing: dev),
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline, size: 18, color: Colors.redAccent),
                      tooltip: 'Delete',
                      onPressed: () async {
                        await fleet.api?.deleteDevice(id);
                        await _loadDevices();
                      },
                    ),
                  ],
                ),
              ),
            );
          }),
      ],
    );
  }

  Future<void> _showLinkDeviceDialog(
    BuildContext context,
    FleetProvider fleet, {
    String defaultType = 'lift',
    Map<String, dynamic>? existing,
  }) async {
    final cfg = existing?['config'] is Map
        ? Map<String, dynamic>.from(existing!['config'] as Map)
        : <String, dynamic>{};
    String deviceType = existing?['type']?.toString() ?? defaultType;
    final isLift = deviceType == 'lift';
    final nameCtrl = TextEditingController(
      text: existing?['name']?.toString() ?? (isLift ? 'lift_E1' : 'door_1'),
    );
    final endpointCtrl = TextEditingController(text: cfg['endpointUrl']?.toString() ?? '');
    final openPathCtrl = TextEditingController(text: cfg['openPath']?.toString() ?? '/open');
    final closePathCtrl = TextEditingController(text: cfg['closePath']?.toString() ?? '/close');
    final authCtrl = TextEditingController(text: cfg['authHeader']?.toString() ?? '');
    final brokerCtrl = TextEditingController(text: cfg['brokerUrl']?.toString() ?? 'mqtt://localhost:1883');
    final topicCmdCtrl = TextEditingController(
      text: cfg['topicCmd']?.toString() ?? (isLift ? 'lifts/lift_E1/cmd' : 'doors/door_1/cmd'),
    );
    final topicStateCtrl = TextEditingController(
      text: cfg['topicState']?.toString() ?? (isLift ? 'lifts/lift_E1/state' : 'doors/door_1/state'),
    );
    final timeoutCtrl = TextEditingController(
      text: (cfg['doorCloseTimeoutSec'] as num?)?.toString() ?? '8',
    );
    String transport = (cfg['transport']?.toString().isNotEmpty == true)
        ? cfg['transport'].toString()
        : 'rmf-only';

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text(existing == null
              ? 'Add / Link Physical ${deviceType == 'lift' ? 'Lift' : 'Door'}'
              : 'Configure ${existing['name']}'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (existing == null) ...[
                  DropdownButtonFormField<String>(
                    initialValue: deviceType,
                    decoration: const InputDecoration(labelText: 'Device Type'),
                    items: const [
                      DropdownMenuItem(value: 'lift', child: Text('Lift / Elevator')),
                      DropdownMenuItem(value: 'door', child: Text('Automated Door')),
                    ],
                    onChanged: (v) {
                      if (v != null) setDlg(() => deviceType = v);
                    },
                  ),
                  const SizedBox(height: 10),
                ],
                TextField(
                  controller: nameCtrl,
                  decoration: InputDecoration(
                    labelText: deviceType == 'lift'
                        ? 'Lift Name (must match RMF site lift name)'
                        : 'Door Name (must match RMF site door name)',
                    hintText: deviceType == 'lift' ? 'e.g. lift_E1' : 'e.g. door_1',
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: transport,
                  decoration: const InputDecoration(labelText: 'Hardware Transport'),
                  items: const [
                    DropdownMenuItem(value: 'rmf-only', child: Text('RMF Only (Simulated / Internal)')),
                    DropdownMenuItem(value: 'http', child: Text('Physical Hardware via HTTP REST')),
                    DropdownMenuItem(value: 'mqtt', child: Text('Physical Hardware via MQTT')),
                  ],
                  onChanged: (v) {
                    if (v != null) setDlg(() => transport = v);
                  },
                ),
                if (transport == 'http') ...[
                  const SizedBox(height: 10),
                  TextField(
                    controller: endpointCtrl,
                    decoration: const InputDecoration(labelText: 'HTTP Base URL', hintText: 'http://192.168.1.50:8080'),
                  ),
                  const SizedBox(height: 8),
                  TextField(controller: openPathCtrl, decoration: const InputDecoration(labelText: 'Open / Call Path')),
                  const SizedBox(height: 8),
                  TextField(controller: closePathCtrl, decoration: const InputDecoration(labelText: 'Close Path')),
                  const SizedBox(height: 8),
                  TextField(controller: authCtrl, decoration: const InputDecoration(labelText: 'Auth Header (optional)')),
                ],
                if (transport == 'mqtt') ...[
                  const SizedBox(height: 10),
                  TextField(controller: brokerCtrl, decoration: const InputDecoration(labelText: 'MQTT Broker URL')),
                  const SizedBox(height: 8),
                  TextField(controller: topicCmdCtrl, decoration: const InputDecoration(labelText: 'Command Topic')),
                  const SizedBox(height: 8),
                  TextField(controller: topicStateCtrl, decoration: const InputDecoration(labelText: 'State Topic')),
                ],
                const SizedBox(height: 10),
                TextField(
                  controller: timeoutCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Door Auto-Close Timeout (seconds)',
                    hintText: '8 (0 = stay open)',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            ElevatedButton(
              onPressed: () async {
                final devName = nameCtrl.text.trim();
                if (devName.isEmpty) return;
                Navigator.pop(ctx);
                await fleet.api?.linkDeviceHardware(
                  name: devName,
                  type: deviceType,
                  transport: transport,
                  liftName: deviceType == 'lift' ? devName : null,
                  doorName: deviceType == 'door' ? devName : null,
                  endpointUrl: endpointCtrl.text.trim(),
                  openPath: openPathCtrl.text.trim(),
                  closePath: closePathCtrl.text.trim(),
                  authHeader: authCtrl.text.trim(),
                  brokerUrl: brokerCtrl.text.trim(),
                  topicCmd: topicCmdCtrl.text.trim(),
                  topicState: topicStateCtrl.text.trim(),
                  doorCloseTimeoutSec: double.tryParse(timeoutCtrl.text.trim()),
                );
                await _loadDevices();
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDocksSection(BuildContext context, FleetProvider fleet) {
    if (!_docksLoaded && fleet.isAuthenticated) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadBuildingDocks());
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Text(
              'Docks & Robot Assignments',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
            ),
            IconButton(
              icon: const Icon(Icons.refresh_rounded, size: 18),
              tooltip: 'Refresh docks from traffic graph',
              onPressed: _loadBuildingDocks,
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (_buildingDocks.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'No charger/dock waypoints defined yet. Open Traffic Editor on a floor map and mark a waypoint as "Is Charging Station" to place a dock.',
                style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
              ),
            ),
          )
        else
          ..._buildingDocks.map((dock) {
            final dockName = dock['name'] as String;
            final dockAlias = dock['dockName'] as String?;
            final lvlName = dock['levelName'] as String;
            final dx = (dock['x'] as double).toStringAsFixed(2);
            final dy = (dock['y'] as double).toStringAsFixed(2);
            final assigned = fleet.robots.where((r) {
              final dw = r.dockWaypoint?.trim();
              if (dw == null || dw.isEmpty) return false;
              return dw == dockName || (dockAlias != null && dw == dockAlias);
            }).toList();
            final dockedNow = assigned.where((r) {
              if (r.isCharging) return true;
              if (r.x == null || r.y == null) return false;
              final ddx = r.x! - (dock['x'] as double);
              final ddy = r.y! - (dock['y'] as double);
              return (ddx * ddx + ddy * ddy) <= 0.65 * 0.65;
            }).toList();

            return Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                leading: CircleAvatar(
                  backgroundColor: dockedNow.isNotEmpty
                      ? Colors.green.withValues(alpha: 0.15)
                      : Colors.amber.withValues(alpha: 0.15),
                  child: Icon(
                    Icons.ev_station_rounded,
                    color: dockedNow.isNotEmpty ? Colors.green : Colors.amber.shade800,
                  ),
                ),
                title: Row(
                  children: [
                    Text(dockName, style: const TextStyle(fontWeight: FontWeight.w700)),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.blueGrey.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(lvlName, style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w600)),
                    ),
                  ],
                ),
                subtitle: Text(
                  assigned.isEmpty
                      ? '($dx, $dy) • Unassigned'
                      : '($dx, $dy) • Assigned: ${assigned.map((r) => r.name).join(', ')}'
                        '${dockedNow.isNotEmpty ? ' • At Dock: ${dockedNow.map((r) => r.name).join(', ')}' : ''}',
                  style: const TextStyle(fontSize: 11),
                ),
                trailing: fleet.robots.isEmpty
                    ? null
                    : OutlinedButton(
                        onPressed: () => _showAssignRobotToDockDialog(context, fleet, dockName, lvlName),
                        child: const Text('Assign', style: TextStyle(fontSize: 11)),
                      ),
              ),
            );
          }),
      ],
    );
  }

  Future<void> _showAssignRobotToDockDialog(
    BuildContext context,
    FleetProvider fleet,
    String dockName,
    String levelName,
  ) async {
    String? chosenRobotId = fleet.robots.isNotEmpty ? fleet.robots.first.id : null;
    final matchingLevel = fleet.levels.where((l) => l.name == levelName).firstOrNull;
    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text('Assign Robot to $dockName'),
          content: DropdownButtonFormField<String>(
            initialValue: chosenRobotId,
            decoration: const InputDecoration(labelText: 'Robot'),
            items: fleet.robots
                .map((r) => DropdownMenuItem(
                      value: r.id,
                      child: Text('${r.name} (current: ${r.dockWaypoint ?? 'None'})'),
                    ))
                .toList(),
            onChanged: (v) => setDlg(() => chosenRobotId = v),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            ElevatedButton(
              onPressed: chosenRobotId == null
                  ? null
                  : () async {
                      Navigator.pop(ctx);
                      await fleet.updateRobot(
                        robotId: chosenRobotId!,
                        levelId: matchingLevel?.id,
                        dockWaypoint: dockName,
                        homeWaypoint: dockName,
                      );
                    },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
  }

  void _showCommissionDialog(BuildContext context, FleetProvider fleet, FleetRobotInfo robot) {
    String? selectedFleetId = fleet.fleets.isNotEmpty ? fleet.fleets.first.id : null;
    String? selectedLevelId = fleet.levels.isNotEmpty ? fleet.levels.first.id : null;
    final nameCtrl = TextEditingController(text: robot.name);
    final chargerCtrl = TextEditingController(text: robot.dockWaypoint ?? 'charger_1');

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) {
          final selLevelName = fleet.levels
              .where((l) => l.id == selectedLevelId)
              .map((l) => l.name)
              .firstOrNull;
          final levelDocks = _buildingDocks
              .where((d) => selLevelName == null || d['levelName'] == selLevelName)
              .map((d) => d['name'] as String)
              .toSet()
              .toList();
          if (levelDocks.isNotEmpty && !levelDocks.contains(chargerCtrl.text.trim())) {
            chargerCtrl.text = levelDocks.first;
          }
          return AlertDialog(
          title: Text('Commission ${robot.name}'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: 'Robot Name'),
                ),
                const SizedBox(height: 12),
                if (fleet.fleets.isNotEmpty)
                  DropdownButtonFormField<String>(
                    initialValue: selectedFleetId,
                    decoration: const InputDecoration(labelText: 'Assigned Fleet'),
                    items: fleet.fleets
                        .map((f) => DropdownMenuItem(value: f.id, child: Text(f.name)))
                        .toList(),
                    onChanged: (val) => setDlgState(() => selectedFleetId = val),
                  ),
                const SizedBox(height: 12),
                if (fleet.levels.isNotEmpty)
                  DropdownButtonFormField<String>(
                    initialValue: selectedLevelId,
                    decoration: const InputDecoration(labelText: 'Initial Floor / Level'),
                    items: fleet.levels
                        .map((l) => DropdownMenuItem(value: l.id, child: Text(l.name)))
                        .toList(),
                    onChanged: (val) => setDlgState(() => selectedLevelId = val),
                  ),
                const SizedBox(height: 12),
                if (levelDocks.isNotEmpty) ...[
                  DropdownButtonFormField<String>(
                    initialValue: levelDocks.contains(chargerCtrl.text.trim())
                        ? chargerCtrl.text.trim()
                        : levelDocks.first,
                    decoration: const InputDecoration(labelText: 'Select Dock / Charger'),
                    items: levelDocks
                        .map((d) => DropdownMenuItem(value: d, child: Text(d)))
                        .toList(),
                    onChanged: (val) {
                      if (val != null) {
                        setDlgState(() => chargerCtrl.text = val);
                      }
                    },
                  ),
                  const SizedBox(height: 8),
                ],
                TextField(
                  controller: chargerCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Home / Charger Waypoint',
                    hintText: 'e.g. charger_1 or dock_a',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () async {
                Navigator.pop(ctx);
                if (selectedFleetId != null && selectedLevelId != null) {
                  await fleet.commissionRobot(
                    robotId: robot.id,
                    fleetId: selectedFleetId!,
                    levelId: selectedLevelId!,
                    name: nameCtrl.text.trim(),
                    dockWaypoint: chargerCtrl.text.trim(),
                    homeWaypoint: chargerCtrl.text.trim(),
                    startNav: true,
                  );
                }
              },
              child: const Text('Activate & Start Nav'),
            ),
          ],
        );
        },
      ),
    );
  }

  void _showRobotDetailsSheet(BuildContext context, FleetProvider fleet, FleetRobotInfo robot) {
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.smart_toy_rounded, size: 28, color: Colors.blue),
                const SizedBox(width: 12),
                Text(robot.name, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
              ],
            ),
            const SizedBox(height: 12),
            Text('ID: ${robot.id}', style: const TextStyle(fontSize: 12, color: Colors.grey)),
            Text('Serial: ${robot.serial}', style: const TextStyle(fontSize: 12, color: Colors.grey)),
            Text('Current Level: ${robot.levelName ?? robot.levelId ?? 'N/A'}'),
            Text('Charger: ${robot.dockWaypoint ?? 'N/A'}'),
            if (fleet.getRobotIp(robot.id) != null) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.blue.shade200),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.wifi_tethering, color: Colors.blue, size: 16),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text('Physical AMR IP: ${fleet.getRobotIp(robot.id)}',
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.blue)),
                    ),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      icon: const Icon(Icons.link, size: 14),
                      label: const Text('Connect Direct', style: TextStyle(fontSize: 11)),
                      onPressed: () async {
                        Navigator.pop(ctx);
                        final ip = fleet.getRobotIp(robot.id)!;
                        final connection = context.read<ConnectionProvider>();
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('Connecting app directly to ${robot.name} ($ip)...')),
                        );
                        await connection.updateRobotIp(ip, name: robot.name);
                      },
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ElevatedButton.icon(
                  icon: const Icon(Icons.navigation_rounded),
                  label: const Text('Nav Ready'),
                  onPressed: () {
                    Navigator.pop(ctx);
                    fleet.sendNavCommand(robotId: robot.id, action: 'start_nav');
                  },
                ),
                const SizedBox(width: 10),
                OutlinedButton.icon(
                  icon: const Icon(Icons.stop_circle_outlined),
                  label: const Text('Stop Nav'),
                  onPressed: () {
                    Navigator.pop(ctx);
                    fleet.sendNavCommand(robotId: robot.id, action: 'stop_nav');
                  },
                ),
                const SizedBox(width: 10),
                FilledButton.tonalIcon(
                  icon: const Icon(Icons.alt_route_rounded),
                  label: const Text('Dispatch Task'),
                  onPressed: () {
                    Navigator.pop(ctx);
                    DispatchFleetTaskDialog.show(context, initialRobotId: robot.id);
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, color: Colors.red),
                  tooltip: 'Delete Robot',
                  onPressed: () {
                    Navigator.pop(ctx);
                    _confirmDeleteRobot(context, fleet, robot);
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  void _confirmDeleteRobot(BuildContext context, FleetProvider fleet, FleetRobotInfo robot) {
    bool resetPhysicalRobot = false;
    final robotIp = fleet.getRobotIp(robot.id) ?? robot.ip;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.warning_amber_rounded, color: Colors.red),
              const SizedBox(width: 8),
              Text('Decommission ${robot.name}?'),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Remove AMR "${robot.name}" (Serial: ${robot.serial}) from the NavPro Mini fleet?',
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.blue.shade50,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.blue.shade200),
                  ),
                  child: const Text(
                    '• Decommissioning removes the robot from Open-RMF task allocation, traffic priority, and fleet telemetry. The robot remains functional and can be operated standalone or re-commissioned later.',
                    style: TextStyle(fontSize: 11.5, color: Colors.blueGrey, height: 1.3),
                  ),
                ),
                if (robotIp != null) ...[
                  const SizedBox(height: 12),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text('Also Reset Physical AMR (Factory Wi-Fi / AP Mode)', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                    subtitle: Text('Reverts $robotIp back to out-of-box setup AP mode.', style: const TextStyle(fontSize: 11, color: Colors.grey)),
                    value: resetPhysicalRobot,
                    onChanged: (val) => setDlgState(() => resetPhysicalRobot = val ?? false),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Colors.red),
              onPressed: () async {
                Navigator.pop(ctx);
                if (resetPhysicalRobot && robotIp != null) {
                  try {
                    await SdkApiService(robotIp).submitUiResponse('factory_reset', action: 'reset');
                  } catch (_) {}
                }
                await fleet.deleteRobot(robot.id);
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        resetPhysicalRobot
                            ? 'Robot "${robot.name}" decommissioned & physical unit reset.'
                            : 'Robot "${robot.name}" decommissioned from fleet.',
                      ),
                    ),
                  );
                }
              },
              child: Text(resetPhysicalRobot ? 'Reset & Decommission' : 'Decommission Only'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTaskTile(BuildContext context, FleetProvider fleet, Map<String, dynamic> task) {
    final id = task['id']?.toString() ?? '';
    final status = (task['status']?.toString() ?? 'queued').toUpperCase();
    final robotId = task['robotId']?.toString();
    final workflowId = task['workflowId']?.toString() ?? 'Fleet Mission';
    final robot = fleet.robots.where((r) => r.id == robotId).firstOrNull;
    final robotName = robot?.name ?? (robotId != null ? 'Robot ${robotId.substring(0, robotId.length > 8 ? 8 : robotId.length)}' : 'Auto-Assigned');

    Color statusColor = Colors.orange;
    if (status == 'SUCCEEDED' || status == 'COMPLETED') statusColor = Colors.green;
    if (status == 'FAILED') statusColor = Colors.red;
    if (status == 'RUNNING' || status == 'UNDERWAY') statusColor = Colors.blue;

    final shortId = id.length > 14 ? '${id.substring(0, 14)}...' : id;

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: statusColor.withValues(alpha: 0.15),
          child: Icon(Icons.alt_route_rounded, color: statusColor, size: 20),
        ),
        title: Row(
          children: [
            Expanded(
              child: Text(
                workflowId,
                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: statusColor.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                status,
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: statusColor),
              ),
            ),
          ],
        ),
        subtitle: Text(
          'Robot: $robotName • ID: $shortId',
          style: const TextStyle(fontSize: 11),
        ),
        trailing: (status == 'RUNNING' || status == 'PENDING' || status == 'QUEUED' || status == 'UNDERWAY' || status == 'COMPILING')
            ? IconButton(
                icon: const Icon(Icons.cancel_outlined, color: Colors.red),
                tooltip: 'Cancel Task',
                onPressed: () async {
                  await fleet.cancelRmfTask(id);
                },
              )
            : null,
      ),
    );
  }
}
