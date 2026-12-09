import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:nav_msgs/msg.dart' as nav_msgs;
import '../../models/map_zone.dart';

/// Validation category for a candidate navigation goal pose.
enum GoalSpaceValidationType {
  valid,
  unknownSpace,
  obstacle,
  restrictedZone,
  dockLockZone,
  outOfBounds,
  noMapLoaded;

  Color get color => switch (this) {
        GoalSpaceValidationType.valid => const Color(0xFF10B981), // Emerald
        GoalSpaceValidationType.unknownSpace => const Color(0xFFF59E0B), // Amber
        GoalSpaceValidationType.obstacle => const Color(0xFFEF4444), // Red
        GoalSpaceValidationType.restrictedZone => const Color(0xFFDC2626), // Strong Red
        GoalSpaceValidationType.dockLockZone => const Color(0xFFEA580C), // Safety Orange-Red
        GoalSpaceValidationType.outOfBounds => const Color(0xFFF97316), // Orange
        GoalSpaceValidationType.noMapLoaded => const Color(0xFF6B7280), // Gray
      };

  IconData get icon => switch (this) {
        GoalSpaceValidationType.valid => Icons.check_circle_rounded,
        GoalSpaceValidationType.unknownSpace => Icons.help_outline_rounded,
        GoalSpaceValidationType.obstacle => Icons.dangerous_rounded,
        GoalSpaceValidationType.restrictedZone => Icons.block_rounded,
        GoalSpaceValidationType.dockLockZone => Icons.lock_rounded,
        GoalSpaceValidationType.outOfBounds => Icons.crop_free_rounded,
        GoalSpaceValidationType.noMapLoaded => Icons.map_outlined,
      };

  String get shortLabel => switch (this) {
        GoalSpaceValidationType.valid => 'Clear Space',
        GoalSpaceValidationType.unknownSpace => 'Unknown Space',
        GoalSpaceValidationType.obstacle => 'Obstacle / Wall',
        GoalSpaceValidationType.restrictedZone => 'Restricted Zone',
        GoalSpaceValidationType.dockLockZone => 'Dock Lock Zone',
        GoalSpaceValidationType.outOfBounds => 'Out of Bounds',
        GoalSpaceValidationType.noMapLoaded => 'No Map',
      };
}

/// Detailed result of map and costmap inspection for a candidate goal pose.
class GoalValidationResult {
  final bool isValid;
  final GoalSpaceValidationType type;
  final String message;
  final int? cellValue;

  const GoalValidationResult({
    required this.isValid,
    required this.type,
    required this.message,
    this.cellValue,
  });

  const GoalValidationResult.valid({this.message = 'Clear space — ready to navigate'})
      : isValid = true,
        type = GoalSpaceValidationType.valid,
        cellValue = 0;

  const GoalValidationResult.noMap()
      : isValid = false,
        type = GoalSpaceValidationType.noMapLoaded,
        message = 'No active map loaded yet',
        cellValue = null;
}

/// Evaluates whether a proposed navigation destination is safe to send to Nav2.
///
/// Prevents the robot from being sent into unmapped unknown territory (-1),
/// lethal obstacles / walls (>50 or cost >= 253), or restricted keep-out zones.
class GoalPoseValidator {
  /// Circular footprint radius (15 cm = 30 cm diameter).
  static const double robotRadiusMeters = 0.15;

  /// Checks whether world point `(x, y)` lies inside the Dock Safety Lock Zone
  /// (`x_rel` in `[-0.35, 0.60)` and `|y_rel| <= 0.70` around dock pose).
  static bool isInsideDockLockZone(
    double x,
    double y, {
    required double dockX,
    required double dockY,
    required double dockTheta,
    double standoff = 0.70,
  }) {
    final dx = x - dockX;
    final dy = y - dockY;
    final c = math.cos(dockTheta);
    final s = math.sin(dockTheta);
    final xRel = dx * c + dy * s;
    final yRel = -dx * s + dy * c;
    final longitudinalLimit = math.max(0.40, standoff - 0.10);
    final latLimit = math.max(0.60, standoff);
    return (xRel >= -0.35 && xRel < longitudinalLimit) && yRel.abs() <= latLimit;
  }

  static GoalValidationResult validate({
    required double x,
    required double y,
    nav_msgs.OccupancyGrid? grid,
    nav_msgs.OccupancyGrid? globalCostmap,
    List<MapZone>? zones,
    ({double x, double y, double theta})? dockPose,
  }) {
    // 1. Check Restricted / Keep-Out Zones
    if (zones != null) {
      final point = Offset(x, y);
      for (final zone in zones) {
        if (zone.type == ZoneType.restricted && zone.contains(point)) {
          return GoalValidationResult(
            isValid: false,
            type: GoalSpaceValidationType.restrictedZone,
            message: 'Target is inside Keep-Out Zone "${zone.name}"',
          );
        }
      }
    }

    // 1b. Check Dock Safety Lock Zone
    if (dockPose != null &&
        isInsideDockLockZone(
          x,
          y,
          dockX: dockPose.x,
          dockY: dockPose.y,
          dockTheta: dockPose.theta,
        )) {
      return const GoalValidationResult(
        isValid: false,
        type: GoalSpaceValidationType.dockLockZone,
        message: 'Target is inside the Dock Lock Zone',
      );
    }

    // 2. Validate against Base OccupancyGrid (if present)
    if (grid != null) {
      final res = grid.info.resolution;
      if (res > 0) {
        final origin = grid.info.origin.position;
        final col = ((x - origin.x) / res).floor();
        final row = ((y - origin.y) / res).floor();
        final width = grid.info.width;
        final height = grid.info.height;

        if (col < 0 || col >= width || row < 0 || row >= height) {
          return const GoalValidationResult(
            isValid: false,
            type: GoalSpaceValidationType.outOfBounds,
            message: 'Target is outside map boundaries',
          );
        }

        final cellIdx = row * width + col;
        if (cellIdx >= 0 && cellIdx < grid.data.length) {
          final cellVal = grid.data[cellIdx];
          if (cellVal < 0) {
            return GoalValidationResult(
              isValid: false,
              type: GoalSpaceValidationType.unknownSpace,
              message: 'Target is in unknown / unexplored territory',
              cellValue: cellVal,
            );
          } else if (cellVal > 50) {
            return GoalValidationResult(
              isValid: false,
              type: GoalSpaceValidationType.obstacle,
              message: 'Target is inside a wall or obstacle ($cellVal% occupancy)',
              cellValue: cellVal,
            );
          }
        }

        // Footprint clearance check: ensure robot circular footprint doesn't overlap lethal obstacle
        final cellRadius = (robotRadiusMeters / res).ceil();
        for (int dy = -cellRadius; dy <= cellRadius; dy++) {
          for (int dx = -cellRadius; dx <= cellRadius; dx++) {
            if (dx * dx + dy * dy <= cellRadius * cellRadius) {
              final c = col + dx;
              final r = row + dy;
              if (c >= 0 && c < width && r >= 0 && r < height) {
                final idx = r * width + c;
                if (idx < grid.data.length) {
                  final v = grid.data[idx];
                  if (v > 65) {
                    return GoalValidationResult(
                      isValid: false,
                      type: GoalSpaceValidationType.obstacle,
                      message: 'Robot chassis boundary overlaps nearby obstacle',
                      cellValue: v,
                    );
                  }
                }
              }
            }
          }
        }
      }
    }

    // 3. Validate against Global Costmap (if available)
    if (globalCostmap != null) {
      final res = globalCostmap.info.resolution;
      if (res > 0) {
        final origin = globalCostmap.info.origin.position;
        final col = ((x - origin.x) / res).floor();
        final row = ((y - origin.y) / res).floor();
        final width = globalCostmap.info.width;
        final height = globalCostmap.info.height;

        if (col >= 0 && col < width && row >= 0 && row < height) {
          final idx = row * width + col;
          if (idx < globalCostmap.data.length) {
            final cost = globalCostmap.data[idx];
            // 255: NO_INFORMATION
            if (cost == 255 || cost < 0) {
              return GoalValidationResult(
                isValid: false,
                type: GoalSpaceValidationType.unknownSpace,
                message: 'Target is marked unknown in Nav2 costmap',
                cellValue: cost,
              );
            } else if (cost >= 253) {
              // 253: Inscribed obstacle, 254: Lethal obstacle
              return GoalValidationResult(
                isValid: false,
                type: GoalSpaceValidationType.obstacle,
                message: 'Target is in lethal/collision costmap zone',
                cellValue: cost,
              );
            }
          }
        }
      }
    }

    if (grid == null && globalCostmap == null) {
      return const GoalValidationResult.noMap();
    }

    return const GoalValidationResult.valid(message: 'Free space — safe to dispatch');
  }
}
