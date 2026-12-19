import 'package:flutter_test/flutter_test.dart';
import 'package:nav2_mission_planner/models/fleet_models.dart';

void main() {
  group('FleetRobotInfo.fromJson', () {
    test('treats unprovisioned status as pending for commissioning', () {
      final r = FleetRobotInfo.fromJson({
        'id': 'r1',
        'name': 'mini_1',
        'serial': 'npm_192_168_0_101',
        'status': 'unprovisioned',
        'health': {
          'navMode': 'NAV_READY',
          'readyForTasks': true,
        },
        'levelId': 'lvl-1',
        'levelName': 'L1',
        'modelId': 'navpro_mini',
        'driveType': 'differential',
        'footprintRadius': 0.165,
        'footprintPolygon': [
          [0.08, 0.135],
          [0.08, -0.135],
          [-0.155, -0.135],
          [-0.155, 0.135],
        ],
        'capabilities': ['navigation', 'docking'],
      });

      expect(r.isPending, isTrue);
      expect(r.isActive, isFalse);
      expect(r.navMode, 'NAV_READY');
      expect(r.isTaskReady, isTrue);
      expect(r.levelName, 'L1');
      expect(r.modelId, 'navpro_mini');
      expect(r.driveType, 'differential');
      expect(r.footprintRadius, 0.165);
      expect(r.footprintPolygon, hasLength(4));
      expect(r.capabilities, containsAll(['navigation', 'docking']));
      expect(r.ip, '192.168.0.101');
    });

    test('defaults platform fields cleanly for legacy payloads', () {
      final r = FleetRobotInfo.fromJson({
        'id': 'r2',
        'serial': 'abc',
        'status': 'active',
        'pose': {'x': 1.5, 'y': -2.0, 'yaw': 0.5},
      });
      expect(r.isPending, isFalse);
      expect(r.isActive, isTrue);
      expect(r.modelId, 'navpro_mini');
      expect(r.driveType, 'differential');
      expect(r.footprintRadius, 0.165);
      expect(r.x, 1.5);
      expect(r.y, -2.0);
      expect(r.yaw, 0.5);
    });
  });

  group('FleetLevelInfo.fromJson', () {
    test('parses elevation and spatial origin fields', () {
      final lvl = FleetLevelInfo.fromJson({
        'id': 'l2',
        'name': 'L2',
        'buildingId': 'b1',
        'imageUrl': '/api/v1/site/files/maps/L2/floorplan.png',
        'metersPerPixel': 0.05,
        'originX': -4.2,
        'originY': -8.1,
        'elevation': 3.5,
      });
      expect(lvl.elevation, 3.5);
      expect(lvl.originX, -4.2);
      expect(lvl.originY, -8.1);
    });
  });
}
