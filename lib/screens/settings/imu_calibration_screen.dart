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
  bool _loading = true;
  bool _submitting = false;
  String? _error;
  Map<String, dynamic>? _status;
  Timer? _pollTimer;

  static const _steps = <({
    int index,
    String title,
    String detail,
    IconData icon,
  })>[
    (
      index: 1,
      title: 'Step 1: Gyroscope Bias',
      detail: 'Keep the robot completely still on a flat surface until stability converges.',
      icon: Icons.rotate_right_rounded,
    ),
    (
      index: 2,
      title: 'Step 2: Accelerometer Level',
      detail: 'Keep the robot level and stationary until gravity alignment converges.',
      icon: Icons.horizontal_rule_rounded,
    ),
    (
      index: 3,
      title: 'Step 3: Compass 360° Sweep',
      detail: 'Ensure ~1 m clear space around the robot. It will rotate 360° until magnetic fit confidence is met.',
      icon: Icons.explore_rounded,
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
      if (st['active'] == true) {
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
    _pollTimer = Timer.periodic(const Duration(milliseconds: 450), (_) {
      _refreshStatus();
    });
  }

  Future<void> _startCalibration() async {
    final sdk = _sdk();
    if (sdk == null) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final st = await sdk.startImuCalibration();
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
    final stage = (_status?['stage'] as String?) ?? 'idle';
    final stepIndex = (_status?['step_index'] as num?)?.toInt() ?? 0;
    final progressPct = (_status?['progress_pct'] as num?)?.toDouble() ?? 0.0;
    final instruction = (_status?['instruction'] as String?) ?? '';
    final samples = (_status?['samples_collected'] as num?)?.toInt() ?? 0;
    final result = _status?['result'] as Map<String, dynamic>?;
    final saved = _status?['saved_calibration'] as Map<String, dynamic>?;

    final isComplete = !active && stage == 'complete';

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
                // Live Compass & Saved Calibration Banner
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
                              'IMU & Compass Status',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.2,
                                color: colors.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              saved != null
                                  ? 'Calibrated & active'
                                  : 'Not calibrated yet — follow the 3-step procedure below',
                              style: TextStyle(
                                fontSize: 13,
                                height: 1.35,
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

                // Live Closed-Loop Guidance Banner when running or finished
                if (active || isComplete || stage == 'failed') ...[
                  Container(
                    padding: const EdgeInsets.all(AppSpacing.md),
                    decoration: BoxDecoration(
                      color: colors.surface,
                      borderRadius: BorderRadius.circular(AppSpacing.cardRadius),
                      border: Border.all(
                        color: active
                            ? colors.primary
                            : (isComplete ? colors.success : colors.danger),
                        width: 1.5,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              active
                                  ? 'Calibrating (Step $stepIndex of 3)'
                                  : (isComplete
                                      ? 'Calibration Complete'
                                      : 'Calibration Failed'),
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                color: active
                                    ? colors.primary
                                    : (isComplete ? colors.success : colors.danger),
                              ),
                            ),
                            Text(
                              '${progressPct.toStringAsFixed(0)}% • $samples samples',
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
                          const SizedBox(height: 10),
                          Text(
                            instruction,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: colors.textPrimary,
                            ),
                          ),
                        ],
                        if (isComplete &&
                            result != null &&
                            result['quality_score'] != null) ...[
                          const SizedBox(height: 8),
                          Text(
                            'Quality Score: ${((result['quality_score'] as num) * 100).toStringAsFixed(1)}%',
                            style: TextStyle(
                              fontSize: 13,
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

                // 3-Step Procedure & Live Stepper Checklist
                Text(
                  active ? 'LIVE CALIBRATION PROGRESS' : 'CALIBRATION PROCEDURE',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.0,
                    color: colors.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                ..._steps.map((s) {
                  final done = isComplete || (active && stepIndex > s.index);
                  final current = active && stepIndex == s.index;
                  return Card(
                    margin: const EdgeInsets.only(bottom: AppSpacing.sm),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                      side: BorderSide(
                        color: current
                            ? colors.primary
                            : (done ? colors.success : colors.border),
                        width: current ? 1.6 : 1.0,
                      ),
                    ),
                    child: ListTile(
                      leading: current
                          ? SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.5,
                                color: colors.primary,
                              ),
                            )
                          : Icon(
                              done ? Icons.check_circle_rounded : s.icon,
                              color: done ? colors.success : colors.textSecondary,
                            ),
                      title: Text(
                        s.title,
                        style: TextStyle(
                          fontWeight: current ? FontWeight.w700 : FontWeight.w600,
                        ),
                      ),
                      subtitle: Text(
                        s.detail,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  );
                }),

                const SizedBox(height: AppSpacing.md),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed:
                            (active || _submitting) ? null : _startCalibration,
                        icon: const Icon(Icons.play_arrow_rounded),
                        label: Text(
                          active
                              ? 'Calibration In Progress...'
                              : (isComplete
                                  ? 'Run IMU Calibration Again'
                                  : 'Start IMU Calibration'),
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
