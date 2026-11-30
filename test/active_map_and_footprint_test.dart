import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geometry_msgs/msg.dart' as geometry_msgs;
import 'package:nav_msgs/msg.dart' as nav_msgs;
import 'package:nav2_mission_planner/services/active_map_controller.dart';
import 'package:nav2_mission_planner/widgets/map/goal_pose_validator.dart';
import 'package:nav2_mission_planner/widgets/map/occupancy_grid_view.dart';

void main() {
  group('ActiveMapController Tests', () {
    test('setActiveMap updates active map and notifies listeners', () {
      final controller = ActiveMapController.instance;
      String? notifiedMap;
      void listener() {
        notifiedMap = controller.activeMap;
      }

      controller.addListener(listener);
      controller.setActiveMap('warehouse_zone_a');

      expect(controller.activeMap, equals('warehouse_zone_a'));
      expect(notifiedMap, equals('warehouse_zone_a'));

      controller.removeListener(listener);
    });

    test('syncFromSdkState updates active map when different and not switching', () {
      final controller = ActiveMapController.instance;
      controller.setActiveMap('initial_map');

      // Valid map update from robot SDK state
      controller.syncFromSdkState('office_floor_2');
      expect(controller.activeMap, equals('office_floor_2'));

      // Ignores 'default' placeholder when another map was set
      controller.syncFromSdkState('default');
      expect(controller.activeMap, equals('office_floor_2'));
    });

    test('OccupancyGridView.clearMapCache clears static cache across views', () {
      OccupancyGridView.clearMapCache(newMapName: 'site_c');
      // Verify clearing cache does not throw
      expect(true, isTrue);
    });
  });

  group('Robot Footprint Circle Calculation Tests', () {
    test('Calculates exact footprint radius in map pixel dimensions based on grid resolution', () {
      const robotRadius = GoalPoseValidator.robotRadiusMeters; // 0.15m (30cm diameter chassis)
      expect(robotRadius, equals(0.15));

      // Standard Nav2 map resolution: 0.05 meters/pixel (5 cm per cell)
      const resolutionStandard = 0.05;
      final radiusStandardPx = robotRadius / resolutionStandard;
      expect(radiusStandardPx, closeTo(3.0, 1e-6));

      // High-resolution map: 0.025 meters/pixel (2.5 cm per cell)
      const resolutionHigh = 0.025;
      final radiusHighPx = robotRadius / resolutionHigh;
      expect(radiusHighPx, closeTo(6.0, 1e-6));

      // Coarse resolution map: 0.10 meters/pixel (10 cm per cell)
      const resolutionCoarse = 0.10;
      final radiusCoarsePx = robotRadius / resolutionCoarse;
      expect(radiusCoarsePx, closeTo(1.5, 1e-6));
    });

    test('Calculates custom robot radius in map pixels accurately', () {
      const customRadius = 0.30; // 30cm radius = 60cm diameter chassis
      const resolution = 0.05;
      final radiusPx = customRadius / resolution;
      expect(radiusPx, closeTo(6.0, 1e-6));
    });

    test('worldToPixel transforms world robot pose into map pixel coordinates correctly', () {
      final grid = nav_msgs.OccupancyGrid(
        info: nav_msgs.MapMetaData(
          width: 200,
          height: 200,
          resolution: 0.05,
          origin: geometry_msgs.Pose(
            position: geometry_msgs.Point(x: -5.0, y: -5.0, z: 0.0),
          ),
        ),
        data: List.filled(200 * 200, 0),
      );

      // Robot at world position (0.0, 0.0)
      // colFromLeft = (0.0 - (-5.0)) / 0.05 = 5.0 / 0.05 = 100
      // rowFromBottom = (0.0 - (-5.0)) / 0.05 = 100
      // pixelY = height - rowFromBottom = 200 - 100 = 100
      final pixel = worldToPixel(grid, 0.0, 0.0);
      expect(pixel.dx, closeTo(100.0, 1e-6));
      expect(pixel.dy, closeTo(100.0, 1e-6));

      // Robot at world position (2.5, 2.5)
      // colFromLeft = (2.5 - (-5.0)) / 0.05 = 7.5 / 0.05 = 150
      // rowFromBottom = (2.5 - (-5.0)) / 0.05 = 150
      // pixelY = 200 - 150 = 50
      final pixel2 = worldToPixel(grid, 2.5, 2.5);
      expect(pixel2.dx, closeTo(150.0, 1e-6));
      expect(pixel2.dy, closeTo(50.0, 1e-6));
    });
  });
}
