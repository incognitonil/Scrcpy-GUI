import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:scrcpy_gui_prod/services/app_icon_cache.dart';
import 'package:scrcpy_gui_prod/services/strategies/arsc_parser.dart';
import 'package:scrcpy_gui_prod/services/strategies/vector_drawable_renderer.dart';

void main() {
  group('parseSvgPathData', () {
    test('parses M/L/H/V/C/S/Q/T/A/Z and compact tokens without throwing', () {
      final path = parseSvgPathData(
        'M10 10L20-5h5v10c1 2 3 4 5 5s2 3 4 4q1 2 3 3t4 4a5,5 0 110,10Z',
      );
      final bounds = path.getBounds();
      expect(bounds.isEmpty, isFalse);
    });
  });

  group('vector & adaptive-icon PNG rendering', () {
    testWidgets('renderVectorToPng renders binary <vector> with @color to valid PNG', (
      tester,
    ) async {
      final arsc = _buildColorArsc(0xFF3366FF);
      final vectorXml = _buildBinaryXml(
        strings: [
          'http://schemas.android.com/apk/res/android',
          'viewportWidth',
          'viewportHeight',
          'pathData',
          'fillColor',
          'vector',
          'path',
          'M4,4 L20,4 L20,20 L4,20 Z',
        ],
        resMap: [0, 0x01010402, 0x01010403, 0x01010405, 0x01010406],
        nodes: [
          _XmlNode.start('vector', [
            _XmlAttr(ns: 0, name: 1, dataType: 0x04, data: _floatBits(24.0)),
            _XmlAttr(ns: 0, name: 2, dataType: 0x04, data: _floatBits(24.0)),
          ]),
          _XmlNode.start('path', [
            _XmlAttr(ns: 0, name: 3, dataType: 0x03, data: 7),
            _XmlAttr(ns: 0, name: 4, dataType: 0x01, data: 0x7f050000),
          ]),
          _XmlNode.end('path'),
          _XmlNode.end('vector'),
        ],
      );

      final node = parseBinaryXml(vectorXml);
      expect(node, isNotNull);

      final png = await tester.runAsync(
        () => renderVectorToPng(vectorNode: node!, arscTables: [arsc], size: 64),
      );
      expect(png, isNotNull);
      expect(AppIconCache.isValidImageBytes(png!), isTrue);

      final decoded = await tester.runAsync(() async {
        final codec = await ui.instantiateImageCodec(png);
        final frame = await codec.getNextFrame();
        return frame.image;
      });
      expect(decoded!.width, 64);
      expect(decoded.height, 64);
      decoded.dispose();
    });

    testWidgets('renderAdaptiveIconToPng composites background color and foreground vector', (
      tester,
    ) async {
      final arsc = _buildColorArsc(0xFF11AA44);
      final adaptiveXml = _buildBinaryXml(
        strings: [
          'http://schemas.android.com/apk/res/android',
          'drawable',
          'viewportWidth',
          'viewportHeight',
          'pathData',
          'fillColor',
          'adaptive-icon',
          'background',
          'foreground',
          'vector',
          'path',
          'M6,6 L18,6 L18,18 L6,18 Z',
        ],
        resMap: [
          0,
          0x01010199,
          0x01010402,
          0x01010403,
          0x01010405,
          0x01010406,
        ],
        nodes: [
          _XmlNode.start('adaptive-icon', []),
          _XmlNode.start('background', [
            _XmlAttr(ns: 0, name: 1, dataType: 0x01, data: 0x7f050000),
          ]),
          _XmlNode.end('background'),
          _XmlNode.start('foreground', []),
          _XmlNode.start('vector', [
            _XmlAttr(ns: 0, name: 2, dataType: 0x04, data: _floatBits(24.0)),
            _XmlAttr(ns: 0, name: 3, dataType: 0x04, data: _floatBits(24.0)),
          ]),
          _XmlNode.start('path', [
            _XmlAttr(ns: 0, name: 4, dataType: 0x03, data: 11),
            _XmlAttr(ns: 0, name: 5, dataType: 0x1c, data: 0xFFFFFFFF),
          ]),
          _XmlNode.end('path'),
          _XmlNode.end('vector'),
          _XmlNode.end('foreground'),
          _XmlNode.end('adaptive-icon'),
        ],
      );

      final node = parseBinaryXml(adaptiveXml);
      expect(node, isNotNull);

      final png = await tester.runAsync(
        () => renderAdaptiveIconToPng(
          adaptiveIconNode: node!,
          arscTables: [arsc],
          loadAssetBytes: (_) async => null,
          size: 64,
        ),
      );
      expect(png, isNotNull);
      expect(AppIconCache.isValidImageBytes(png!), isTrue);
    });
  });
}

int _floatBits(double v) {
  final bd = ByteData(4)..setFloat32(0, v, Endian.little);
  return bd.getUint32(0, Endian.little);
}

Uint8List _buildColorArsc(int argbColor) {
  // Single package 0x7f, type 5, entry 0 -> 0x7f050000
  const poolSize = 28;
  final pool = ByteData(poolSize);
  pool.setUint16(0, 0x0001, Endian.little);
  pool.setUint16(2, 28, Endian.little);
  pool.setUint32(4, poolSize, Endian.little);

  const headerSize = 84;
  const entriesStart = headerSize + 4;
  const entrySize = 16;
  const chunkSize = entriesStart + entrySize;
  final typeBd = ByteData(chunkSize);
  typeBd.setUint16(0, 0x0201, Endian.little);
  typeBd.setUint16(2, headerSize, Endian.little);
  typeBd.setUint32(4, chunkSize, Endian.little);
  typeBd.setUint8(8, 5);
  typeBd.setUint32(12, 1, Endian.little);
  typeBd.setUint32(16, entriesStart, Endian.little);
  typeBd.setUint32(20, 64, Endian.little);
  typeBd.setUint32(headerSize, 0, Endian.little);
  typeBd.setUint16(entriesStart, 8, Endian.little);
  typeBd.setUint16(entriesStart + 8, 8, Endian.little);
  typeBd.setUint8(entriesStart + 11, 0x1c);
  typeBd.setUint32(entriesStart + 12, argbColor, Endian.little);

  const pkgHeaderSize = 288;
  const pkgSize = pkgHeaderSize + chunkSize;
  final pkgHdr = ByteData(pkgHeaderSize);
  pkgHdr.setUint16(0, 0x0200, Endian.little);
  pkgHdr.setUint16(2, pkgHeaderSize, Endian.little);
  pkgHdr.setUint32(4, pkgSize, Endian.little);
  pkgHdr.setUint32(8, 0x7f, Endian.little);

  const totalSize = 12 + poolSize + pkgSize;
  final tblHdr = ByteData(12);
  tblHdr.setUint16(0, 0x0002, Endian.little);
  tblHdr.setUint16(2, 12, Endian.little);
  tblHdr.setUint32(4, totalSize, Endian.little);
  tblHdr.setUint32(8, 1, Endian.little);

  return (BytesBuilder()
        ..add(tblHdr.buffer.asUint8List())
        ..add(pool.buffer.asUint8List())
        ..add(pkgHdr.buffer.asUint8List())
        ..add(typeBd.buffer.asUint8List()))
      .toBytes();
}

class _XmlAttr {
  final int ns;
  final int name;
  final int dataType;
  final int data;
  _XmlAttr({
    required this.ns,
    required this.name,
    required this.dataType,
    required this.data,
  });
}

class _XmlNode {
  final bool isStart;
  final String name;
  final List<_XmlAttr> attrs;
  _XmlNode.start(this.name, this.attrs) : isStart = true;
  _XmlNode.end(this.name)
      : isStart = false,
        attrs = const [];
}

Uint8List _buildStringPool(List<String> strings) {
  final encodedStrings = <Uint8List>[];
  for (final s in strings) {
    final codeUnits = utf8.encode(s);
    final b = BytesBuilder();
    b.addByte(s.length & 0x7F);
    b.addByte(codeUnits.length & 0x7F);
    b.add(codeUnits);
    b.addByte(0);
    encodedStrings.add(b.toBytes());
  }

  final offsets = <int>[];
  final strData = BytesBuilder();
  for (final es in encodedStrings) {
    offsets.add(strData.length);
    strData.add(es);
  }
  while (strData.length % 4 != 0) {
    strData.addByte(0);
  }

  const headerSize = 28;
  final stringsStart = headerSize + strings.length * 4;
  final totalSize = stringsStart + strData.length;

  final bd = ByteData(totalSize);
  bd.setUint16(0, 0x0001, Endian.little);
  bd.setUint16(2, headerSize, Endian.little);
  bd.setUint32(4, totalSize, Endian.little);
  bd.setUint32(8, strings.length, Endian.little);
  bd.setUint16(16, 0x0100, Endian.little);
  bd.setUint32(20, stringsStart, Endian.little);

  for (var i = 0; i < offsets.length; i++) {
    bd.setUint32(headerSize + i * 4, offsets[i], Endian.little);
  }
  final out = bd.buffer.asUint8List();
  out.setRange(stringsStart, totalSize, strData.toBytes());
  return out;
}

Uint8List _buildBinaryXml({
  required List<String> strings,
  required List<int> resMap,
  required List<_XmlNode> nodes,
}) {
  final poolBytes = _buildStringPool(strings);
  final resMapSize = 8 + resMap.length * 4;
  final resMapBd = ByteData(resMapSize);
  resMapBd.setUint16(0, 0x0180, Endian.little);
  resMapBd.setUint16(2, 8, Endian.little);
  resMapBd.setUint32(4, resMapSize, Endian.little);
  for (var i = 0; i < resMap.length; i++) {
    resMapBd.setUint32(8 + i * 4, resMap[i], Endian.little);
  }

  final body = BytesBuilder();
  for (final node in nodes) {
    final nameIdx = strings.indexOf(node.name);
    if (node.isStart) {
      final chunkSize = 16 + 20 + node.attrs.length * 20;
      final bd = ByteData(chunkSize);
      bd.setUint16(0, 0x0102, Endian.little);
      bd.setUint16(2, 16, Endian.little);
      bd.setUint32(4, chunkSize, Endian.little);
      bd.setUint32(8, 1, Endian.little);
      bd.setInt32(12, -1, Endian.little);
      bd.setInt32(16, -1, Endian.little);
      bd.setInt32(20, nameIdx, Endian.little);
      bd.setUint16(24, 20, Endian.little);
      bd.setUint16(26, 20, Endian.little);
      bd.setUint16(28, node.attrs.length, Endian.little);
      for (var i = 0; i < node.attrs.length; i++) {
        final a = node.attrs[i];
        final off = 36 + i * 20;
        bd.setInt32(off, a.ns, Endian.little);
        bd.setInt32(off + 4, a.name, Endian.little);
        bd.setInt32(off + 8, -1, Endian.little);
        bd.setUint16(off + 12, 8, Endian.little);
        bd.setUint8(off + 14, 0);
        bd.setUint8(off + 15, a.dataType);
        bd.setUint32(off + 16, a.data, Endian.little);
      }
      body.add(bd.buffer.asUint8List());
    } else {
      final bd = ByteData(24);
      bd.setUint16(0, 0x0103, Endian.little);
      bd.setUint16(2, 16, Endian.little);
      bd.setUint32(4, 24, Endian.little);
      bd.setUint32(8, 1, Endian.little);
      bd.setInt32(12, -1, Endian.little);
      bd.setInt32(16, -1, Endian.little);
      bd.setInt32(20, nameIdx, Endian.little);
      body.add(bd.buffer.asUint8List());
    }
  }

  final totalSize = 8 + poolBytes.length + resMapSize + body.length;
  final hdr = ByteData(8);
  hdr.setUint16(0, 0x0003, Endian.little);
  hdr.setUint16(2, 8, Endian.little);
  hdr.setUint32(4, totalSize, Endian.little);

  return (BytesBuilder()
        ..add(hdr.buffer.asUint8List())
        ..add(poolBytes)
        ..add(resMapBd.buffer.asUint8List())
        ..add(body.toBytes()))
      .toBytes();
}
