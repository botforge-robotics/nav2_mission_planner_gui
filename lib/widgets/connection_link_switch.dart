import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/connection_provider.dart';
import '../services/robot_discovery_service.dart';
import '../services/sdk_api_service.dart';
import '../theme/app_theme.dart';

/// Shows a Wired (Ethernet) vs Wireless (Wi-Fi) connection switch whenever
/// the connected robot reports both interfaces online with distinct IPs.
class ConnectionLinkSwitch extends StatefulWidget {
  const ConnectionLinkSwitch({super.key, this.refreshToken = 0});

  final int refreshToken;

  /// Extracts wired and wireless IPs from `GET /api/v1/system/wifi/status`.
  static ({String? wifiIp, String? ethernetIp, bool bothAvailable})
      parseAvailableLinks(Map<String, dynamic> status) {
    final wifiOk = status['wifi_connected'] == true;
    final ethOk = status['ethernet_connected'] == true;
    final rawWifi = (status['wifi_ip'] as String?)?.trim() ?? '';
    final rawEth = (status['ethernet_ip'] as String?)?.trim() ?? '';
    final wifiIp = wifiOk && rawWifi.isNotEmpty ? rawWifi : null;
    final ethIp = ethOk && rawEth.isNotEmpty ? rawEth : null;
    return (
      wifiIp: wifiIp,
      ethernetIp: ethIp,
      bothAvailable: wifiIp != null && ethIp != null && wifiIp != ethIp,
    );
  }

  @override
  State<ConnectionLinkSwitch> createState() => _ConnectionLinkSwitchState();
}

class _ConnectionLinkSwitchState extends State<ConnectionLinkSwitch> {
  String? _lastIp;
  String? _wifiIp;
  String? _ethernetIp;
  bool _bothAvailable = false;
  bool _switching = false;
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    _pollTimer = Timer.periodic(const Duration(seconds: 10), (_) => _refresh());
  }

  @override
  void didUpdateWidget(covariant ConnectionLinkSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.refreshToken != oldWidget.refreshToken) {
      _refresh();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ip = context.read<ConnectionProvider>().robot?.ip;
    if (ip != _lastIp) {
      _lastIp = ip;
      _refresh();
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    final ip = _lastIp;
    if (ip == null || ip.isEmpty) return;
    try {
      final status = await SdkApiService(ip).wifiStatus();
      if (!mounted) return;
      final links = ConnectionLinkSwitch.parseAvailableLinks(status);
      setState(() {
        _wifiIp = links.wifiIp;
        _ethernetIp = links.ethernetIp;
        _bothAvailable = links.bothAvailable;
      });
    } catch (_) {
      // Non-fatal: keep last known state silently.
    }
  }

  Future<void> _switchTo({required bool useWired}) async {
    final targetIp = useWired ? _ethernetIp : _wifiIp;
    final conn = context.read<ConnectionProvider>();
    final currentIp = conn.robot?.ip;
    if (targetIp == null || targetIp.isEmpty || targetIp == currentIp) return;

    setState(() => _switching = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final reachable = await RobotDiscoveryService().probe(
        targetIp,
        timeout: const Duration(seconds: 2),
      );
      if (!mounted) return;
      if (reachable == null) {
        messenger?.showSnackBar(
          SnackBar(
            content: Text(
              'Cannot reach robot at $targetIp (${useWired ? 'Wired LAN' : 'Wireless Wi-Fi'}) from this device.',
            ),
            backgroundColor: AppColors.danger,
          ),
        );
        return;
      }
      await conn.updateRobotIp(targetIp);
      if (!mounted) return;
      _lastIp = targetIp;
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            'Switched to ${useWired ? 'Wired LAN' : 'Wireless Wi-Fi'} ($targetIp)',
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final robot = context.watch<ConnectionProvider>().robot;
    if (robot == null || !_bothAvailable) return const SizedBox.shrink();

    final colors = AppColors.of(context);
    final usingWired = robot.ip == _ethernetIp;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  usingWired ? Icons.cable_rounded : Icons.wifi_rounded,
                  color: AppColors.primary,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Connection Link',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      Text(
                        usingWired
                            ? 'Using Wired LAN ($_ethernetIp) · Wi-Fi ($_wifiIp) available'
                            : 'Using Wireless Wi-Fi ($_wifiIp) · Wired LAN ($_ethernetIp) available',
                        style: TextStyle(
                          color: colors.textSecondary,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                if (_switching)
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<bool>(
                segments: [
                  ButtonSegment<bool>(
                    value: true,
                    icon: const Icon(Icons.cable_rounded, size: 18),
                    label: Text('Wired (${_ethernetIp ?? ''})'),
                  ),
                  ButtonSegment<bool>(
                    value: false,
                    icon: const Icon(Icons.wifi_rounded, size: 18),
                    label: Text('Wireless (${_wifiIp ?? ''})'),
                  ),
                ],
                selected: {usingWired},
                onSelectionChanged: _switching
                    ? null
                    : (selection) => _switchTo(useWired: selection.first),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
