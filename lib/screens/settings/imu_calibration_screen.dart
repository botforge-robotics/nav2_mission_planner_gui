import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/connection_provider.dart';
import '../../providers/robot_telemetry_provider.dart';
import '../../services/sdk_api_service.dart';
import '../../theme/app_theme.dart';
import '../../widgets/map/compass_hud.dart';

class ImuCalibrationScreen extends StatefulWidget {
  const ImuCalibrationScreen({super.key});

  @override
  State<ImuCalibrationScreen> createState() => _ImuCalibrationScreenState();
}

class _ImuCalibrationScreenState extends State<ImuCalibrationScreen> {
  String _selectedMode = 'full';
  bool _autoRotateRobot = true;
  bool _loading = true;
  bool _submitting = false;
  String? _error;
  Map<String, dynamic>? _status;
  Timer? _pollTimer;

  static const _modes = <({
    String id,
    String title,
    String subtitle,
    double defaultDuration,
    IconData icon,
  })>[
    (
      id: 'full',
      title: 'Full Calibration (Recommended)',
      subtitle: 'Gyro bias + flat level accel + 360° magnetometer ellipsoid fit',
      defaultDuration: 30.0,
      icon: Icons.auto_fix_high_rounded,
    ),
    (
      id: 'mag',
      title: 'Compass / Magnetometer Only',
      subtitle: 'Hard-iron & soft-iron calibration for accurate floor orientation',
      defaultDuration: 30.0,
      icon: Icons.explore_rounded,
    ),
    (
      id: 'gyro',
      title: 'Gyroscope Zero-Rate Bias',
      subtitle: 'Keep robot completely stationary for 5 seconds',
      defaultDuration: 5.0,
      icon: Icons.rotate_right_rounded,
    ),
    (
      id: 'accel_level',
      title: 'Accelerometer Level',
      subtitle: 'Place robot on flat ground and keep still for 5 seconds',
      defaultDuration: 5.0,
      icon: Icons.horizontal_rule_rounded,
    ),
    (
      id: 'accel_6pos',
      title: 'Accelerometer 6-Position (Industrial)',
      subtitle: 'Guided 6-face tumble (+Z, -Z, +X, -X, +Y, -Y) bias & scale fit',
      defaultDuration: 4.0,
      icon: Icons.view_in_ar_rounded,
    ),
  ];

  SdkApiService? _sdk() {
    final ip = context.read<ConnectionProvider>().robot?.ip;
    if (ip == null || ip.isEmpty) return null;
    return SdkApiService(ip);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshStatus());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _refreshStatus() async {
    final sdk = _sdk();
    if (sdk == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Not connected to robot';
        });
      }
      return;
    }
    try {
      final st = await sdk.getImuCalibrationStatus();
      if (!mounted) return;
      setState(() {
        _status = st;
        _loading = false;
        _error = null;
      });
      final active = st['active'] == true;
      if (active) {
        _ensurePolling();
      } else {
        _pollTimer?.cancel();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Failed to fetch calibration status: $e';
      });
    }
  }

  void _ensurePolling() {
    if (_pollTimer?.isActive == true) return;
    _pollTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      _refreshStatus();
    });
  }

  Future<void> _startCalibration() async {
    final sdk = _sdk();
    if (sdk == null) return;
    final modeCfg = _modes.firstWhere((m) => m.id == _selectedMode);
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final st = await sdk.startImuCalibration(
        mode: _selectedMode,
        durationSec: modeCfg.defaultDuration,
        autoRotateRobot: _selectedMode == 'mag' || _selectedMode == 'full'
            ? _autoRotateRobot
            : false,
      );
      if (!mounted) return;
      setState(() {
        _status = st;
        _submitting = false;
      });
      _ensurePolling();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = '$e';
      });
    }
  }

  Future<void> _cancelCalibration() async {
    final sdk = _sdk();
    if (sdk == null) return;
    try {
      await sdk.cancelImuCalibration();
      await _refreshStatus();
    } catch (e) {
      if (mounted) {
        setState(() => _error = 'Cancel failed: $e');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final telemetry = context.watch<RobotTelemetryProvider?>();
    final active = _status?['active'] == true;
    final progressPct = (_status?['progress_pct'] as num?)?.toDouble() ?? 0.0;
    final stage = (_status?['stage'] as String?) ?? 'idle';
    final instruction = (_status?['instruction'] as String?) ?? '';
    final samples = (_status?['samples_collected'] as num?)?.toInt() ?? 0;
    final result = _status?['result'] as Map<String, dynamic>?;
    final saved = _status?['saved_calibration'] as Map<String, dynamic>?;

    return Scaffold(
      appBar: AppBar(
        title: const Text('IMU & Compass Calibration'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _refreshStatus,
            tooltip: 'Refresh status',
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(AppSpacing.lg),
              children: [
                // Live Compass & Sensor Banner
                Container(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  decoration: BoxDecoration(
                    color: colors.surface,
                    borderRadius: BorderRadius.circular(AppSpacing.cardRadius),
                    border: Border.all(color: colors.border),
                  ),
                  child: Row(
                    children: [
                      CompassHud(
                        compassHeadingRad: telemetry?.compassHeadingRad,
                        bearingDeg: telemetry?.compassBearingDeg,
                        cardinal: telemetry?.compassCardinal ?? '—',
                      ),
                      const SizedBox(width: AppSpacing.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'BNO055 9-DOF Fusion (Pi)',
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                color: colors.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              saved != null
                                  ? 'Saved calibration loaded from ${saved['path'] ?? 'disk'}'
                                  : 'No saved calibration file yet — run calibration below',
                              style: TextStyle(
                                fontSize: 12,
                                color: colors.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),

                if (_error != null) ...[
                  Container(
                    padding: const EdgeInsets.all(AppSpacing.md),
                    decoration: BoxDecoration(
                      color: colors.danger.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: colors.danger.withValues(alpha: 0.5)),
                    ),
                    child: Text(
                      _error!,
                      style: TextStyle(color: colors.danger, fontSize: 13),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],

                // Active Progress Card
                if (active || stage == 'complete' || stage == 'failed') ...[
                  Container(
                    padding: const EdgeInsets.all(AppSpacing.md),
                    decoration: BoxDecoration(
                      color: colors.surface,
                      borderRadius: BorderRadius.circular(AppSpacing.cardRadius),
                      border: Border.all(
                        color: active
                            ? colors.primary
                            : (stage == 'complete' ? colors.success : colors.danger),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              'Stage: $stage',
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                color: colors.textPrimary,
                              ),
                            ),
                            Text(
                              '${progressPct.toStringAsFixed(0)}% ($samples samples)',
                              style: TextStyle(
                                fontSize: 12,
                                color: colors.textSecondary,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        LinearProgressIndicator(
                          value: (progressPct / 100.0).clamp(0.0, 1.0),
                        ),
                        if (instruction.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Text(
                            instruction,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: colors.textPrimary,
                            ),
                          ),
                        ],
                        if (result != null && result['quality_score'] != null) ...[
                          const SizedBox(height: 8),
                          Text(
                            'Quality Score: ${((result['quality_score'] as num) * 100).toStringAsFixed(1)}%',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: colors.success,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],

                // Mode Selection
                Text(
                  'CALIBRATION PROCEDURE',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.0,
                    color: colors.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                ..._modes.map((m) {
                  final selected = _selectedMode == m.id;
                  return Card(
                    margin: const EdgeInsets.only(bottom: AppSpacing.sm),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                      side: BorderSide(
                        color: selected ? colors.primary : colors.border,
                        width: selected ? 1.6 : 1.0,
                      ),
                    ),
                    child: ListTile(
                      leading: Icon(
                        m.icon,
                        color: selected ? colors.primary : colors.textSecondary,
                      ),
                      title: Text(m.title),
                      subtitle: Text(m.subtitle, style: const TextStyle(fontSize: 12)),
                      trailing: selected
                          ? Icon(Icons.check_circle_rounded, color: colors.primary)
                          : null,
                      onTap: active
                          ? null
                          : () => setState(() => _selectedMode = m.id),
                    ),
                  );
                }),

                if (_selectedMode == 'mag' || _selectedMode == 'full')
                  SwitchListTile(
                    title: const Text('Auto-rotate robot in place'),
                    subtitle: const Text(
                      'Robot spins gently for 30s to capture 360° magnetic field (disable for manual 3D figure-8)',
                    ),
                    value: _autoRotateRobot,
                    onChanged: active
                        ? null
                        : (v) => setState(() => _autoRotateRobot = v),
                  ),

                const SizedBox(height: AppSpacing.md),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: (active || _submitting) ? null : _startCalibration,
                        icon: const Icon(Icons.play_arrow_rounded),
                        label: Text(
                          active ? 'Calibration Running...' : 'Start Calibration',
                        ),
                      ),
                    ),
                    if (active) ...[
                      const SizedBox(width: AppSpacing.sm),
                      OutlinedButton.icon(
                        onPressed: _cancelCalibration,
                        icon: const Icon(Icons.stop_rounded),
                        label: const Text('Cancel'),
                      ),
                    ],
                  ],
                ),
              ],
            ),
    );
  }
}
