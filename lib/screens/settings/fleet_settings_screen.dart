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

  @override
  void initState() {
    super.initState();
    final fleet = context.read<FleetProvider>();
    _hostController.text = (fleet.fleetServerHost != null && fleet.fleetServerHost!.isNotEmpty)
        ? fleet.fleetServerHost!
        : 'localhost';
    _portController.text = fleet.fleetServerPort.toString();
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

  @override
  Widget build(BuildContext context) {
    return Consumer<FleetProvider>(
      builder: (context, fleet, _) {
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
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.hub_rounded,
                            size: 28,
                            color: fleet.isAuthenticated ? Colors.green : Colors.blue,
                          ),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Fleet Server Connection',
                                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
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
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          ElevatedButton.icon(
                            onPressed: _isConnecting ? null : _connectAndLogin,
                            icon: _isConnecting
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(strokeWidth: 2),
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
                          if (fleet.isAuthenticated) ...[
                            const SizedBox(width: 12),
                            OutlinedButton.icon(
                              onPressed: () {
                                fleet.setFleetMode(true, token: '');
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('Signed out of Fleet Server')),
                                );
                              },
                              icon: const Icon(Icons.logout_rounded, color: Colors.red),
                              label: const Text('Sign Out', style: TextStyle(color: Colors.red)),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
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
              : (robot.isActive ? Colors.green.shade100 : Colors.grey.shade200),
          child: Icon(
            Icons.smart_toy_rounded,
            color: robot.isPending
                ? Colors.amber.shade800
                : (robot.isActive ? Colors.green.shade800 : Colors.grey.shade600),
          ),
        ),
        title: Row(
          children: [
            Text(robot.name, style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: robot.isPending ? Colors.amber.shade100 : Colors.green.shade100,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                robot.status.toUpperCase(),
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  color: robot.isPending ? Colors.amber.shade900 : Colors.green.shade900,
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
            : IconButton(
                icon: const Icon(Icons.settings_outlined),
                onPressed: () => _showRobotDetailsSheet(context, fleet, robot),
              ),
        onTap: () {
          fleet.selectRobot(robot.id);
        },
      ),
    );
  }

  void _showCommissionDialog(BuildContext context, FleetProvider fleet, FleetRobotInfo robot) {
    String? selectedFleetId = fleet.fleets.isNotEmpty ? fleet.fleets.first.id : null;
    String? selectedLevelId = fleet.levels.isNotEmpty ? fleet.levels.first.id : null;
    final nameCtrl = TextEditingController(text: robot.name);
    final chargerCtrl = TextEditingController(text: 'charger_1');

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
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
        ),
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

  void _showLoginDialog(BuildContext context, FleetProvider fleet) {
    final userCtrl = TextEditingController(text: 'admin');
    final passCtrl = TextEditingController(text: 'navpro-admin');
    bool obscure = true;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Row(
            children: const [
              Icon(Icons.lock_rounded, color: Colors.blue),
              SizedBox(width: 8),
              Text('Fleet Server Sign In'),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Authenticate with platform-api credentials to acquire a Bearer token.',
                style: TextStyle(fontSize: 13, color: Colors.grey),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: userCtrl,
                decoration: const InputDecoration(
                  labelText: 'Username',
                  hintText: 'admin',
                  prefixIcon: Icon(Icons.person_rounded),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: passCtrl,
                obscureText: obscure,
                decoration: InputDecoration(
                  labelText: 'Password',
                  hintText: 'navpro-admin',
                  prefixIcon: const Icon(Icons.password_rounded),
                  suffixIcon: IconButton(
                    icon: Icon(obscure ? Icons.visibility_rounded : Icons.visibility_off_rounded),
                    onPressed: () => setDialogState(() => obscure = !obscure),
                  ),
                ),
              ),
            ],
          ),
          actions: [
            if (fleet.isAuthenticated)
              TextButton(
                onPressed: () {
                  fleet.setFleetMode(fleet.isFleetMode, token: '');
                  Navigator.pop(ctx);
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Signed out of Fleet Server')),
                  );
                },
                child: const Text('Sign Out', style: TextStyle(color: Colors.red)),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () async {
                final nav = Navigator.of(ctx);
                final scaffold = ScaffoldMessenger.of(context);
                final success = await fleet.login(userCtrl.text.trim(), passCtrl.text.trim());
                if (success) {
                  nav.pop();
                  scaffold.showSnackBar(
                    const SnackBar(
                      content: Text('Successfully authenticated with Fleet Server!'),
                      backgroundColor: Colors.green,
                    ),
                  );
                } else {
                  scaffold.showSnackBar(
                    SnackBar(
                      content: Text('Login failed: ${fleet.error ?? "Invalid credentials"}'),
                      backgroundColor: Colors.red,
                    ),
                  );
                }
              },
              child: const Text('Sign In'),
            ),
          ],
        ),
      ),
    );
  }
}
