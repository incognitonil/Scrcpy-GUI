/// Renders Android binary VectorDrawable, ShapeDrawable, and AdaptiveIcon
/// XML resources to PNG bytes using `dart:ui`.
library;

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../app_icon_cache.dart';
import 'arsc_parser.dart';

// ---------------------------------------------------------------------------
// Android attribute resource IDs used by VectorDrawable / ShapeDrawable
// ---------------------------------------------------------------------------

const int _attrWidth = 0x01010155;
const int _attrHeight = 0x01010156;
const int _attrAlpha = 0x0101031f;
const int _attrViewportWidth = 0x01010402;
const int _attrViewportHeight = 0x01010403;
const int _attrPathData = 0x01010405;
const int _attrFillColor = 0x01010406;
const int _attrStrokeColor = 0x01010407;
const int _attrStrokeWidth = 0x01010408;
const int _attrStrokeAlpha = 0x0101040b;
const int _attrFillAlpha = 0x0101040c;
const int _attrStrokeLineCap = 0x0101040d;
const int _attrStrokeLineJoin = 0x0101040e;
const int _attrStrokeMiterLimit = 0x0101040f;
const int _attrFillType = 0x0101051e;

const int _attrPivotX = 0x010101b5;
const int _attrPivotY = 0x010101b6;
const int _attrRotation = 0x01010326;
const int _attrScaleX = 0x01010324;
const int _attrScaleY = 0x01010325;
const int _attrTranslateX = 0x01010457;
const int _attrTranslateY = 0x01010458;

const int _attrDrawable = 0x01010199;
const int _attrSrc = 0x01010119;
const int _attrColor = 0x010101a5;
const int _attrRadius = 0x010101a8;
const int _attrShape = 0x0101019a;

const int _attrStartColor = 0x0101019d;
const int _attrEndColor = 0x0101019e;
const int _attrCenterColor = 0x0101020b;
const int _attrStartX = 0x010104cd;
const int _attrStartY = 0x010104ce;
const int _attrEndX = 0x010104cf;
const int _attrEndY = 0x010104d0;
const int _attrCenterX = 0x01010209;
const int _attrCenterY = 0x0101020a;
const int _attrGradientRadius = 0x010101a4;
const int _attrGradientType = 0x010101a1;
const int _attrOffset = 0x01010510;

const int _typeReference = 0x01;
const int _typeString = 0x03;
const int _typeFloat = 0x04;
const int _typeDimension = 0x05;
const int _typeDynamicReference = 0x07;
const int _typeIntDec = 0x10;
const int _typeIntHex = 0x11;
const int _typeIntColorArgb8 = 0x1c;
const int _typeIntColorRgb8 = 0x1d;
const int _typeIntColorArgb4 = 0x1e;
const int _typeIntColorRgb4 = 0x1f;

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Renders a binary `<vector>` XML [vectorNode] to PNG bytes of [size]x[size].
/// Returns null if the node is not a `<vector>` or has invalid dimensions.
Future<Uint8List?> renderVectorToPng({
  required BinaryXmlNode vectorNode,
  required List<Uint8List> arscTables,
  int size = 192,
}) async {
  if (vectorNode.name != 'vector') return null;

  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(
    recorder,
    ui.Rect.fromLTWH(0, 0, size.toDouble(), size.toDouble()),
  );
  final drew = drawVectorXml(
    canvas,
    ui.Size(size.toDouble(), size.toDouble()),
    vectorNode,
    arscTables,
  );
  if (!drew) return null;

  final picture = recorder.endRecording();
  final image = await picture.toImage(size, size);
  try {
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    return byteData?.buffer.asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
}

/// Renders an `<adaptive-icon>` XML [adaptiveIconNode] to a rounded-square
/// PNG of [size]x[size], compositing `<background>` and `<foreground>`.
///
/// Returns null if `<foreground>` could not be rendered.
Future<Uint8List?> renderAdaptiveIconToPng({
  required BinaryXmlNode adaptiveIconNode,
  required List<Uint8List> arscTables,
  required Future<Uint8List?> Function(String path) loadAssetBytes,
  int size = 192,
}) async {
  if (adaptiveIconNode.name != 'adaptive-icon') return null;

  final bgNode = adaptiveIconNode.childrenNamed('background').firstOrNull;
  final fgNode = adaptiveIconNode.childrenNamed('foreground').firstOrNull;
  if (fgNode == null) return null;

  final recorder = ui.PictureRecorder();
  final s = size.toDouble();
  final canvas = ui.Canvas(recorder, ui.Rect.fromLTWH(0, 0, s, s));

  // Android adaptive icon squircle/rounded-square clip + 108dp->72dp safe zone.
  canvas.save();
  canvas.clipRRect(
    ui.RRect.fromRectAndRadius(
      ui.Rect.fromLTWH(0, 0, s, s),
      ui.Radius.circular(s * 0.22),
    ),
  );

  final layerRect = ui.Rect.fromLTWH(-s * 0.25, -s * 0.25, s * 1.5, s * 1.5);

  if (bgNode != null) {
    await _drawAdaptiveLayer(
      canvas: canvas,
      rect: layerRect,
      layerNode: bgNode,
      arscTables: arscTables,
      loadAssetBytes: loadAssetBytes,
      depth: 0,
    );
  }

  final drewFg = await _drawAdaptiveLayer(
    canvas: canvas,
    rect: layerRect,
    layerNode: fgNode,
    arscTables: arscTables,
    loadAssetBytes: loadAssetBytes,
    depth: 0,
  );
  canvas.restore();

  if (!drewFg) {
    final pic = recorder.endRecording();
    pic.dispose();
    return null;
  }

  final picture = recorder.endRecording();
  final image = await picture.toImage(size, size);
  try {
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    return byteData?.buffer.asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
}

/// Draws a `<vector>` [root] into [canvas] scaled to [size].
bool drawVectorXml(
  ui.Canvas canvas,
  ui.Size size,
  BinaryXmlNode root,
  List<Uint8List> arscTables,
) {
  if (root.name != 'vector') return false;

  final vw = _readFloatAttr(root, 'viewportWidth', _attrViewportWidth) ??
      _readFloatAttr(root, 'width', _attrWidth) ??
      24.0;
  final vh = _readFloatAttr(root, 'viewportHeight', _attrViewportHeight) ??
      _readFloatAttr(root, 'height', _attrHeight) ??
      24.0;
  if (vw <= 0 || vh <= 0) return false;

  final rootAlpha = (_readFloatAttr(root, 'alpha', _attrAlpha) ?? 1.0)
      .clamp(0.0, 1.0);

  canvas.save();
  canvas.scale(size.width / vw, size.height / vh);
  if (rootAlpha < 1.0) {
    canvas.saveLayer(
      ui.Rect.fromLTWH(0, 0, vw, vh),
      ui.Paint()..color = ui.Color.fromRGBO(255, 255, 255, rootAlpha),
    );
  }

  var drewAnything = false;
  for (final child in root.children) {
    if (_drawVectorElement(canvas, child, arscTables)) {
      drewAnything = true;
    }
  }

  if (rootAlpha < 1.0) canvas.restore();
  canvas.restore();
  return drewAnything;
}

/// Draws a `<shape>` [root] into [canvas] within [size].
bool drawShapeXml(
  ui.Canvas canvas,
  ui.Size size,
  BinaryXmlNode root,
  List<Uint8List> arscTables,
) {
  if (root.name != 'shape') return false;

  final shapeType = root.attr('shape', resId: _attrShape)?.data ?? 0;
  final solidNode = root.childrenNamed('solid').firstOrNull;
  final gradientNode = root.childrenNamed('gradient').firstOrNull;
  final cornersNode = root.childrenNamed('corners').firstOrNull;

  final rect = ui.Offset.zero & size;
  final paint = ui.Paint()..isAntiAlias = true;

  if (gradientNode != null) {
    final shader = _buildGradientShader(gradientNode, rect, arscTables);
    if (shader == null) return false;
    paint.shader = shader;
  } else if (solidNode != null) {
    final color = _readColorAttr(solidNode, 'color', _attrColor, arscTables);
    if (color == null) return false;
    paint.color = ui.Color(color);
  } else {
    return false;
  }

  if (shapeType == 1) {
    canvas.drawOval(rect, paint);
  } else {
    final radius = _readFloatAttr(cornersNode, 'radius', _attrRadius) ?? 0.0;
    if (radius > 0) {
      canvas.drawRRect(
        ui.RRect.fromRectAndRadius(rect, ui.Radius.circular(radius)),
        paint,
      );
    } else {
      canvas.drawRect(rect, paint);
    }
  }
  return true;
}

// ---------------------------------------------------------------------------
// Adaptive-icon layer resolution
// ---------------------------------------------------------------------------

Future<bool> _drawAdaptiveLayer({
  required ui.Canvas canvas,
  required ui.Rect rect,
  required BinaryXmlNode layerNode,
  required List<Uint8List> arscTables,
  required Future<Uint8List?> Function(String path) loadAssetBytes,
  required int depth,
}) async {
  if (depth > 4) return false;

  // 1. Inline child element (e.g. <foreground><vector .../></foreground>).
  for (final child in layerNode.children) {
    if (child.name == 'vector' ||
        child.name == 'shape' ||
        child.name == 'inset' ||
        child.name == 'bitmap' ||
        child.name == 'layer-list') {
      final drew = await _drawXmlRootNode(
        canvas: canvas,
        rect: rect,
        root: child,
        arscTables: arscTables,
        loadAssetBytes: loadAssetBytes,
        depth: depth + 1,
      );
      if (drew) return true;
    }
  }

  // 2. Attribute reference (`android:drawable` or `android:src`).
  final drawableAttr = layerNode.attr('drawable', resId: _attrDrawable) ??
      layerNode.attr('src', resId: _attrSrc);
  if (drawableAttr == null) return false;

  // Direct inline color or @color/... resource.
  final directColor = _decodeAttrColor(drawableAttr, arscTables);
  if (directColor != null) {
    canvas.drawRect(rect, ui.Paint()..color = ui.Color(directColor));
    return true;
  }

  if (!_isRef(drawableAttr.dataType) || drawableAttr.data == 0) {
    return false;
  }

  return _drawDrawableResId(
    canvas: canvas,
    rect: rect,
    resId: drawableAttr.data,
    arscTables: arscTables,
    loadAssetBytes: loadAssetBytes,
    depth: depth + 1,
  );
}

Future<bool> _drawDrawableResId({
  required ui.Canvas canvas,
  required ui.Rect rect,
  required int resId,
  required List<Uint8List> arscTables,
  required Future<Uint8List?> Function(String path) loadAssetBytes,
  required int depth,
}) async {
  if (depth > 4) return false;

  final color = resolveColorResId(arscTables: arscTables, resId: resId);
  if (color != null) {
    canvas.drawRect(rect, ui.Paint()..color = ui.Color(color));
    return true;
  }

  final candidates = resolveDrawableCandidates(
    arscTables: arscTables,
    resId: resId,
  );

  // Prefer raster image if present (e.g. xxhdpi foreground PNG).
  for (final rasterPath in candidates.rasterPaths) {
    final bytes = await loadAssetBytes(rasterPath);
    if (bytes != null && AppIconCache.isValidImageBytes(bytes)) {
      final drew = await _drawRasterBytes(canvas, rect, bytes);
      if (drew) return true;
    }
  }

  // Otherwise try XML drawables (<vector>, <shape>, <inset>, <layer-list>).
  for (final xmlPath in candidates.xmlPaths) {
    final xmlBytes = await loadAssetBytes(xmlPath);
    if (xmlBytes == null) continue;
    final xmlRoot = parseBinaryXml(xmlBytes);
    if (xmlRoot == null) continue;
    final drew = await _drawXmlRootNode(
      canvas: canvas,
      rect: rect,
      root: xmlRoot,
      arscTables: arscTables,
      loadAssetBytes: loadAssetBytes,
      depth: depth + 1,
    );
    if (drew) return true;
  }

  return false;
}

Future<bool> _drawXmlRootNode({
  required ui.Canvas canvas,
  required ui.Rect rect,
  required BinaryXmlNode root,
  required List<Uint8List> arscTables,
  required Future<Uint8List?> Function(String path) loadAssetBytes,
  required int depth,
}) async {
  if (depth > 4) return false;

  switch (root.name) {
    case 'vector':
      canvas.save();
      canvas.translate(rect.left, rect.top);
      final drew = drawVectorXml(canvas, rect.size, root, arscTables);
      canvas.restore();
      return drew;
    case 'shape':
      canvas.save();
      canvas.translate(rect.left, rect.top);
      final drew = drawShapeXml(canvas, rect.size, root, arscTables);
      canvas.restore();
      return drew;
    case 'inset':
    case 'bitmap':
    case 'scale':
    case 'clip':
    case 'rotate':
      return _drawAdaptiveLayer(
        canvas: canvas,
        rect: rect,
        layerNode: root,
        arscTables: arscTables,
        loadAssetBytes: loadAssetBytes,
        depth: depth + 1,
      );
    case 'layer-list':
      var drewAny = false;
      for (final item in root.childrenNamed('item')) {
        final drew = await _drawAdaptiveLayer(
          canvas: canvas,
          rect: rect,
          layerNode: item,
          arscTables: arscTables,
          loadAssetBytes: loadAssetBytes,
          depth: depth + 1,
        );
        if (drew) drewAny = true;
      }
      return drewAny;
    default:
      return false;
  }
}

Future<bool> _drawRasterBytes(
  ui.Canvas canvas,
  ui.Rect rect,
  Uint8List bytes,
) async {
  try {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    final img = frame.image;
    try {
      final src = ui.Rect.fromLTWH(
        0,
        0,
        img.width.toDouble(),
        img.height.toDouble(),
      );
      canvas.drawImageRect(
        img,
        src,
        rect,
        ui.Paint()..filterQuality = ui.FilterQuality.high,
      );
      return true;
    } finally {
      img.dispose();
      codec.dispose();
    }
  } catch (_) {
    return false;
  }
}

// ---------------------------------------------------------------------------
// VectorDrawable element drawing
// ---------------------------------------------------------------------------

bool _drawVectorElement(
  ui.Canvas canvas,
  BinaryXmlNode node,
  List<Uint8List> arscTables,
) {
  switch (node.name) {
    case 'group':
      final tx = _readFloatAttr(node, 'translateX', _attrTranslateX) ?? 0.0;
      final ty = _readFloatAttr(node, 'translateY', _attrTranslateY) ?? 0.0;
      final px = _readFloatAttr(node, 'pivotX', _attrPivotX) ?? 0.0;
      final py = _readFloatAttr(node, 'pivotY', _attrPivotY) ?? 0.0;
      final sx = _readFloatAttr(node, 'scaleX', _attrScaleX) ?? 1.0;
      final sy = _readFloatAttr(node, 'scaleY', _attrScaleY) ?? 1.0;
      final rot = _readFloatAttr(node, 'rotation', _attrRotation) ?? 0.0;

      canvas.save();
      if (tx != 0 || ty != 0 || px != 0 || py != 0) {
        canvas.translate(tx + px, ty + py);
      }
      if (rot != 0) {
        canvas.rotate(rot * math.pi / 180.0);
      }
      if (sx != 1.0 || sy != 1.0) {
        canvas.scale(sx, sy);
      }
      if (px != 0 || py != 0) {
        canvas.translate(-px, -py);
      }

      var drew = false;
      for (final child in node.children) {
        if (_drawVectorElement(canvas, child, arscTables)) {
          drew = true;
        }
      }
      canvas.restore();
      return drew;

    case 'clip-path':
      final pathData = node.attr('pathData', resId: _attrPathData)?.stringValue;
      if (pathData != null && pathData.isNotEmpty) {
        canvas.clipPath(parseSvgPathData(pathData));
      }
      return false;

    case 'path':
      final pathData = node.attr('pathData', resId: _attrPathData)?.stringValue;
      if (pathData == null || pathData.isEmpty) return false;
      final path = parseSvgPathData(pathData);
      final fillType = node.attr('fillType', resId: _attrFillType)?.data ?? 0;
      path.fillType = fillType == 1
          ? ui.PathFillType.evenOdd
          : ui.PathFillType.nonZero;

      var drew = false;

      // Fill: either <aapt:attr name="android:fillColor"><gradient/></aapt:attr>
      // or android:fillColor attribute.
      final fillAlpha = (_readFloatAttr(node, 'fillAlpha', _attrFillAlpha) ?? 1.0)
          .clamp(0.0, 1.0);
      final gradientChild = _findAaptGradient(node, 'android:fillColor');
      if (gradientChild != null) {
        final bounds = path.getBounds();
        final shader = _buildGradientShader(gradientChild, bounds, arscTables);
        if (shader != null) {
          final paint = ui.Paint()
            ..isAntiAlias = true
            ..style = ui.PaintingStyle.fill
            ..shader = shader;
          if (fillAlpha < 1.0) {
            paint.color = ui.Color.fromRGBO(255, 255, 255, fillAlpha);
          }
          canvas.drawPath(path, paint);
          drew = true;
        }
      } else {
        final fillColor =
            _readColorAttr(node, 'fillColor', _attrFillColor, arscTables);
        if (fillColor != null && ((fillColor >> 24) & 0xFF) > 0) {
          final c = ui.Color(fillColor);
          final paint = ui.Paint()
            ..isAntiAlias = true
            ..style = ui.PaintingStyle.fill
            ..color = fillAlpha < 1.0
                ? c.withValues(alpha: c.a * fillAlpha)
                : c;
          canvas.drawPath(path, paint);
          drew = true;
        }
      }

      // Stroke.
      final strokeWidth =
          _readFloatAttr(node, 'strokeWidth', _attrStrokeWidth) ?? 0.0;
      final strokeColor =
          _readColorAttr(node, 'strokeColor', _attrStrokeColor, arscTables);
      if (strokeWidth > 0 &&
          strokeColor != null &&
          ((strokeColor >> 24) & 0xFF) > 0) {
        final strokeAlpha =
            (_readFloatAttr(node, 'strokeAlpha', _attrStrokeAlpha) ?? 1.0)
                .clamp(0.0, 1.0);
        final c = ui.Color(strokeColor);
        final lineCap =
            node.attr('strokeLineCap', resId: _attrStrokeLineCap)?.data ?? 0;
        final lineJoin =
            node.attr('strokeLineJoin', resId: _attrStrokeLineJoin)?.data ?? 0;
        final miter =
            _readFloatAttr(node, 'strokeMiterLimit', _attrStrokeMiterLimit) ??
                4.0;

        final paint = ui.Paint()
          ..isAntiAlias = true
          ..style = ui.PaintingStyle.stroke
          ..strokeWidth = strokeWidth
          ..strokeMiterLimit = miter
          ..strokeCap = switch (lineCap) {
            1 => ui.StrokeCap.round,
            2 => ui.StrokeCap.square,
            _ => ui.StrokeCap.butt,
          }
          ..strokeJoin = switch (lineJoin) {
            1 => ui.StrokeJoin.round,
            2 => ui.StrokeJoin.bevel,
            _ => ui.StrokeJoin.miter,
          }
          ..color = strokeAlpha < 1.0
              ? c.withValues(alpha: c.a * strokeAlpha)
              : c;
        canvas.drawPath(path, paint);
        drew = true;
      }

      return drew;

    default:
      return false;
  }
}

BinaryXmlNode? _findAaptGradient(BinaryXmlNode pathNode, String attrName) {
  for (final child in pathNode.children) {
    if (child.name == 'attr') {
      final nameAttr = child.attr('name', namespace: '') ?? child.attr('name');
      if (nameAttr?.stringValue == attrName) {
        final grad = child.childrenNamed('gradient').firstOrNull;
        if (grad != null) return grad;
      }
    }
  }
  return null;
}

ui.Shader? _buildGradientShader(
  BinaryXmlNode grad,
  ui.Rect bounds,
  List<Uint8List> arscTables,
) {
  final colors = <ui.Color>[];
  final stops = <double>[];

  for (final item in grad.childrenNamed('item')) {
    final c = _readColorAttr(item, 'color', _attrColor, arscTables);
    final off = _readFloatAttr(item, 'offset', _attrOffset);
    if (c != null && off != null) {
      colors.add(ui.Color(c));
      stops.add(off.clamp(0.0, 1.0));
    }
  }

  if (colors.isEmpty) {
    final startC =
        _readColorAttr(grad, 'startColor', _attrStartColor, arscTables);
    final centerC =
        _readColorAttr(grad, 'centerColor', _attrCenterColor, arscTables);
    final endC = _readColorAttr(grad, 'endColor', _attrEndColor, arscTables);
    if (startC != null && endC != null) {
      colors.add(ui.Color(startC));
      stops.add(0.0);
      if (centerC != null) {
        colors.add(ui.Color(centerC));
        stops.add(0.5);
      }
      colors.add(ui.Color(endC));
      stops.add(1.0);
    }
  }

  if (colors.length < 2) return null;

  final gradType = grad.attr('type', resId: _attrGradientType)?.data ?? 0;
  if (gradType == 1) {
    final cx =
        _readFloatAttr(grad, 'centerX', _attrCenterX) ?? bounds.center.dx;
    final cy =
        _readFloatAttr(grad, 'centerY', _attrCenterY) ?? bounds.center.dy;
    final r = _readFloatAttr(grad, 'gradientRadius', _attrGradientRadius) ??
        math.max(bounds.width, bounds.height) * 0.5;
    return ui.Gradient.radial(
      ui.Offset(cx, cy),
      r > 0 ? r : 1.0,
      colors,
      stops,
    );
  }
  if (gradType == 2) {
    final cx =
        _readFloatAttr(grad, 'centerX', _attrCenterX) ?? bounds.center.dx;
    final cy =
        _readFloatAttr(grad, 'centerY', _attrCenterY) ?? bounds.center.dy;
    return ui.Gradient.sweep(ui.Offset(cx, cy), colors, stops);
  }

  final sx = _readFloatAttr(grad, 'startX', _attrStartX) ?? bounds.left;
  final sy = _readFloatAttr(grad, 'startY', _attrStartY) ?? bounds.top;
  final ex = _readFloatAttr(grad, 'endX', _attrEndX) ?? bounds.right;
  final ey = _readFloatAttr(grad, 'endY', _attrEndY) ?? bounds.bottom;
  return ui.Gradient.linear(ui.Offset(sx, sy), ui.Offset(ex, ey), colors, stops);
}

// ---------------------------------------------------------------------------
// Attribute value decoders
// ---------------------------------------------------------------------------

bool _isRef(int dataType) =>
    dataType == _typeReference || dataType == _typeDynamicReference;

double? _readFloatAttr(BinaryXmlNode? node, String name, int resId) {
  if (node == null) return null;
  final attr = node.attr(name, resId: resId);
  if (attr == null) return null;
  if (attr.dataType == _typeFloat) {
    final bd = ByteData(4)..setUint32(0, attr.data, Endian.little);
    return bd.getFloat32(0, Endian.little);
  }
  if (attr.dataType == _typeIntDec || attr.dataType == _typeIntHex) {
    return attr.data.toSigned(32).toDouble();
  }
  if (attr.dataType == _typeDimension) {
    // Android Res_value complex number: 24-bit signed mantissa + 2-bit radix.
    final mantissa = (attr.data >> 8).toSigned(24);
    final radix = (attr.data >> 4) & 0x3;
    const multipliers = [1.0, 1.0 / (1 << 7), 1.0 / (1 << 15), 1.0 / (1 << 23)];
    return mantissa * multipliers[radix];
  }
  if (attr.dataType == _typeString && attr.stringValue != null) {
    final cleaned =
        attr.stringValue!.replaceAll(RegExp(r'(dp|dip|px|sp)$'), '').trim();
    return double.tryParse(cleaned);
  }
  return null;
}

int? _readColorAttr(
  BinaryXmlNode node,
  String name,
  int resId,
  List<Uint8List> arscTables,
) {
  final attr = node.attr(name, resId: resId);
  if (attr == null) return null;
  return _decodeAttrColor(attr, arscTables);
}

int? _decodeAttrColor(BinaryXmlAttr attr, List<Uint8List> arscTables) {
  switch (attr.dataType) {
    case _typeIntColorArgb8:
      return attr.data & 0xFFFFFFFF;
    case _typeIntColorRgb8:
      return 0xFF000000 | (attr.data & 0x00FFFFFF);
    case _typeIntColorArgb4:
      final a = ((attr.data >> 12) & 0xF) * 0x11;
      final r = ((attr.data >> 8) & 0xF) * 0x11;
      final g = ((attr.data >> 4) & 0xF) * 0x11;
      final b = (attr.data & 0xF) * 0x11;
      return (a << 24) | (r << 16) | (g << 8) | b;
    case _typeIntColorRgb4:
      final r = ((attr.data >> 8) & 0xF) * 0x11;
      final g = ((attr.data >> 4) & 0xF) * 0x11;
      final b = (attr.data & 0xF) * 0x11;
      return 0xFF000000 | (r << 16) | (g << 8) | b;
    case _typeReference:
    case _typeDynamicReference:
      if (attr.data == 0) return null;
      return resolveColorResId(arscTables: arscTables, resId: attr.data);
    case _typeString:
      final s = attr.stringValue?.trim();
      if (s != null && s.startsWith('#')) {
        final hex = s.substring(1);
        if (hex.length == 6) {
          final v = int.tryParse(hex, radix: 16);
          if (v != null) return 0xFF000000 | v;
        } else if (hex.length == 8) {
          return int.tryParse(hex, radix: 16);
        }
      }
      return null;
    default:
      return null;
  }
}

// ---------------------------------------------------------------------------
// SVG pathData parser (M, L, H, V, C, S, Q, T, A, Z)
// ---------------------------------------------------------------------------

/// Parses an Android VectorDrawable / SVG `pathData` string into a [ui.Path].
ui.Path parseSvgPathData(String d) {
  final path = ui.Path();
  final len = d.length;
  var i = 0;

  var cx = 0.0;
  var cy = 0.0;
  var sx = 0.0;
  var sy = 0.0;
  var lastCtrlX = 0.0;
  var lastCtrlY = 0.0;
  var lastCmd = '';
  var cmd = '';

  void skipSeparators() {
    while (i < len) {
      final code = d.codeUnitAt(i);
      if (code == 0x20 ||
          code == 0x09 ||
          code == 0x0A ||
          code == 0x0D ||
          code == 0x2C) {
        i++;
      } else {
        break;
      }
    }
  }

  bool isCommandChar(int code) {
    return (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
  }

  double? nextNumber() {
    skipSeparators();
    if (i >= len) return null;
    final start = i;
    if (d[i] == '+' || d[i] == '-') i++;
    var hasDigits = false;
    while (i < len && d.codeUnitAt(i) >= 48 && d.codeUnitAt(i) <= 57) {
      hasDigits = true;
      i++;
    }
    if (i < len && d[i] == '.') {
      i++;
      while (i < len && d.codeUnitAt(i) >= 48 && d.codeUnitAt(i) <= 57) {
        hasDigits = true;
        i++;
      }
    }
    if (!hasDigits) {
      i = start;
      return null;
    }
    if (i < len && (d[i] == 'e' || d[i] == 'E')) {
      final expPos = i;
      i++;
      if (i < len && (d[i] == '+' || d[i] == '-')) i++;
      var expDigits = false;
      while (i < len && d.codeUnitAt(i) >= 48 && d.codeUnitAt(i) <= 57) {
        expDigits = true;
        i++;
      }
      if (!expDigits) {
        i = expPos;
      }
    }
    return double.tryParse(d.substring(start, i));
  }

  bool? nextFlag() {
    skipSeparators();
    if (i >= len) return null;
    final ch = d[i];
    if (ch == '0' || ch == '1') {
      i++;
      return ch == '1';
    }
    return null;
  }

  while (true) {
    skipSeparators();
    if (i >= len) break;

    final code = d.codeUnitAt(i);
    if (isCommandChar(code)) {
      cmd = d[i++];
    } else if (cmd.isEmpty) {
      break;
    }

    switch (cmd) {
      case 'M':
      case 'm':
        final x = nextNumber();
        final y = nextNumber();
        if (x == null || y == null) break;
        if (cmd == 'm') {
          cx += x;
          cy += y;
        } else {
          cx = x;
          cy = y;
        }
        path.moveTo(cx, cy);
        sx = cx;
        sy = cy;
        lastCtrlX = cx;
        lastCtrlY = cy;
        lastCmd = cmd;
        cmd = cmd == 'm' ? 'l' : 'L';

      case 'L':
      case 'l':
        final x = nextNumber();
        final y = nextNumber();
        if (x == null || y == null) break;
        if (cmd == 'l') {
          cx += x;
          cy += y;
        } else {
          cx = x;
          cy = y;
        }
        path.lineTo(cx, cy);
        lastCtrlX = cx;
        lastCtrlY = cy;
        lastCmd = cmd;

      case 'H':
      case 'h':
        final x = nextNumber();
        if (x == null) break;
        cx = cmd == 'h' ? cx + x : x;
        path.lineTo(cx, cy);
        lastCtrlX = cx;
        lastCtrlY = cy;
        lastCmd = cmd;

      case 'V':
      case 'v':
        final y = nextNumber();
        if (y == null) break;
        cy = cmd == 'v' ? cy + y : y;
        path.lineTo(cx, cy);
        lastCtrlX = cx;
        lastCtrlY = cy;
        lastCmd = cmd;

      case 'C':
      case 'c':
        final x1 = nextNumber();
        final y1 = nextNumber();
        final x2 = nextNumber();
        final y2 = nextNumber();
        final x = nextNumber();
        final y = nextNumber();
        if (x1 == null ||
            y1 == null ||
            x2 == null ||
            y2 == null ||
            x == null ||
            y == null) {
          break;
        }
        final rel = cmd == 'c';
        final ax1 = rel ? cx + x1 : x1;
        final ay1 = rel ? cy + y1 : y1;
        final ax2 = rel ? cx + x2 : x2;
        final ay2 = rel ? cy + y2 : y2;
        cx = rel ? cx + x : x;
        cy = rel ? cy + y : y;
        path.cubicTo(ax1, ay1, ax2, ay2, cx, cy);
        lastCtrlX = ax2;
        lastCtrlY = ay2;
        lastCmd = cmd;

      case 'S':
      case 's':
        final x2 = nextNumber();
        final y2 = nextNumber();
        final x = nextNumber();
        final y = nextNumber();
        if (x2 == null || y2 == null || x == null || y == null) break;
        final hasPrevCubic = lastCmd == 'C' ||
            lastCmd == 'c' ||
            lastCmd == 'S' ||
            lastCmd == 's';
        final ax1 = hasPrevCubic ? 2 * cx - lastCtrlX : cx;
        final ay1 = hasPrevCubic ? 2 * cy - lastCtrlY : cy;
        final rel = cmd == 's';
        final ax2 = rel ? cx + x2 : x2;
        final ay2 = rel ? cy + y2 : y2;
        cx = rel ? cx + x : x;
        cy = rel ? cy + y : y;
        path.cubicTo(ax1, ay1, ax2, ay2, cx, cy);
        lastCtrlX = ax2;
        lastCtrlY = ay2;
        lastCmd = cmd;

      case 'Q':
      case 'q':
        final x1 = nextNumber();
        final y1 = nextNumber();
        final x = nextNumber();
        final y = nextNumber();
        if (x1 == null || y1 == null || x == null || y == null) break;
        final rel = cmd == 'q';
        final ax1 = rel ? cx + x1 : x1;
        final ay1 = rel ? cy + y1 : y1;
        cx = rel ? cx + x : x;
        cy = rel ? cy + y : y;
        path.quadraticBezierTo(ax1, ay1, cx, cy);
        lastCtrlX = ax1;
        lastCtrlY = ay1;
        lastCmd = cmd;

      case 'T':
      case 't':
        final x = nextNumber();
        final y = nextNumber();
        if (x == null || y == null) break;
        final hasPrevQuad = lastCmd == 'Q' ||
            lastCmd == 'q' ||
            lastCmd == 'T' ||
            lastCmd == 't';
        final ax1 = hasPrevQuad ? 2 * cx - lastCtrlX : cx;
        final ay1 = hasPrevQuad ? 2 * cy - lastCtrlY : cy;
        cx = cmd == 't' ? cx + x : x;
        cy = cmd == 't' ? cy + y : y;
        path.quadraticBezierTo(ax1, ay1, cx, cy);
        lastCtrlX = ax1;
        lastCtrlY = ay1;
        lastCmd = cmd;

      case 'A':
      case 'a':
        final rx = nextNumber();
        final ry = nextNumber();
        final rot = nextNumber();
        final largeArc = nextFlag();
        final sweep = nextFlag();
        final x = nextNumber();
        final y = nextNumber();
        if (rx == null ||
            ry == null ||
            rot == null ||
            largeArc == null ||
            sweep == null ||
            x == null ||
            y == null) {
          break;
        }
        cx = cmd == 'a' ? cx + x : x;
        cy = cmd == 'a' ? cy + y : y;
        if (rx == 0 || ry == 0) {
          path.lineTo(cx, cy);
        } else {
          path.arcToPoint(
            ui.Offset(cx, cy),
            radius: ui.Radius.elliptical(rx.abs(), ry.abs()),
            rotation: rot,
            largeArc: largeArc,
            clockwise: sweep,
          );
        }
        lastCtrlX = cx;
        lastCtrlY = cy;
        lastCmd = cmd;

      case 'Z':
      case 'z':
        path.close();
        cx = sx;
        cy = sy;
        lastCtrlX = cx;
        lastCtrlY = cy;
        lastCmd = cmd;
        cmd = '';

      default:
        // Unknown token; advance to avoid infinite loop.
        i++;
    }
  }

  return path;
}
