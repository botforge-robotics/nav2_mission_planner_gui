import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/connection_provider.dart';
import '../../services/robot_discovery_service.dart';
import '../../services/sdk_api_service.dart';
import '../../theme/app_theme.dart';
import '../../widgets/connection_link_switch.dart';
import '../../theme/breakpoints.dart';

/// Settings screen for configuring the robot's Wi-Fi network (even when
/// currently connected over wired LAN) and switching between Wired / Wireless.
class WifiSettingsScreen extends StatefulWidget {
  const WifiSettingsScreen({super.key});

  @override
  State<WifiSettingsScreen> createState() => _WifiSettingsScreenState();
}

class _WifiSettingsScreenState extends State<WifiSettingsScreen> {
  Map<String, dynamic>? _status;
  List<Map<String, dynamic>> _networks = [];
  bool _loadingStatus = true;
  bool _scanning = false;
  bool _connecting = false;
  String? _error;
  int _linkRefreshToken = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadAll());
  }

  SdkApiService? _sdk() {
    final ip = context.read<ConnectionProvider>().robot?.ip;
    if (ip == null || ip.isEmpty) return null;
    return SdkApiService(ip);
  }

  Future<void> _loadAll() async {
    await Future.wait([_refreshStatus(), _scanNetworks()]);
  }

  Future<void> _refreshStatus() async {
    final api = _sdk();
    if (api == null) return;
    if (mounted) setState(() => _loadingStatus = true);
    try {
      final st = await api.wifiStatus();
      if (!mounted) return;
      setState(() {
        _status = st;
        _error = null;
        _linkRefreshToken++;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loadingStatus = false);
    }
  }

  Future<void> _scanNetworks() async {
    final api = _sdk();
    if (api == null) return;
    if (mounted) setState(() => _scanning = true);
    try {
      final res = await api.wifiScan();
      if (!mounted) return;
      final list = (res['networks'] as List?)
              ?.whereType<Map>()
              .map((m) => m.cast<String, dynamic>())
              .toList() ??
          [];
      setState(() {
        _networks = list;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _promptConnect({String? initialSsid, bool protected = true}) async {
    final ssidCtrl = TextEditingController(text: initialSsid ?? '');
    final passCtrl = TextEditingController();
    bool obscure = true;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(
            initialSsid != null ? 'Connect to $initialSsid' : 'Join Wi-Fi Network',
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (initialSsid == null) ...[
                TextField(
                  controller: ssidCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Wi-Fi Name (SSID)',
                    prefixIcon: Icon(Icons.wifi_rounded),
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
              ],
              TextField(
                controller: passCtrl,
                obscureText: obscure,
                autofocus: initialSsid != null,
                decoration: InputDecoration(
                  labelText: protected ? 'Password' : 'Password (optional)',
                  prefixIcon: const Icon(Icons.lock_outline_rounded),
                  suffixIcon: IconButton(
                    icon: Icon(
                      obscure
                          ? Icons.visibility_off_rounded
                          : Icons.visibility_rounded,
                    ),
                    onPressed: () => setDialogState(() => obscure = !obscure),
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Connect'),
            ),
          ],
        ),
      ),
    );

    final ssid = ssidCtrl.text.trim();
    final password = passCtrl.text;
    ssidCtrl.dispose();
    passCtrl.dispose();
    if (confirmed != true || ssid.isEmpty || !mounted) return;

    await _connectWifi(ssid, password);
  }

  Future<void> _connectWifi(String ssid, String password) async {
    final api = _sdk();
    if (api == null) return;
    setState(() {
      _connecting = true;
      _error = null;
    });
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final res = await api.wifiConnect(ssid: ssid, password: password);
      if (!mounted) return;
      final newWifiIp = (res['wifi_ip'] as String?)?.trim() ?? '';
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            newWifiIp.isNotEmpty
                ? 'Robot joined "$ssid" ($newWifiIp)'
                : 'Robot joined "$ssid". Restarting services…',
          ),
        ),
      );
      // Wait for navpro-sdk's background restart (triggered at +2s) to finish
      // and wifi_connected to settle, polling until status succeeds.
      for (var i = 0; i < 6; i++) {
        await Future.delayed(const Duration(milliseconds: 1500));
        if (!mounted) return;
        final apiAfter = _sdk();
        if (apiAfter == null) break;
        try {
          final st = await apiAfter.wifiStatus();
          if (!mounted) return;
          setState(() {
            _status = st;
            _error = null;
            _linkRefreshToken++;
          });
          if (st['wifi_connected'] == true) break;
        } catch (_) {
          // SDK may still be restarting; keep polling.
        }
      }

      // If connected over wired LAN and Wi-Fi now has an IP, offer immediate switch.
      if (!mounted) return;
      final conn = context.read<ConnectionProvider>();
      final currentIp = conn.robot?.ip;
      final wifiIp = newWifiIp.isNotEmpty
          ? newWifiIp
          : ((_status?['wifi_ip'] as String?)?.trim() ?? '');
      if (wifiIp.isNotEmpty && currentIp != null && currentIp != wifiIp) {
        final switchNow = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Switch to Wi-Fi?'),
            content: Text(
              'The robot is now connected to "$ssid" at $wifiIp.\n\n'
              'Would you like to switch Mission Planner to Wi-Fi now so you can unplug the cable?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Stay on Wired'),
              ),
              FilledButton.icon(
                onPressed: () => Navigator.pop(ctx, true),
                icon: const Icon(Icons.wifi_rounded, size: 18),
                label: Text('Switch ($wifiIp)'),
              ),
            ],
          ),
        );
        if (switchNow == true && mounted) {
          final reachable = await RobotDiscoveryService().probe(
            wifiIp,
            timeout: const Duration(seconds: 3),
          );
          if (!mounted) return;
          if (reachable != null) {
            await conn.updateRobotIp(wifiIp);
            if (!mounted) return;
            await _refreshStatus();
            if (!mounted) return;
            messenger?.showSnackBar(
              SnackBar(content: Text('Switched to Wireless Wi-Fi ($wifiIp)')),
            );
          } else {
            messenger?.showSnackBar(
              SnackBar(
                content: Text(
                  'Could not reach $wifiIp from this device yet. Make sure you are on "$ssid".',
                ),
                backgroundColor: AppColors.warning,
              ),
            );
          }
        }
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Failed to join "$ssid": $e');
      messenger?.showSnackBar(
        SnackBar(
          content: Text('Failed to join "$ssid": $e'),
          backgroundColor: AppColors.danger,
        ),
      );
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final wifiOk = _status?['wifi_connected'] == true;
    final wifiSsid = (_status?['ssid'] as String?)?.trim() ?? '';
    final wifiIp = (_status?['wifi_ip'] as String?)?.trim() ?? '';
    final ethOk = _status?['ethernet_connected'] == true;
    final ethIp = (_status?['ethernet_ip'] as String?)?.trim() ?? '';

    return Scaffold(
      appBar: AppBar(
        title: const Text('Wi-Fi & Network'),
        actions: [
          IconButton(
            tooltip: 'Enter Wi-Fi manually',
            icon: const Icon(Icons.add_rounded),
            onPressed: _connecting ? null : () => _promptConnect(),
          ),
          IconButton(
            tooltip: 'Scan Wi-Fi',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: (_scanning || _connecting) ? null : _loadAll,
          ),
        ],
      ),
      body: SafeArea(
        child: CenteredFormColumn(
          maxWidth: 720,
          child: ListView(
            padding: const EdgeInsets.all(AppSpacing.lg),
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.router_rounded,
                              color: AppColors.primary),
                          const SizedBox(width: AppSpacing.sm),
                          Text(
                            'Robot Network Status',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          const Spacer(),
                          if (_loadingStatus || _connecting)
                            const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                        ],
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      _StatusRow(
                        icon: Icons.wifi_rounded,
                        label: 'Wireless (Wi-Fi)',
                        value: wifiOk
                            ? '${wifiSsid.isNotEmpty ? wifiSsid : 'Connected'} · $wifiIp'
                            : 'Not configured / disconnected',
                        active: wifiOk,
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      _StatusRow(
                        icon: Icons.cable_rounded,
                        label: 'Wired (Ethernet)',
                        value: ethOk ? 'Connected · $ethIp' : 'Unplugged',
                        active: ethOk,
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              ConnectionLinkSwitch(refreshToken: _linkRefreshToken),
              if (_error != null) ...[
                const SizedBox(height: AppSpacing.sm),
                Card(
                  color: AppColors.danger.withValues(alpha: 0.1),
                  child: Padding(
                    padding: const EdgeInsets.all(AppSpacing.md),
                    child: Text(
                      _error!,
                      style: const TextStyle(color: AppColors.danger),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: AppSpacing.md),
              Row(
                children: [
                  Text(
                    'Available Wi-Fi Networks',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const Spacer(),
                  if (_scanning)
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else
                    TextButton.icon(
                      onPressed: _connecting ? null : _scanNetworks,
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: const Text('Rescan'),
                    ),
                ],
              ),
              const SizedBox(height: AppSpacing.xs),
              if (_networks.isEmpty && !_scanning)
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.wifi_off_rounded),
                    title: const Text('No Wi-Fi networks found'),
                    subtitle: Text(
                      'Tap Rescan or use + to enter a hidden SSID.',
                      style: TextStyle(color: colors.textSecondary),
                    ),
                  ),
                )
              else
                ..._networks.map((net) {
                  final ssid = (net['ssid'] as String?) ?? '';
                  final signal = (net['signal'] as num?)?.toInt() ?? 0;
                  final isProtected = net['protected'] == true;
                  final isCurrent = wifiOk && ssid == wifiSsid;
                  return Card(
                    child: ListTile(
                      leading: Icon(
                        isCurrent ? Icons.wifi_rounded : Icons.wifi_rounded,
                        color: isCurrent ? AppColors.success : AppColors.primary,
                      ),
                      title: Text(ssid),
                      subtitle: Text(
                        isCurrent
                            ? 'Connected · $wifiIp'
                            : 'Signal $signal%${isProtected ? ' · Secured' : ' · Open'}',
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (isProtected)
                            Icon(Icons.lock_outline_rounded,
                                size: 16, color: colors.textSecondary),
                          const SizedBox(width: AppSpacing.xs),
                          const Icon(Icons.chevron_right_rounded),
                        ],
                      ),
                      onTap: _connecting
                          ? null
                          : () => _promptConnect(
                                initialSsid: ssid,
                                protected: isProtected,
                              ),
                    ),
                  );
                }),
            ],
          ),
        ),
      ),
    );
  }
}

class _StatusRow extends StatelessWidget {
  const _StatusRow({
    required this.icon,
    required this.label,
    required this.value,
    required this.active,
  });

  final IconData icon;
  final String label;
  final String value;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    return Row(
      children: [
        Icon(icon,
            size: 18, color: active ? AppColors.success : colors.textSecondary),
        const SizedBox(width: AppSpacing.sm),
        Text('$label: ', style: const TextStyle(fontWeight: FontWeight.w600)),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              color: active ? colors.textPrimary : colors.textSecondary,
            ),
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}
