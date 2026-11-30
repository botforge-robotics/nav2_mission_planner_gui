import 'package:flutter_test/flutter_test.dart';
import 'package:nav2_mission_planner/services/gamepad_service.dart';
import 'package:nav2_mission_planner/widgets/teleop/drive_pad.dart';

void main() {
  group('Motion Speed Defaults & Factory Reset Tests', () {
    test('DrivePad default speeds are 0.25 m/s linear and 0.50 rad/s angular', () {
      expect(DrivePad.defaultMaxLinear, equals(0.25));
      expect(DrivePad.defaultMaxAngular, equals(0.50));
      expect(DrivePad.defaultRotateAngular, equals(0.40));
    });

    test('GamepadService default speeds reflect calibrated values', () {
      final gamepad = GamepadService.instance;
      expect(gamepad.turboLinearSpeed, equals(0.25));
      expect(gamepad.turboAngularSpeed, equals(0.50));
    });
  });
}
