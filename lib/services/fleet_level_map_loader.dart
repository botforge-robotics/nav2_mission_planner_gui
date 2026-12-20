import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:geometry_msgs/msg.dart' as geometry_msgs;
import 'package:http/http.dart' as http;
import 'package:nav_msgs/msg.dart' as nav_msgs;

import '../models/fleet_models.dart';
import '../providers/fleet_provider.dart';

/// Downloads a floor's `floorplan.png` from `navpro-fleet-server` and converts
/// it into a ROS `nav_msgs.OccupancyGrid` using [FleetLevelInfo.metersPerPixel],
/// [FleetLevelInfo.originX], and [FleetLevelInfo.originY].
class FleetLevelMapLoader {
  static final Map<String, nav_msgs.OccupancyGrid> _cache = {};

  static void invalidate([String? levelId]) {
    if (levelId == null) {
      _cache.clear();
    } else {
      _cache.remove(levelId);
    }
  }

  static Future<nav_msgs.OccupancyGrid?> loadLevelGrid(
    FleetProvider fleet,
    FleetLevelInfo level, {
    bool forceRefresh = false,
  }) async {
    if (level.imageUrl.isEmpty) return null;
    final cacheKey =
        '${level.id}:${level.imageUrl}:${level.originX}:${level.originY}:${level.metersPerPixel}';
    if (!forceRefresh && _cache.containsKey(cacheKey)) {
      return _cache[cacheKey];
    }

    final uri = level.imageUrl.startsWith('http')
        ? Uri.parse(level.imageUrl)
        : Uri.parse(
            'http://${fleet.fleetServerHost}:${fleet.fleetServerPort}${level.imageUrl}',
          );

    try {
      final headers = <String, String>{};
      final token = fleet.api?.token;
      if (token != null && token.isNotEmpty) {
        headers['Authorization'] = 'Bearer $token';
      }
      final resp =
          await http.get(uri, headers: headers).timeout(const Duration(seconds: 6));
      if (resp.statusCode != 200 || resp.bodyBytes.isEmpty) return null;

      final codec = await ui.instantiateImageCodec(resp.bodyBytes);
      final frame = await codec.getNextFrame();
      final uiImg = frame.image;
      final byteData = await uiImg.toByteData(format: ui.ImageByteFormat.rawRgba);
      final w = uiImg.width;
      final h = uiImg.height;
      uiImg.dispose();
      if (byteData == null || w < 1 || h < 1) return null;

      final rgba = byteData.buffer.asUint8List();
      final data = Int8List(w * h);
      // PNG row 0 is top of image; ROS OccupancyGrid row 0 is bottom-left origin.
      for (int y = 0; y < h; y++) {
        final rosRow = h - 1 - y;
        for (int x = 0; x < w; x++) {
          final idx = (y * w + x) * 4;
          final luma =
              (0.299 * rgba[idx] + 0.587 * rgba[idx + 1] + 0.114 * rgba[idx + 2])
                  .round();
          int occ;
          if (luma < 70) {
            occ = 100; // wall / obstacle
          } else if (luma > 180) {
            occ = 0; // free space
          } else {
            occ = -1; // unknown
          }
          data[rosRow * w + x] = occ;
        }
      }

      final grid = nav_msgs.OccupancyGrid(
        info: nav_msgs.MapMetaData(
          resolution: level.metersPerPixel > 0 ? level.metersPerPixel : 0.05,
          width: w,
          height: h,
          origin: geometry_msgs.Pose(
            position: geometry_msgs.Point(
              x: level.originX,
              y: level.originY,
              z: 0.0,
            ),
          ),
        ),
        data: data.toList(),
      );
      _cache[cacheKey] = grid;
      return grid;
    } catch (e) {
      debugPrint('[FleetLevelMapLoader] failed for ${level.name}: $e');
      return null;
    }
  }
}
