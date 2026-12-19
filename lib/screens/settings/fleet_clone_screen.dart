import 'dart:async';
import 'dart:io' as io;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/connection_provider.dart';
import '../../services/active_map_controller.dart';
import '../../services/locations_controller.dart';
import '../../services/road_network_controller.dart';
import '../../services/sdk_api_service.dart';
import '../../services/zones_controller.dart';
import '../../theme/app_theme.dart';
import '../../widgets/map/occupancy_grid_view.dart';

/// Fleet Backup, ZIP Export/Import & Peer-to-Peer 4-Digit Master/Clone screen.
class FleetCloneScreen extends StatefulWidget {
  const FleetCloneScreen({super.key});

  @override
  State<FleetCloneScreen> createState() => _FleetCloneScreenState();
}

class _FleetCloneScreenState extends State<FleetCloneScreen> {
  bool _busy = false;
  String? _statusMessage;
  String? _error;

  // Master state
  Map<String, dynamic>? _masterStatus;
  Timer? _masterPoll;

  // Clone input
  final _pinController = TextEditingController();
  final _masterIpController = TextEditingController();

  SdkApiService? _sdk() {
    final ip = context.read<ConnectionProvider>().robot?.ip;
    if (ip == null || ip.isEmpty) return null;
    return SdkApiService(ip);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshMasterStatus());
  }

  @override
  void dispose() {
    _masterPoll?.cancel();
    _pinController.dispose();
    _masterIpController.dispose();
    super.dispose();
  }

  Future<void> _refreshMasterStatus() async {
    final sdk = _sdk();
    if (sdk == null) return;
    try {
      final st = await sdk.masterCloneStatus();
      if (!mounted) return;
      setState(() => _masterStatus = st);
      if (st['active'] == true) {
        _masterPoll ??= Timer.periodic(
          const Duration(seconds: 2),
          (_) => _refreshMasterStatus(),
        );
      } else {
        _masterPoll?.cancel();
        _masterPoll = null;
      }
    } catch (_) {}
  }

  Future<void> _refreshAppCaches(SdkApiService sdk, String? newCurrentMap) async {
    try {
      await LocationsController.instance.refresh(sdk);
      await ZonesController.instance.refresh(sdk, map: newCurrentMap);
      await RoadNetworkController.instance.refresh(sdk, map: newCurrentMap);
      OccupancyGridView.clearMapCache(newMapName: newCurrentMap);
      if (newCurrentMap != null && newCurrentMap.isNotEmpty) {
        ActiveMapController.instance.setActiveMap(newCurrentMap);
      }
    } catch (_) {}
  }

  Future<void> _exportZip() async {
    final sdk = _sdk();
    if (sdk == null) return;
    setState(() {
      _busy = true;
      _error = null;
      _statusMessage = 'Building fleet backup bundle (.zip)...';
    });
    try {
      final bytes = await sdk.exportFleetZip();
      final ts = DateTime.now().toIso8601String().substring(0, 10);
      final fileName = 'navpro_fleet_backup_$ts.zip';
      final savedPath = await FilePicker.saveFile(
        dialogTitle: 'Save Fleet Backup ZIP',
        fileName: fileName,
        type: FileType.custom,
        allowedExtensions: const ['zip'],
        bytes: bytes,
      );
      if (!kIsWeb && savedPath != null && savedPath.isNotEmpty) {
        await io.File(savedPath).writeAsBytes(bytes);
      }
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusMessage = savedPath != null
            ? 'Exported fleet backup (${(bytes.length / 1024).toStringAsFixed(1)} KB) to $savedPath'
            : 'Exported fleet backup (${(bytes.length / 1024).toStringAsFixed(1)} KB)';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Export failed: $e';
      });
    }
  }

  Future<void> _importZip() async {
    final sdk = _sdk();
    if (sdk == null) return;
    final confirmed = await _confirmCleanReplace(
      'Import Fleet Bundle (.zip)?',
      'This will cleanly remove old maps, locations, zones, lanes, missions, and speed settings on this robot and replace them with the imported bundle. Robot IPs, IMU calibration, and error logs are preserved.',
    );
    if (!confirmed || !mounted) return;

    try {
      final picked = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['zip'],
        withData: true,
      );
      if (picked == null || picked.files.isEmpty) return;
      var bytes = picked.files.first.bytes;
      if (bytes == null && !kIsWeb && picked.files.first.path != null) {
        bytes = await io.File(picked.files.first.path!).readAsBytes();
      }
      if (bytes == null) return;

      setState(() {
        _busy = true;
        _error = null;
        _statusMessage = 'Verifying checksums & replacing fleet data safely...';
      });

      final res = await sdk.importFleetZip(bytes);
      final counts = (res['counts'] as Map?)?.cast<String, dynamic>() ?? const {};
      final curMap = counts['current_map'] as String?;
      await _refreshAppCaches(sdk, curMap);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusMessage =
            'Import succeeded: ${counts['maps'] ?? 0} maps, ${counts['waypoints'] ?? 0} locations, '
            '${counts['zones'] ?? 0} zones, ${counts['road_networks'] ?? 0} road networks, '
            '${counts['missions'] ?? 0} missions';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Import failed (previous robot config preserved): $e';
      });
    }
  }

  Future<void> _startMaster() async {
    final sdk = _sdk();
    if (sdk == null) return;
    setState(() {
      _busy = true;
      _error = null;
      _statusMessage = 'Preparing verified bundle for Master cloning...';
    });
    try {
      final st = await sdk.startMasterClone();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _masterStatus = st;
        _statusMessage = 'Master mode active — enter code ${st['code']} on clone robots.';
      });
      _masterPoll?.cancel();
      _masterPoll = Timer.periodic(
        const Duration(seconds: 2),
        (_) => _refreshMasterStatus(),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Failed to start Master mode: $e';
      });
    }
  }

  Future<void> _stopMaster() async {
    final sdk = _sdk();
    if (sdk == null) return;
    try {
      final st = await sdk.stopMasterClone();
      _masterPoll?.cancel();
      _masterPoll = null;
      if (mounted) {
        setState(() {
          _masterStatus = st;
          _statusMessage = 'Master cloning session stopped.';
        });
      }
    } catch (_) {}
  }

  Future<void> _cloneFromMaster() async {
    final sdk = _sdk();
    if (sdk == null) return;
    final code = _pinController.text.trim();
    if (code.length != 4 || int.tryParse(code) == null) {
      setState(() => _error = 'Enter the 4-digit code shown on the Master robot.');
      return;
    }

    final confirmed = await _confirmCleanReplace(
      'Clone & Replace This Robot?',
      'This will cleanly remove old maps, locations, zones, lanes, missions, and speed settings on this robot and replace them from Master (code $code). Robot IPs and IMU calibration stay intact.',
    );
    if (!confirmed || !mounted) return;

    setState(() {
      _busy = true;
      _error = null;
      _statusMessage = 'Connecting to Master robot & verifying bundle...';
    });

    try {
      final res = await sdk.applyCloneFromMaster(
        code: code,
        masterIp: _masterIpController.text.trim(),
      );
      final counts = (res['counts'] as Map?)?.cast<String, dynamic>() ?? const {};
      final curMap = counts['current_map'] as String?;
      await _refreshAppCaches(sdk, curMap);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusMessage =
            'Cloned cleanly from ${res['master_ip']}: ${counts['maps'] ?? 0} maps, '
            '${counts['waypoints'] ?? 0} locations, ${counts['zones'] ?? 0} zones, '
            '${counts['missions'] ?? 0} missions';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Clone failed (rolled back cleanly): $e';
      });
    }
  }

  Future<bool> _confirmCleanReplace(String title, String body) async {
    final res = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Clean & Import'),
          ),
        ],
      ),
    );
    return res == true;
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final masterActive = _masterStatus?['active'] == true;
    final masterCode = (_masterStatus?['code'] as String?) ?? '';
    final expiresSec = (_masterStatus?['expires_in_sec'] as num?)?.toInt() ?? 0;
    final cloneCount = (_masterStatus?['clone_count'] as num?)?.toInt() ?? 0;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Fleet Cloning & Backup'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(AppSpacing.lg),
        children: [
          if (_error != null) ...[
            Container(
              padding: const EdgeInsets.all(AppSpacing.md),
              decoration: BoxDecoration(
                color: colors.danger.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: colors.danger.withValues(alpha: 0.5)),
              ),
              child: Text(_error!, style: TextStyle(color: colors.danger, fontSize: 13)),
            ),
            const SizedBox(height: AppSpacing.md),
          ],
          if (_statusMessage != null) ...[
            Container(
              padding: const EdgeInsets.all(AppSpacing.md),
              decoration: BoxDecoration(
                color: colors.primary.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: colors.primary.withValues(alpha: 0.4)),
              ),
              child: Row(
                children: [
                  if (_busy)
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else
                    Icon(Icons.check_circle_outline_rounded, color: colors.primary, size: 20),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Text(
                      _statusMessage!,
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: colors.textPrimary),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppSpacing.md),
          ],

          // Card 1: Direct ZIP Export & Import
          Card(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.lg),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.folder_zip_rounded, color: colors.primary),
                      const SizedBox(width: AppSpacing.sm),
                      Text(
                        'Portable ZIP Export & Import',
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Includes maps, saved locations, dock standoffs, zones, road lanes, missions, schedules & motion speeds. Excludes IP, Wi-Fi, IMU hardware calibration & logs.',
                    style: TextStyle(fontSize: 12.5, height: 1.4, color: colors.textSecondary),
                  ),
                  const SizedBox(height: AppSpacing.md),
                  Wrap(
                    spacing: AppSpacing.sm,
                    runSpacing: AppSpacing.sm,
                    children: [
                      FilledButton.icon(
                        onPressed: _busy ? null : _exportZip,
                        icon: const Icon(Icons.download_rounded),
                        label: const Text('Export Robot (.zip)'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _busy ? null : _importZip,
                        icon: const Icon(Icons.upload_file_rounded),
                        label: const Text('Import & Update (.zip)'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.md),

          // Card 2: P2P Master Mode (Generate 4-Digit PIN)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.lg),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.cast_connected_rounded, color: colors.success),
                      const SizedBox(width: AppSpacing.sm),
                      Text(
                        'Set This Robot as Master (4-Digit Code)',
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Share this already-configured robot directly over Wi-Fi or LAN cable to clone onto other robots.',
                    style: TextStyle(fontSize: 12.5, color: colors.textSecondary),
                  ),
                  const SizedBox(height: AppSpacing.md),
                  if (masterActive) ...[
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
                      decoration: BoxDecoration(
                        color: colors.success.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: colors.success.withValues(alpha: 0.5)),
                      ),
                      child: Column(
                        children: [
                          Text(
                            masterCode.split('').join('  '),
                            style: TextStyle(
                              fontSize: 34,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 4,
                              color: colors.success,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Expires in ${(expiresSec / 60).floor()}m ${expiresSec % 60}s • Cloned $cloneCount time(s)',
                            style: TextStyle(fontSize: 12, color: colors.textSecondary),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    OutlinedButton.icon(
                      onPressed: _stopMaster,
                      icon: const Icon(Icons.stop_rounded),
                      label: const Text('Stop Master Session'),
                    ),
                  ] else
                    FilledButton.tonalIcon(
                      onPressed: _busy ? null : _startMaster,
                      icon: const Icon(Icons.qr_code_2_rounded),
                      label: const Text('Start Master & Generate 4-Digit Code'),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.md),

          // Card 3: Clone from Master (Enter 4-Digit Code)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.lg),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.content_copy_rounded, color: colors.primary),
                      const SizedBox(width: AppSpacing.sm),
                      Text(
                        'Clone from Master Robot',
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Enter the 4-digit code displayed on the Master robot. Existing maps, waypoints, zones, and lanes on this robot will be cleanly replaced (with automatic rollback on failure).',
                    style: TextStyle(fontSize: 12.5, height: 1.4, color: colors.textSecondary),
                  ),
                  const SizedBox(height: AppSpacing.md),
                  Row(
                    children: [
                      SizedBox(
                        width: 150,
                        child: TextField(
                          controller: _pinController,
                          maxLength: 4,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: '4-Digit Code',
                            hintText: '4829',
                            counterText: '',
                          ),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: TextField(
                          controller: _masterIpController,
                          decoration: const InputDecoration(
                            labelText: 'Master IP (optional)',
                            hintText: 'Auto-discover on network',
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.md),
                  FilledButton.icon(
                    onPressed: _busy ? null : _cloneFromMaster,
                    icon: const Icon(Icons.sync_rounded),
                    label: const Text('Clone & Update Robot'),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
