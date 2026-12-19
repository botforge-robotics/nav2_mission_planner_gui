import 'package:flutter/foundation.dart';

import 'sdk_api_service.dart';
import 'sdk_events_service.dart';

/// Shared app-wide fault/event controller combining:
/// 1. Persistent 15-day error logs fetched from `GET /api/v1/logs`
/// 2. Live real-time WebSocket events from `/api/v1/events`
class AlertsController extends ChangeNotifier {
  AlertsController._();

  static final instance = AlertsController._();

  SdkEventsService? _service;
  String? _forIp;
  final List<SdkEvent> events = [];
  bool _loadingHistory = false;

  bool get isConnected => _service?.isConnected ?? false;
  bool get isLoadingHistory => _loadingHistory;

  void ensureStarted(String robotIp) {
    if (_forIp == robotIp) return;
    _service?.dispose();
    events.clear();
    _forIp = robotIp;
    final service = SdkEventsService(robotIp);
    _service = service;
    service.events.listen((event) {
      events.insert(0, event);
      notifyListeners();
    });
    service.connectionChanges.listen((_) => notifyListeners());
    service.start();
    refreshFromRobot();
  }

  Future<void> refreshFromRobot() async {
    final ip = _forIp;
    if (ip == null || ip.isEmpty) return;
    _loadingHistory = true;
    notifyListeners();
    try {
      final res = await SdkApiService(ip).getErrorLogs(days: 15, limit: 500);
      final rawLogs = (res['logs'] as List?) ?? const [];
      final loaded = rawLogs
          .whereType<Map>()
          .map((m) => SdkEvent.fromPersistedLog(m.cast<String, dynamic>()))
          .toList();

      // Merge live events + persistent DB logs, deduplicating identical event/second pairs.
      final merged = <SdkEvent>[...loaded];
      for (final ev in events) {
        final dup = merged.any(
          (m) =>
              m.name == ev.name &&
              (m.receivedAt.difference(ev.receivedAt).inSeconds).abs() <= 2,
        );
        if (!dup) merged.add(ev);
      }
      merged.sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
      events
        ..clear()
        ..addAll(merged);
    } catch (_) {
      // Optional enrichment if SDK unreachable
    } finally {
      _loadingHistory = false;
      notifyListeners();
    }
  }

  Future<void> clear({bool cleanRobotLogs = true}) async {
    final ip = _forIp;
    events.clear();
    notifyListeners();
    if (cleanRobotLogs && ip != null && ip.isNotEmpty) {
      try {
        await SdkApiService(ip).cleanErrorLogs();
      } catch (_) {}
    }
  }
}
