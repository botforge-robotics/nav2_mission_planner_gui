import 'package:flutter_test/flutter_test.dart';
import 'package:geometry_msgs/msg.dart' as geometry_msgs;
import 'package:nav_msgs/msg.dart' as nav_msgs;
import 'package:nav2_mission_planner/models/map_zone.dart';
import 'package:nav2_mission_planner/widgets/map/goal_pose_validator.dart';

void main() {
  group('GoalPoseValidator tests', () {
    late nav_msgs.OccupancyGrid testGrid;

    setUp(() {
      // 10x10 grid with 0.1m resolution (1.0m x 1.0m total), origin at (0, 0)
      testGrid = nav_msgs.OccupancyGrid()
        ..info = (nav_msgs.MapMetaData()
          ..resolution = 0.1
          ..width = 10
          ..height = 10
          ..origin = (geometry_msgs.Pose()
            ..position = (geometry_msgs.Point()..x = 0.0..y = 0.0..z = 0.0)
            ..orientation = (geometry_msgs.Quaternion()..w = 1.0)))
        ..data = List<int>.filled(100, 0); // All 0 (free space) initially
    });

    test('Validates safe target in free space as valid', () {
      final res = GoalPoseValidator.validate(x: 0.5, y: 0.5, grid: testGrid);
      expect(res.isValid, isTrue);
      expect(res.type, GoalSpaceValidationType.valid);
    });

    test('Rejects target outside map boundaries as outOfBounds', () {
      final res = GoalPoseValidator.validate(x: -0.5, y: 0.5, grid: testGrid);
      expect(res.isValid, isFalse);
      expect(res.type, GoalSpaceValidationType.outOfBounds);
    });

    test('Rejects target in unknown space (-1 in grid)', () {
      // Set cell at (0.5, 0.5) [col 5, row 5 => index 55] to -1
      testGrid.data[5 * 10 + 5] = -1;
      final res = GoalPoseValidator.validate(x: 0.55, y: 0.55, grid: testGrid);
      expect(res.isValid, isFalse);
      expect(res.type, GoalSpaceValidationType.unknownSpace);
    });

    test('Rejects target inside obstacle (>50 in grid)', () {
      // Set cell at (0.5, 0.5) to 100
      testGrid.data[5 * 10 + 5] = 100;
      final res = GoalPoseValidator.validate(x: 0.55, y: 0.55, grid: testGrid);
      expect(res.isValid, isFalse);
      expect(res.type, GoalSpaceValidationType.obstacle);
    });

    test('Rejects target inside a restricted keep-out zone', () {
      final restrictedZone = MapZone.createDefaultRectangle(
        map: 'test_map',
        center: const Offset(0.5, 0.5),
        width: 0.4,
        height: 0.4,
        type: ZoneType.restricted,
        name: 'Danger Zone',
      );

      final res = GoalPoseValidator.validate(
        x: 0.5,
        y: 0.5,
        grid: testGrid,
        zones: [restrictedZone],
      );
      expect(res.isValid, isFalse);
      expect(res.type, GoalSpaceValidationType.restrictedZone);
      expect(res.message, contains('Danger Zone'));
    });

    test('Rejects target when costmap marks cell lethal (254) or unknown (255)', () {
      final costmap = nav_msgs.OccupancyGrid()
        ..info = (nav_msgs.MapMetaData()
          ..resolution = 0.1
          ..width = 10
          ..height = 10
          ..origin = (geometry_msgs.Pose()
            ..position = (geometry_msgs.Point()..x = 0.0..y = 0.0..z = 0.0)
            ..orientation = (geometry_msgs.Quaternion()..w = 1.0)))
        ..data = List<int>.filled(100, 0);

      // Unknown space in costmap
      costmap.data[3 * 10 + 3] = 255;
      final resUnknown = GoalPoseValidator.validate(
        x: 0.35,
        y: 0.35,
        grid: testGrid,
        globalCostmap: costmap,
      );
      expect(resUnknown.isValid, isFalse);
      expect(resUnknown.type, GoalSpaceValidationType.unknownSpace);

      // Lethal obstacle in costmap
      costmap.data[4 * 10 + 4] = 254;
      final resObstacle = GoalPoseValidator.validate(
        x: 0.45,
        y: 0.45,
        grid: testGrid,
        globalCostmap: costmap,
      );
      expect(resObstacle.isValid, isFalse);
      expect(resObstacle.type, GoalSpaceValidationType.obstacle);
    });
  });
}
