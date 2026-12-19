import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/connection_provider.dart';
import '../../providers/setup_flow_controller.dart';
import '../../services/provisioning_service.dart';
import '../../services/robot_connection_store.dart';
import '../../services/rosbridge_probe.dart';
import '../../services/sdk_api_service.dart';
import '../../theme/app_theme.dart';
import 'setup_ap_hotspot_screen.dart';
import 'setup_dock_map_screen.dart';
import 'setup_scaffold.dart';

/// Opens the actual rosbridge WebSocket via ros2_api's Ros2 client (through
/// probeRosbridge) — the same vendored connection layer the rest of the
/// app will use, not a separate one built just for setup. The connection is
/// closed again once confirmed; a full app owning a persistent connection
/// is the job of ConnectionProvider, which owns it from here on — Splash no
/// longer pre-probes with this same helper itself (see its own doc: that
/// was misreading a saved robot that's simply unreachable *right now* as
/// never having been set up at all).
class SetupRobotScreen extends StatefulWidget {
  const SetupRobotScreen({super.key});

  @override
  State<SetupRobotScreen> createState() => _SetupRobotScreenState();
}

class _SetupRobotScreenState extends State<SetupRobotScreen> {
  String? _error;
  bool _connecting = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _connect());
  }

  Future<void> _connect() async {
    final robot = context.read<SetupFlowController>().selectedRobot;
    if (robot == null) {
      setState(() {
        _error = 'No robot selected.';
        _connecting = false;
      });
      return;
    }

    setState(() {
      _connecting = true;
      _error = null;
    });

    final ok = await probeRosbridge(robot.rosbridgeUrl);
    if (!mounted) return;

    if (ok) {
      await RobotConnectionStore()
          .save(SavedRobot(name: robot.name, ip: robot.ip));
      try {
        SdkApiService(robot.ip).updateSetupStatus(step: 2).catchError((_) => <String, dynamic>{});
      } catch (_) {}
      if (mounted) {
        context.read<ConnectionProvider>().reconnect();
      }
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => const SetupDockMapScreen()),
      );
    } else {
      // If rosbridge isn't running yet because the robot is still in setup
      // mode (e.g. connected over wired LAN 10.42.1.1), hand off to the
      // provisioning credentials form over the robot's IP.
      final portalBase = 'http://${robot.ip}';
      try {
        await ProvisioningService(portalBase: portalBase).fetchStatus();
        if (!mounted) return;
        context.read<SetupFlowController>().setPortalBase(portalBase);
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (_) => const SetupApHotspotScreen(startAtCredentials: true),
          ),
        );
        return;
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _error = 'Could not connect to ${robot.name}. Make sure it\'s still on '
            'the same network and try again.';
        _connecting = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final robot = context.watch<SetupFlowController>().selectedRobot;
    return SetupScaffold(
      step: 3,
      totalSteps: 5,
      title: 'Robot Connection',
      subtitle:
          _connecting && robot != null ? 'Connecting to ${robot.name}…' : null,
      primaryLabel: _error != null ? 'Retry' : null,
      onPrimary: _error != null ? _connect : null,
      onBack: () => Navigator.of(context).maybePop(),
      backLabel: 'Back to Robot List',
      child: Center(
        child: _error != null
            ? Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.wifi_tethering_error_rounded,
                      size: 48, color: AppColors.danger),
                  const SizedBox(height: AppSpacing.md),
                  Text(
                    _error!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: AppColors.textSecondary),
                  ),
                ],
              )
            : const CircularProgressIndicator(),
      ),
    );
  }
}
