import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/connection_provider.dart';
import '../../services/sdk_api_service.dart';
import '../../theme/app_theme.dart';
import '../../widgets/map/occupancy_grid_view.dart';

enum _BrushTool { drawObstacle, eraseObstacle }

/// 2-tool circular brush map editor for cleaning noise or drawing obstacle lines.
///
/// - Draw Obstacle: paints occupied cells (`0`)
/// - Erase Obstacle: paints free-space cells (`254`, never unknown `205`)
class MapEditorScreen extends StatefulWidget {
  const MapEditorScreen({super.key, required this.mapName});

  final String mapName;

  @override
  State<MapEditorScreen> createState() => _MapEditorScreenState();
}

class _MapEditorScreenState extends State<MapEditorScreen> {
  bool _loading = true;
  bool _saving = false;
  bool _cleaning = false;
  bool _rotating = false;
  String? _error;

  int _width = 0;
  int _height = 0;
  double _resolution = 0.05;
  double _northYawRad = math.pi / 2;
  Uint8List? _grid;
  final List<Uint8List> _undoStack = [];
  ui.Image? _image;

  _BrushTool _tool = _BrushTool.eraseObstacle;
  double _brushRadiusPx = 3.0;
  Offset? _hoverGridPos;
  Offset? _lastPaintGridPos;
  bool _dirty = false;

  final TransformationController _transform = TransformationController();
  bool _fittedOnce = false;

  SdkApiService? _sdk() {
    final ip = context.read<ConnectionProvider>().robot?.ip;
    if (ip == null || ip.isEmpty) return null;
    return SdkApiService(ip);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadGrid());
  }

  @override
  void dispose() {
    _image?.dispose();
    _transform.dispose();
    super.dispose();
  }

  Future<void> _loadGrid() async {
    final sdk = _sdk();
    if (sdk == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Not connected to robot';
        });
      }
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await sdk.getMapGrid(widget.mapName);
      final w = (res['width'] as num).toInt();
      final h = (res['height'] as num).toInt();
      final resolution = (res['resolution'] as num?)?.toDouble() ?? 0.05;
      final northYaw = (res['north_yaw'] as num?)?.toDouble() ?? (math.pi / 2);
      final bytes = base64Decode(res['data_b64'] as String);
      if (!mounted) return;
      _grid = Uint8List.fromList(bytes);
      _width = w;
      _height = h;
      _resolution = resolution;
      _northYawRad = northYaw;
      _undoStack.clear();
      _dirty = false;
      await _rebuildImage();
      if (mounted) {
        setState(() => _loading = false);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Failed to load map: $e';
      });
    }
  }

  Future<void> _rebuildImage() async {
    final g = _grid;
    if (g == null || _width <= 0 || _height <= 0) return;
    final rgba = Uint8List(_width * _height * 4);
    for (int i = 0; i < g.length; i++) {
      final v = g[i];
      int r, gr, b;
      if (v < 50) {
        // Occupied obstacle (crisp dark slate)
        r = 18;
        gr = 24;
        b = 34;
      } else if (v > 230) {
        // Free space (clean white)
        r = 248;
        gr = 250;
        b = 252;
      } else {
        // Unknown space (muted gray)
        r = 180;
        gr = 188;
        b = 198;
      }
      final o = i * 4;
      rgba[o] = r;
      rgba[o + 1] = gr;
      rgba[o + 2] = b;
      rgba[o + 3] = 255;
    }

    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      rgba,
      _width,
      _height,
      ui.PixelFormat.rgba8888,
      (img) => completer.complete(img),
    );
    final img = await completer.future;
    if (!mounted) {
      img.dispose();
      return;
    }
    _image?.dispose();
    setState(() => _image = img);
  }

  void _pushUndo() {
    final g = _grid;
    if (g == null) return;
    if (_undoStack.length >= 25) _undoStack.removeAt(0);
    _undoStack.add(Uint8List.fromList(g));
  }

  void _undo() async {
    if (_undoStack.isEmpty) return;
    _grid = _undoStack.removeLast();
    _dirty = true;
    await _rebuildImage();
  }

  void _paintCircle(double cx, double cy) {
    final g = _grid;
    if (g == null) return;
    final r = _brushRadiusPx;
    final r2 = r * r;
    final minX = (cx - r).floor().clamp(0, _width - 1);
    final maxX = (cx + r).ceil().clamp(0, _width - 1);
    final minY = (cy - r).floor().clamp(0, _height - 1);
    final maxY = (cy + r).ceil().clamp(0, _height - 1);
    final val = _tool == _BrushTool.drawObstacle ? 0 : 254;

    for (int y = minY; y <= maxY; y++) {
      final dy = y - cy;
      final rowOff = y * _width;
      for (int x = minX; x <= maxX; x++) {
        final dx = x - cx;
        if (dx * dx + dy * dy <= r2) {
          g[rowOff + x] = val;
        }
      }
    }
  }

  void _paintLine(Offset from, Offset to) {
    final dist = (to - from).distance;
    final step = (_brushRadiusPx * 0.4).clamp(0.5, 2.0);
    final steps = (dist / step).ceil().clamp(1, 500);
    for (int i = 0; i <= steps; i++) {
      final t = i / steps;
      _paintCircle(
        from.dx + (to.dx - from.dx) * t,
        from.dy + (to.dy - from.dy) * t,
      );
    }
  }

  Offset _sceneToGrid(Offset viewportPos) {
    final inv = Matrix4.inverted(_transform.value);
    return MatrixUtils.transformPoint(inv, viewportPos);
  }

  Future<void> _save() async {
    final sdk = _sdk();
    final g = _grid;
    if (sdk == null || g == null) return;
    setState(() => _saving = true);
    try {
      await sdk.saveMapGrid(widget.mapName, base64Encode(g));
      OccupancyGridView.clearMapCache(newMapName: widget.mapName);
      if (!mounted) return;
      setState(() {
        _saving = false;
        _dirty = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Map edits saved')),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Save failed: $e')),
      );
    }
  }

  Future<void> _autoClean() async {
    final sdk = _sdk();
    if (sdk == null) return;
    setState(() => _cleaning = true);
    try {
      if (_dirty && _grid != null) {
        await sdk.saveMapGrid(widget.mapName, base64Encode(_grid!));
      }
      final res = await sdk.postprocessMap(widget.mapName);
      OccupancyGridView.clearMapCache(newMapName: widget.mapName);
      await _loadGrid();
      if (!mounted) return;
      setState(() => _cleaning = false);
      final stats = res['stats'] as Map<String, dynamic>?;
      final removed = stats?['speckles_removed'] ?? 0;
      final smoothed = stats?['walls_smoothed'] ?? 0;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Auto-clean complete ($removed speckles removed, $smoothed wall edges smoothed)',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _cleaning = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Auto-clean failed: $e')),
      );
    }
  }

  Future<void> _rotateMap(double angleDeg) async {
    final sdk = _sdk();
    if (sdk == null || _rotating) return;
    setState(() => _rotating = true);
    try {
      if (_dirty && _grid != null) {
        await sdk.saveMapGrid(widget.mapName, base64Encode(_grid!));
        _dirty = false;
      }
      final res = await sdk.rotateMap(widget.mapName, angleDeg: angleDeg);
      _fittedOnce = false;
      OccupancyGridView.clearMapCache(newMapName: widget.mapName);
      await _loadGrid();
      if (!mounted) return;
      if (res['north_yaw'] is num) {
        _northYawRad = (res['north_yaw'] as num).toDouble();
      }
      setState(() => _rotating = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Rotated map ${angleDeg > 0 ? '+' : ''}${angleDeg.toStringAsFixed(0)}° (with waypoints, dock & zones)',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _rotating = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Rotate map failed: $e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final brushMeters = (_brushRadiusPx * _resolution).toStringAsFixed(2);

    return Scaffold(
      appBar: AppBar(
        title: Text('Edit Map — ${widget.mapName}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.undo_rounded),
            tooltip: 'Undo',
            onPressed: _undoStack.isEmpty ? null : _undo,
          ),
          IconButton(
            icon: _cleaning
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.auto_fix_high_rounded),
            tooltip: 'Auto-Clean Noise & Straighten Walls',
            onPressed: (_loading || _cleaning) ? null : _autoClean,
          ),
          const SizedBox(width: 4),
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton.icon(
              onPressed: (_loading || _saving) ? null : _save,
              icon: _saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save_rounded, size: 18),
              label: const Text('Save'),
            ),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(child: Text(_error!, style: TextStyle(color: colors.danger)))
              : Column(
                  children: [
                    // 2-Tool Brush Bar + Adjustable Circular Size
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: colors.surface,
                        border: Border(bottom: BorderSide(color: colors.border)),
                      ),
                      child: Wrap(
                        spacing: 12,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          SegmentedButton<_BrushTool>(
                            segments: const [
                              ButtonSegment(
                                value: _BrushTool.drawObstacle,
                                icon: Icon(Icons.edit_rounded, size: 18),
                                label: Text('Draw Obstacle'),
                              ),
                              ButtonSegment(
                                value: _BrushTool.eraseObstacle,
                                icon: Icon(Icons.cleaning_services_rounded, size: 18),
                                label: Text('Erase → Free Space'),
                              ),
                            ],
                            selected: {_tool},
                            onSelectionChanged: (s) => setState(() => _tool = s.first),
                          ),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                'Brush: ${_brushRadiusPx.toStringAsFixed(0)} px ($brushMeters m)',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: colors.textPrimary,
                                ),
                              ),
                              SizedBox(
                                width: 160,
                                child: Slider(
                                  value: _brushRadiusPx,
                                  min: 1.0,
                                  max: 15.0,
                                  divisions: 14,
                                  onChanged: (v) => setState(() => _brushRadiusPx = v),
                                ),
                              ),
                            ],
                          ),
                          Text(
                            'Left-drag: paint • Right-drag / Scroll: pan & zoom',
                            style: TextStyle(fontSize: 12, color: colors.textSecondary),
                          ),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                'Rotate Map:',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: colors.textPrimary,
                                ),
                              ),
                              const SizedBox(width: 6),
                              for (final deg in const [-90.0, -15.0, -5.0, -1.0, 1.0, 5.0, 15.0, 90.0, 180.0])
                                Padding(
                                  padding: const EdgeInsets.only(right: 4),
                                  child: OutlinedButton(
                                    onPressed: (_loading || _rotating) ? null : () => _rotateMap(deg),
                                    style: OutlinedButton.styleFrom(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                      minimumSize: Size.zero,
                                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                    ),
                                    child: Text(
                                      deg == 180.0
                                          ? '180°'
                                          : '${deg > 0 ? '+' : ''}${deg.toInt()}°',
                                      style: const TextStyle(fontSize: 11),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: Stack(
                        children: [
                          LayoutBuilder(
                        builder: (context, constraints) {
                          if (!_fittedOnce && _width > 0 && _height > 0) {
                            _fittedOnce = true;
                            final sx = constraints.maxWidth / _width;
                            final sy = constraints.maxHeight / _height;
                            final scale = (sx < sy ? sx : sy) * 0.92;
                            final tx = (constraints.maxWidth - _width * scale) / 2;
                            final ty = (constraints.maxHeight - _height * scale) / 2;
                            _transform.value = Matrix4.identity()
                              ..translateByDouble(tx, ty, 0.0, 1.0)
                              ..scaleByDouble(scale, scale, 1.0, 1.0);
                          }
                          return MouseRegion(
                            cursor: SystemMouseCursors.none,
                            onHover: (ev) => setState(
                              () => _hoverGridPos = _sceneToGrid(ev.localPosition),
                            ),
                            onExit: (_) => setState(() => _hoverGridPos = null),
                            child: Listener(
                              onPointerDown: (ev) {
                                if (ev.buttons == kPrimaryButton) {
                                  _pushUndo();
                                  final pt = _sceneToGrid(ev.localPosition);
                                  _lastPaintGridPos = pt;
                                  _paintCircle(pt.dx, pt.dy);
                                  _dirty = true;
                                  _rebuildImage();
                                }
                              },
                              onPointerMove: (ev) {
                                final pt = _sceneToGrid(ev.localPosition);
                                setState(() => _hoverGridPos = pt);
                                if (ev.buttons == kPrimaryButton) {
                                  final from = _lastPaintGridPos ?? pt;
                                  _paintLine(from, pt);
                                  _lastPaintGridPos = pt;
                                  _dirty = true;
                                  _rebuildImage();
                                } else if (ev.buttons == kSecondaryButton ||
                                    ev.buttons == kMiddleMouseButton) {
                                  _transform.value = Matrix4.identity()
                                    ..translateByDouble(ev.delta.dx, ev.delta.dy, 0.0, 1.0)
                                    ..multiply(_transform.value);
                                }
                              },
                              onPointerUp: (_) => _lastPaintGridPos = null,
                              onPointerSignal: (ev) {
                                if (ev is PointerScrollEvent) {
                                  final factor = ev.scrollDelta.dy < 0 ? 1.12 : 0.89;
                                  final p = ev.localPosition;
                                  _transform.value = Matrix4.identity()
                                    ..translateByDouble(p.dx, p.dy, 0.0, 1.0)
                                    ..scaleByDouble(factor, factor, 1.0, 1.0)
                                    ..translateByDouble(-p.dx, -p.dy, 0.0, 1.0)
                                    ..multiply(_transform.value);
                                }
                              },
                              child: ClipRect(
                                child: CustomPaint(
                                  size: constraints.biggest,
                                  painter: _MapEditorPainter(
                                    image: _image,
                                    transform: _transform.value,
                                    hoverGridPos: _hoverGridPos,
                                    brushRadiusPx: _brushRadiusPx,
                                    isDrawTool: _tool == _BrushTool.drawObstacle,
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                          Positioned(
                            right: 12,
                            bottom: 12,
                            child: IgnorePointer(
                              child: NewsCompassBadge(northYawRad: _northYawRad),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
    );
  }
}

class _MapEditorPainter extends CustomPainter {
  _MapEditorPainter({
    required this.image,
    required this.transform,
    required this.hoverGridPos,
    required this.brushRadiusPx,
    required this.isDrawTool,
  });

  final ui.Image? image;
  final Matrix4 transform;
  final Offset? hoverGridPos;
  final double brushRadiusPx;
  final bool isDrawTool;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFF0F172A));
    final img = image;
    if (img == null) return;

    canvas.save();
    canvas.transform(transform.storage);
    canvas.drawImage(
      img,
      Offset.zero,
      Paint()..filterQuality = FilterQuality.none,
    );

    if (hoverGridPos != null) {
      final color = isDrawTool ? const Color(0xFFEF4444) : const Color(0xFF10B981);
      canvas.drawCircle(
        hoverGridPos!,
        brushRadiusPx,
        Paint()
          ..color = color.withValues(alpha: 0.25)
          ..style = PaintingStyle.fill,
      );
      canvas.drawCircle(
        hoverGridPos!,
        brushRadiusPx,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.35,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _MapEditorPainter old) => true;
}
