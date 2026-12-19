import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/fleet_provider.dart';
import '../app_shell/app_shell.dart';

/// Prompts for Fleet Server host/port + credentials, enables Fleet Mode,
/// authenticates, and optionally navigates straight to [AppShell] (used when
/// entering Fleet Mode from Setup or Connecting screens without a physical robot).
Future<bool> showFleetServerConnectDialog(
  BuildContext context, {
  bool navigateToShell = false,
}) async {
  final fleet = context.read<FleetProvider>();
  final hostCtrl = TextEditingController(text: fleet.fleetServerHost);
  final portCtrl = TextEditingController(text: fleet.fleetServerPort.toString());
  final userCtrl = TextEditingController(text: 'admin');
  final passCtrl = TextEditingController(text: 'navpro-admin');
  String? err;
  bool busy = false;

  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDlgState) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.hub_rounded, color: Colors.blue),
            SizedBox(width: 8),
            Text('Connect to Fleet Server'),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: TextField(
                      controller: hostCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Server Host / IP',
                        hintText: 'localhost',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: portCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'Port',
                        hintText: '80',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: userCtrl,
                decoration: const InputDecoration(labelText: 'Username'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: passCtrl,
                obscureText: true,
                decoration: const InputDecoration(labelText: 'Password'),
              ),
              if (err != null) ...[
                const SizedBox(height: 10),
                Text(
                  err!,
                  style: const TextStyle(color: Colors.red, fontSize: 12),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: busy ? null : () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: busy
                ? null
                : () async {
                    final host = hostCtrl.text.trim();
                    final port = int.tryParse(portCtrl.text.trim()) ?? 80;
                    if (host.isEmpty) {
                      setDlgState(() => err = 'Host is required');
                      return;
                    }
                    setDlgState(() {
                      busy = true;
                      err = null;
                    });
                    fleet.setFleetMode(true, host: host, port: port);
                    final loggedIn = await fleet.login(
                      userCtrl.text.trim(),
                      passCtrl.text,
                    );
                    if (!ctx.mounted) return;
                    if (loggedIn) {
                      Navigator.pop(ctx, true);
                    } else {
                      setDlgState(() {
                        busy = false;
                        err = fleet.error ?? 'Login failed';
                      });
                    }
                  },
            child: busy
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Text('Connect'),
          ),
        ],
      ),
    ),
  );

  if (ok == true && navigateToShell && context.mounted) {
    Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const AppShell()),
      (route) => false,
    );
  }
  return ok == true;
}
