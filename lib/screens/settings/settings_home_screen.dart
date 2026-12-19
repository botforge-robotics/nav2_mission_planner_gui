import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../providers/connection_provider.dart';
import '../../providers/robot_status.dart';
import '../../providers/robot_telemetry_provider.dart';
import '../../providers/setup_flow_controller.dart';
import '../../services/sdk_state_service.dart';
import '../../theme/app_theme.dart';
import '../../theme/breakpoints.dart';
import '../../utils/push_with_telemetry.dart';
import '../../widgets/design/animated_metric.dart';
import '../../widgets/design/fade_in.dart';
import '../../widgets/design/status_pulse.dart';
import '../alerts/alerts_log_screen.dart';
import '../dock/dock_charge_screen.dart';
import '../robot_status/robot_status_screen.dart';
import 'gamepad_settings_screen.dart';
import 'fleet_settings_screen.dart';
import '../../providers/fleet_provider.dart';
import 'ai_voice_settings_screen.dart';
import 'motion_settings_screen.dart';
import 'imu_calibration_screen.dart';
import 'fleet_clone_screen.dart';
import '../../services/gamepad_service.dart';
import 'help_about_screen.dart';
import 'software_update_screen.dart';
import 'tools_api_screen.dart';
import 'wifi_settings_screen.dart';
import '../setup/setup_power_screen.dart';
import '../media/robot_media_screen.dart';

/// Reference §13/§16 (Settings). Only entries backed by something real are
/// full screens here: Alerts & Fault Log (already built — reused, not
/// duplicated), Developer Tools (raw API + topics/services/actions),
/// Developer Mode (a real local preference
/// gating nothing fictional — see its own tile), Help & About (app
/// version). Robot Settings, Users & Roles, Robot Behavior, and Map
/// Settings were removed by request — none had a real backend anywhere in
/// this stack (no accounts system, no persisted robot-behavior/map-default
/// settings on the robot), so there was nothing genuine to expose there.
/// Notification Settings is the one remaining "coming soon" entry.
///
/// The Dashboard's robot card used to open Robot Status / Dock & Charge on
/// tap; that card is now purely informational, and this screen's own
/// _RobotSummaryCard — at the very top, above every other tile — is the
/// tap-through entry point instead.
class SettingsHomeScreen extends StatefulWidget {
  const SettingsHomeScreen({super.key});

  @override
  State<SettingsHomeScreen> createState() => _SettingsHomeScreenState();
}

class _SettingsHomeScreenState extends State<SettingsHomeScreen> {
  static const _devModeKey = 'dev_mode_enabled';
  bool _devMode = false;
  String? _version;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final info = await PackageInfo.fromPlatform();
    if (!mounted) return;
    setState(() {
      _devMode = prefs.getBool(_devModeKey) ?? false;
      _version = info.version;
    });
  }

  Future<void> _setDevMode(bool value) async {
    setState(() => _devMode = value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_devModeKey, value);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: SafeArea(
        child: CenteredFormColumn(
          maxWidth:
              Breakpoints.of(context) == DeviceClass.desktop ? 840 : 640,
          child: FadeSlideIn(
            child: ListView(
              padding: const EdgeInsets.all(AppSpacing.lg),
              children: [
                Consumer<FleetProvider>(
                  builder: (context, fleet, _) {
                    if (fleet.isFleetMode) {
                      return _FleetSummaryHeader(fleet: fleet);
                    }
                    return const _RobotSummaryCard();
                  },
                ),
                const SizedBox(height: AppSpacing.lg),
                _SettingsTile(
                  icon: Icons.hub_rounded,
                  title: 'NavPro Mini Fleet Management',
                  subtitle: 'Multi-robot fleet coordination, levels, and commissioning',
                  trailing: Consumer<FleetProvider>(
                    builder: (_, fleet, __) => Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: fleet.isFleetMode ? Colors.blue.withValues(alpha: 0.15) : Colors.grey.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: fleet.isFleetMode ? Colors.blue : Colors.grey),
                      ),
                      child: Text(
                        fleet.isFleetMode ? 'FLEET ACTIVE' : 'DIRECT',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                          color: fleet.isFleetMode ? Colors.blue : Colors.grey,
                        ),
                      ),
                    ),
                  ),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const FleetSettingsScreen()),
                  ),
                ),
                _SettingsTile(
                  icon: Icons.wifi_rounded,
                  title: 'Wi-Fi & Network',
                  subtitle: 'Configure robot Wi-Fi and switch wired or wireless',
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const WifiSettingsScreen())),
                ),
                Consumer<FleetProvider>(
                  builder: (context, fleet, _) {
                    if (fleet.isFleetMode) return const SizedBox.shrink();
                    return _SettingsTile(
                      icon: Icons.tune_rounded,
                      title: 'Robot Settings & Power',
                      subtitle: 'Hardware status, power off, reboot, reset',
                      onTap: () => pushWithTelemetry(
                          context, const RobotStatusScreen()),
                    );
                  },
                ),
                _SettingsTile(
                  icon: Icons.speed_rounded,
                  title: 'Speed Settings',
                  subtitle: 'Autonomous cruising, turning, and docking speeds',
                  onTap: () => pushWithTelemetry(
                      context, const MotionSettingsScreen()),
                ),
                _SettingsTile(
                  icon: Icons.explore_rounded,
                  title: 'IMU & Compass Calibration',
                  subtitle: 'Calibrate BNO055 gyroscope, accelerometer, and compass',
                  onTap: () => pushWithTelemetry(
                      context, const ImuCalibrationScreen()),
                ),
                AnimatedBuilder(
                  animation: GamepadService.instance,
                  builder: (context, _) {
                    final connected = GamepadService.instance.isConnected;
                    return _SettingsTile(
                      icon: Icons.sports_esports_rounded,
                      title: 'Gamepad Controls',
                      subtitle: connected
                          ? 'Connected (${GamepadService.instance.controllerName}) — Ready to drive & remap'
                          : 'No controller detected — connect via Bluetooth or USB to enable',
                      trailing: connected
                          ? Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                              decoration: BoxDecoration(
                                color: Colors.green.withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(color: Colors.green),
                              ),
                              child: const Text('ACTIVE', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.green)),
                            )
                          : const Icon(Icons.bluetooth_disabled_rounded, size: 20, color: Colors.grey),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(builder: (_) => const GamepadSettingsScreen()),
                      ),
                    );
                  },
                ),
                _SettingsTile(
                  icon: Icons.psychology_rounded,
                  title: 'AI Voice Assistant & Models',
                  subtitle: 'Configure Groq / Gemini API keys, models & tools on robot',
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const AiVoiceSettingsScreen())),
                ),
                _SettingsTile(
                  icon: Icons.report_gmailerrorred_rounded,
                  title: 'Alerts & Fault Log',
                  subtitle: 'View live event history',
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const AlertsLogScreen())),
                ),
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: AppSpacing.sm),
                  child: Divider(),
                ),
                AnimatedBuilder(
                  animation: AppThemeController.instance,
                  builder: (context, _) {
                    return Card(
                      child: SwitchListTile(
                        secondary: Icon(
                          AppThemeController.instance.isDarkMode
                              ? Icons.dark_mode_rounded
                              : Icons.light_mode_rounded,
                        ),
                        title: const Text('Industrial Dark Mode'),
                        subtitle: Text(
                          AppThemeController.instance.isDarkMode
                              ? 'Low-glare HUD Cockpit theme active'
                              : 'Standard daytime Factory Light theme',
                        ),
                        value: AppThemeController.instance.isDarkMode,
                        onChanged: (_) =>
                            AppThemeController.instance.toggleTheme(),
                      ),
                    );
                  },
                ),
                Card(
                  child: SwitchListTile(
                    secondary: const Icon(Icons.code_rounded),
                    title: const Text('Developer Mode'),
                    subtitle: const Text('Show the raw API tool below'),
                    value: _devMode,
                    onChanged: _setDevMode,
                  ),
                ),
                if (_devMode)
                  _SettingsTile(
                    icon: Icons.terminal_rounded,
                    title: 'Developer Tools',
                    subtitle: 'Raw API, topics, services, actions',
                    onTap: () => Navigator.of(context).push(MaterialPageRoute(
                        builder: (_) => const ToolsApiScreen())),
                  ),
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: AppSpacing.sm),
                  child: Divider(),
                ),
                _SettingsTile(
                  icon: Icons.copy_all_rounded,
                  title: 'Fleet Cloning & Backup',
                  subtitle: 'Export/import ZIP bundle or P2P 4-digit Master/Clone',
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const FleetCloneScreen())),
                ),
                Consumer<FleetProvider>(
                  builder: (context, fleet, _) {
                    if (fleet.isFleetMode) return const SizedBox.shrink();
                    return _SettingsTile(
                      icon: Icons.perm_media_rounded,
                      title: 'Robot Media & Signage (DND)',
                      subtitle: 'Share images/videos to robot display & manage media',
                      onTap: () => Navigator.of(context).push(MaterialPageRoute(
                          builder: (_) => const RobotMediaScreen())),
                    );
                  },
                ),
                _SettingsTile(
                  icon: Icons.system_update_alt_rounded,
                  title: 'Software Updates',
                  subtitle: 'Robot companion packages & GUI application updates',
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const SoftwareUpdateScreen())),
                ),
                Consumer<FleetProvider>(
                  builder: (context, fleet, _) {
                    if (fleet.isFleetMode) {
                      return const SizedBox.shrink();
                    }
                    return _SettingsTile(
                      icon: Icons.swap_horiz_rounded,
                      title: 'Change Robot',
                      subtitle: 'Forget saved robot and connect to a different one',
                      onTap: () async {
                        final confirmed = await showDialog<bool>(
                          context: context,
                          builder: (ctx) => AlertDialog(
                            title: const Text('Change Robot?'),
                            content: const Text(
                                'This will forget the currently saved robot. '
                                'You can reconnect to it or scan for a new one.'),
                            actions: [
                              TextButton(
                                  onPressed: () => Navigator.pop(ctx, false),
                                  child: const Text('Cancel')),
                              TextButton(
                                  onPressed: () => Navigator.pop(ctx, true),
                                  child: const Text('Forget & Change')),
                            ],
                          ),
                        );
                        if (confirmed != true) return;
                        if (!context.mounted) return;
                        final navigator = Navigator.of(context, rootNavigator: true);
                        final conn = context.read<ConnectionProvider>();
                        try {
                          context.read<SetupFlowController>().reset();
                        } catch (_) {}
                        navigator.pushAndRemoveUntil(
                          MaterialPageRoute(
                              builder: (_) => const SetupPowerScreen()),
                          (route) => false,
                        );
                        await conn.forget();
                      },
                    );
                  },
                ),
                _SettingsTile(
                  icon: Icons.help_outline_rounded,
                  title: 'Help & Support',
                  subtitle: 'About this app',
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const HelpAboutScreen())),
                ),
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.lg),
                  child: Center(
                    child: Text(
                      _version != null ? 'App version $_version' : '',
                      style: TextStyle(
                          color: AppColors.of(context).textSecondary, fontSize: 12),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The robot's live status and battery, with the two tap zones the
/// Dashboard's card used to have: the identity row opens full Robot Status,
/// the battery row opens Dock & Charge. Same underlying data/derivation as
/// the Dashboard card (deriveRobotStatus over the same shared
/// RobotTelemetryProvider + a poll of the SDK's /state) — just relocated,
/// not reimplemented.
class _RobotSummaryCard extends StatelessWidget {
  const _RobotSummaryCard();

  @override
  Widget build(BuildContext context) {
    final connection = context.watch<ConnectionProvider>();
    final telemetry = context.watch<RobotTelemetryProvider>();
    final robot = connection.robot;
    if (robot == null) return const SizedBox.shrink();

    return StreamBuilder<SdkState>(
      initialData: SdkState.unknown,
      stream: SdkStateService(robot.ip).watch(),
      builder: (context, snapshot) {
        final colors = AppColors.of(context);
        final sdkState = snapshot.data ?? SdkState.unknown;
        final status =
            deriveRobotStatus(telemetry: telemetry, sdkState: sdkState);
        final isActive = status == RobotStatus.moving ||
            status == RobotStatus.mapping ||
            status == RobotStatus.missionInProgress ||
            status == RobotStatus.charging;
        final battery = telemetry.batteryPercentage;
        final charging = telemetry.chargeStatus == ChargeStatus.charging ||
            telemetry.chargeStatus == ChargeStatus.full;

        return Card(
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              InkWell(
                onTap: () =>
                    pushWithTelemetry(context, const RobotStatusScreen()),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                      AppSpacing.lg, AppSpacing.lg, AppSpacing.lg, 0),
                  child: Row(
                    children: [
                      Image.asset('assets/robot_photo.png',
                          width: 48, height: 48, fit: BoxFit.contain),
                      const SizedBox(width: AppSpacing.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(robot.name,
                                style: Theme.of(context).textTheme.titleMedium),
                            Row(
                              children: [
                                StatusPulseDot(
                                    color: status.color,
                                    live: isActive,
                                    size: 7),
                                const SizedBox(width: 6),
                                Icon(status.icon, size: 13, color: status.color),
                                const SizedBox(width: 4),
                                Text(
                                  'Online · ${status.label}',
                                  style: TextStyle(
                                      color: colors.textSecondary,
                                      fontSize: 13),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      Icon(Icons.chevron_right_rounded,
                          color: colors.textSecondary),
                    ],
                  ),
                ),
              ),
              InkWell(
                onTap: () =>
                    pushWithTelemetry(context, const DockChargeScreen()),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(AppSpacing.lg,
                      AppSpacing.md, AppSpacing.lg, AppSpacing.lg),
                  child: Row(
                    children: [
                      Icon(
                        charging
                            ? Icons.bolt_rounded
                            : Icons.battery_full_rounded,
                        size: 16,
                        color: charging
                            ? AppColors.success
                            : colors.textSecondary,
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: AnimatedMetricBar(
                          value: battery != null ? battery / 100 : 0,
                          backgroundColor: colors.border,
                          color:
                              charging ? AppColors.success : colors.primary,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      AnimatedMetricText(
                        value: battery,
                        formatter: (v) => '${v.round()}%',
                        style: AppTextStyles.metricSmall,
                      ),
                      const SizedBox(width: 4),
                      Icon(Icons.chevron_right_rounded,
                          size: 18, color: colors.textSecondary),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SettingsTile extends StatelessWidget {
  const _SettingsTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.trailing,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    return Card(
      margin: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: ListTile(
        leading: Icon(icon, color: colors.primary),
        title: Text(title),
        subtitle: Text(subtitle,
            style: TextStyle(color: colors.textSecondary)),
        trailing: trailing ?? const Icon(Icons.chevron_right_rounded),
        onTap: onTap,
      ),
    );
  }
}

class _FleetSummaryHeader extends StatelessWidget {
  const _FleetSummaryHeader({required this.fleet});

  final FleetProvider fleet;

  @override
  Widget build(BuildContext context) {
    final robots = fleet.robots;
    final levels = fleet.levels;
    final missions = fleet.activeMissions;
    final selected = fleet.selectedRobot;

    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const FleetSettingsScreen()),
            ),
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.lg),
              child: Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: Colors.blue.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Icon(Icons.hub_rounded, color: Colors.blue, size: 28),
                  ),
                  const SizedBox(width: AppSpacing.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text('NavPro Mini Fleet', style: Theme.of(context).textTheme.titleMedium),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: Colors.blue.withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: const Text('FLEET MODE',
                                  style: TextStyle(color: Colors.blue, fontSize: 10, fontWeight: FontWeight.bold)),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '${fleet.fleetServerHost}:${fleet.fleetServerPort} · ${robots.length} robots online',
                          style: const TextStyle(color: AppColors.textSecondary, fontSize: 13),
                        ),
                      ],
                    ),
                  ),
                  const Icon(Icons.chevron_right_rounded, color: AppColors.textSecondary),
                ],
              ),
            ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg, vertical: AppSpacing.md),
            child: Row(
              children: [
                Expanded(
                  child: _buildMiniStat(
                    context,
                    label: 'Robots',
                    value: '${robots.length}',
                    icon: Icons.smart_toy_rounded,
                    color: Colors.blue,
                  ),
                ),
                Expanded(
                  child: _buildMiniStat(
                    context,
                    label: 'Levels',
                    value: '${levels.length}',
                    icon: Icons.layers_rounded,
                    color: Colors.orange,
                  ),
                ),
                Expanded(
                  child: _buildMiniStat(
                    context,
                    label: 'Active Tasks',
                    value: '${missions.length}',
                    icon: Icons.alt_route_rounded,
                    color: Colors.green,
                  ),
                ),
                if (selected != null)
                  Expanded(
                    child: _buildMiniStat(
                      context,
                      label: 'Active Unit',
                      value: selected.name,
                      icon: Icons.check_circle_outline_rounded,
                      color: Colors.teal,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMiniStat(
    BuildContext context, {
    required String label,
    required String value,
    required IconData icon,
    required Color color,
  }) {
    return Column(
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 4),
            Text(value, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
          ],
        ),
        const SizedBox(height: 2),
        Text(label, style: const TextStyle(fontSize: 11, color: AppColors.textSecondary)),
      ],
    );
  }
}

