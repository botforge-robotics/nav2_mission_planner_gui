import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nav2_mission_planner/widgets/map/compass_hud.dart';

void main() {
  testWidgets('CompassHud renders bearing and NO IMU fallback', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CompassHud(
            compassHeadingRad: pi / 2,
            bearingDeg: 0.0,
            cardinal: 'N',
          ),
        ),
      ),
    );
    expect(find.text('COMPASS'), findsOneWidget);
    expect(find.text('000° N'), findsOneWidget);

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CompassHud(
            compassHeadingRad: null,
          ),
        ),
      ),
    );
    expect(find.text('NO IMU'), findsOneWidget);
  });
}
