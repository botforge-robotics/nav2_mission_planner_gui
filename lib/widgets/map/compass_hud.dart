import 'dart:math';

import 'package:flutter/material.dart';

import '../../theme/app_theme.dart';

/// Compact live magnetic compass rose overlay for the Teleop occupancy grid.
///
/// Displays:
/// - Circular compass dial with N/E/S/W ticks
/// - Rotating red North pointer (reflects [compassHeadingRad] in ENU radians)
/// - Crisp bearing readout (e.g. `042° NE`)
class CompassHud extends StatelessWidget {
  const CompassHud({
    super.key,
    required this.compassHeadingRad,
    this.bearingDeg,
    this.cardinal = '—',
  });

  /// ENU heading in radians (`0 = East`, `pi/2 = North`), or null if no IMU data.
  final double? compassHeadingRad;
  final double? bearingDeg;
  final String cardinal;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final hasData = compassHeadingRad != null;
    final degText = bearingDeg != null
        ? '${bearingDeg!.round().toString().padLeft(3, '0')}° $cardinal'
        : 'NO IMU';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: colors.surface.withValues(alpha: 0.88),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: colors.border.withValues(alpha: 0.7),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.18),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 34,
            height: 34,
            child: CustomPaint(
              painter: _CompassDialPainter(
                enuHeadingRad: compassHeadingRad,
                hasData: hasData,
                ringColor: colors.border,
                tickColor: colors.textSecondary,
                northColor: colors.danger,
                southColor: colors.textSecondary,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'COMPASS',
                style: TextStyle(
                  fontSize: 9,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.8,
                  color: colors.textSecondary,
                ),
              ),
              Text(
                degText,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: hasData ? colors.textPrimary : colors.textSecondary,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CompassDialPainter extends CustomPainter {
  const _CompassDialPainter({
    required this.enuHeadingRad,
    required this.hasData,
    required this.ringColor,
    required this.tickColor,
    required this.northColor,
    required this.southColor,
  });

  final double? enuHeadingRad;
  final bool hasData;
  final Color ringColor;
  final Color tickColor;
  final Color northColor;
  final Color southColor;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final r = min(size.width, size.height) / 2 - 1.5;

    // Outer ring
    canvas.drawCircle(
      center,
      r,
      Paint()
        ..color = ringColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4,
    );

    // 4 cardinal ticks (N, E, S, W)
    final tickPaint = Paint()
      ..color = tickColor.withValues(alpha: 0.7)
      ..strokeWidth = 1.2;
    for (int i = 0; i < 4; i++) {
      final a = i * pi / 2;
      final p1 = center + Offset(cos(a) * (r - 3.5), sin(a) * (r - 3.5));
      final p2 = center + Offset(cos(a) * r, sin(a) * r);
      canvas.drawLine(p1, p2, tickPaint);
    }

    // Needle rotation:
    // Bearing clockwise from North = (90 deg - ENU_deg).
    // When robot faces North (ENU = +pi/2), North needle points straight UP (-pi/2 on canvas).
    // If robot turns right (East, ENU = 0), North is 90 deg CCW to the left (-pi on canvas).
    final enu = enuHeadingRad ?? (pi / 2);
    final northAngleCanvas = -(pi / 2) - ((pi / 2) - enu);
    final southAngleCanvas = northAngleCanvas + pi;

    final needleLen = r - 4.0;
    final sideLen = 3.2;

    // North (red) triangle
    final nTip = center + Offset(cos(northAngleCanvas) * needleLen, sin(northAngleCanvas) * needleLen);
    final nL = center + Offset(cos(northAngleCanvas + pi / 2) * sideLen, sin(northAngleCanvas + pi / 2) * sideLen);
    final nR = center + Offset(cos(northAngleCanvas - pi / 2) * sideLen, sin(northAngleCanvas - pi / 2) * sideLen);
    final northPath = Path()
      ..moveTo(nTip.dx, nTip.dy)
      ..lineTo(nL.dx, nL.dy)
      ..lineTo(nR.dx, nR.dy)
      ..close();
    canvas.drawPath(
      northPath,
      Paint()..color = hasData ? northColor : northColor.withValues(alpha: 0.35),
    );

    // South (muted) triangle
    final sTip = center + Offset(cos(southAngleCanvas) * needleLen, sin(southAngleCanvas) * needleLen);
    final southPath = Path()
      ..moveTo(sTip.dx, sTip.dy)
      ..lineTo(nL.dx, nL.dy)
      ..lineTo(nR.dx, nR.dy)
      ..close();
    canvas.drawPath(
      southPath,
      Paint()..color = southColor.withValues(alpha: hasData ? 0.55 : 0.25),
    );

    // Center pivot dot
    canvas.drawCircle(center, 1.8, Paint()..color = tickColor);
  }

  @override
  bool shouldRepaint(covariant _CompassDialPainter oldDelegate) =>
      oldDelegate.enuHeadingRad != enuHeadingRad ||
      oldDelegate.hasData != hasData ||
      oldDelegate.ringColor != ringColor;
}
