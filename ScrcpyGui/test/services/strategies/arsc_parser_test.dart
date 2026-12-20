import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:scrcpy_gui_prod/services/strategies/arsc_parser.dart';

void main() {
  group('arsc_parser density and split resolution', () {
    test('reads ResTable_config density at offset 14 and prefers xxxhdpi over mdpi', () {
      final arsc = _buildArscTable(
        strings: ['res/mdpi.png', 'res/xxxhdpi.png'],
        configs: [
          _TypeConfig(typeId: 2, entryIdx: 0, density: 160, dataType: 0x03, data: 0),
          _TypeConfig(typeId: 2, entryIdx: 0, density: 640, dataType: 0x03, data: 1),
        ],
      );

      final paths = resolveResIdFromArsc(arscBytes: arsc, resId: 0x7f020000);
      expect(paths, ['res/xxxhdpi.png', 'res/mdpi.png']);
    });

    test('retains nodpi (0xFFFF) raster icons while excluding anydpi (0xFFFE) XML', () {
      final arsc = _buildArscTable(
        strings: ['res/ic_launcher.xml', 'res/nodpi_icon.png'],
        configs: [
          _TypeConfig(typeId: 2, entryIdx: 0, density: 0xFFFE, dataType: 0x03, data: 0),
          _TypeConfig(typeId: 2, entryIdx: 0, density: 0xFFFF, dataType: 0x03, data: 1),
        ],
      );

      final paths = resolveResIdFromArsc(arscBytes: arsc, resId: 0x7f020000);
      expect(paths, ['res/nodpi_icon.png']);
    });

    test('resolveDrawableCandidates combines base anydpi XML and split xxhdpi PNG', () {
      final baseArsc = _buildArscTable(
        strings: ['res/mipmap-anydpi-v26/ic_launcher.xml'],
        configs: [
          _TypeConfig(typeId: 2, entryIdx: 0, density: 0xFFFE, dataType: 0x03, data: 0),
        ],
      );
      final splitArsc = _buildArscTable(
        strings: ['res/mipmap-xxhdpi/ic_launcher.png'],
        configs: [
          _TypeConfig(typeId: 2, entryIdx: 0, density: 480, dataType: 0x03, data: 0),
        ],
      );

      final baseOnly = resolveDrawableCandidates(
        arscTables: [baseArsc],
        resId: 0x7f020000,
      );
      expect(baseOnly.rasterPaths, isEmpty);
      expect(baseOnly.xmlPaths, ['res/mipmap-anydpi-v26/ic_launcher.xml']);

      final combined = resolveDrawableCandidates(
        arscTables: [baseArsc, splitArsc],
        resId: 0x7f020000,
      );
      expect(combined.rasterPaths, ['res/mipmap-xxhdpi/ic_launcher.png']);
      expect(combined.xmlPaths, ['res/mipmap-anydpi-v26/ic_launcher.xml']);
    });
  });

  group('parseDrawableXmlRefIds', () {
    test('adaptive-icon extracts foreground and ignores background', () {
      final xml = _buildBinaryXml(
        strings: [
          'http://schemas.android.com/apk/res/android',
          'drawable',
          'adaptive-icon',
          'background',
          'foreground',
        ],
        resMap: [0, 0x01010199],
        nodes: [
          _XmlNode.start('adaptive-icon', []),
          _XmlNode.start('background', [
            _XmlAttr(ns: 0, name: 1, dataType: 0x01, data: 0x7f020010),
          ]),
          _XmlNode.end('background'),
          _XmlNode.start('foreground', [
            _XmlAttr(ns: 0, name: 1, dataType: 0x01, data: 0x7f020020),
          ]),
          _XmlNode.end('foreground'),
          _XmlNode.end('adaptive-icon'),
        ],
      );

      expect(parseDrawableXmlRefIds(xml), [0x7f020020]);
    });

    test('inset and bitmap drawables extract drawable and src references', () {
      final insetXml = _buildBinaryXml(
        strings: [
          'http://schemas.android.com/apk/res/android',
          'drawable',
          'inset',
        ],
        resMap: [0, 0x01010199],
        nodes: [
          _XmlNode.start('inset', [
            _XmlAttr(ns: 0, name: 1, dataType: 0x01, data: 0x7f020030),
          ]),
          _XmlNode.end('inset'),
        ],
      );
      expect(parseDrawableXmlRefIds(insetXml), [0x7f020030]);

      final bitmapXml = _buildBinaryXml(
        strings: [
          'http://schemas.android.com/apk/res/android',
          'src',
          'bitmap',
        ],
        resMap: [0, 0x01010119],
        nodes: [
          _XmlNode.start('bitmap', [
            _XmlAttr(ns: 0, name: 1, dataType: 0x01, data: 0x7f020040),
          ]),
          _XmlNode.end('bitmap'),
        ],
      );
      expect(parseDrawableXmlRefIds(bitmapXml), [0x7f020040]);
    });

    test('vector returns empty list', () {
      final vectorXml = _buildBinaryXml(
        strings: [
          'http://schemas.android.com/apk/res/android',
          'drawable',
          'vector',
        ],
        resMap: [0, 0x01010199],
        nodes: [
          _XmlNode.start('vector', []),
          _XmlNode.end('vector'),
        ],
      );
      expect(parseDrawableXmlRefIds(vectorXml), isEmpty);
    });
  });

  group('parseManifestIconResIds', () {
    test('returns launcher activity icon before application icon and roundIcon', () {
      final manifest = _buildBinaryXml(
        strings: [
          'http://schemas.android.com/apk/res/android',
          'icon',
          'roundIcon',
          'name',
          'manifest',
          'application',
          'activity',
          'intent-filter',
          'action',
          'category',
          'android.intent.action.MAIN',
          'android.intent.category.LAUNCHER',
        ],
        resMap: [0, 0x01010002, 0x0101052c, 0x01010003],
        nodes: [
          _XmlNode.start('manifest', []),
          _XmlNode.start('application', [
            _XmlAttr(ns: 0, name: 1, dataType: 0x01, data: 0x7f030001),
            _XmlAttr(ns: 0, name: 2, dataType: 0x01, data: 0x7f030002),
          ]),
          // Non-launcher activity should be ignored
          _XmlNode.start('activity', [
            _XmlAttr(ns: 0, name: 1, dataType: 0x01, data: 0x7f030099),
          ]),
          _XmlNode.end('activity'),
          // Launcher activity
          _XmlNode.start('activity', [
            _XmlAttr(ns: 0, name: 1, dataType: 0x01, data: 0x7f030003),
            _XmlAttr(ns: 0, name: 2, dataType: 0x01, data: 0x7f030001), // dup of appIcon
          ]),
          _XmlNode.start('intent-filter', []),
          _XmlNode.start('action', [
            _XmlAttr(ns: 0, name: 3, dataType: 0x03, data: 10),
          ]),
          _XmlNode.end('action'),
          _XmlNode.start('category', [
            _XmlAttr(ns: 0, name: 3, dataType: 0x03, data: 11),
          ]),
          _XmlNode.end('category'),
          _XmlNode.end('intent-filter'),
          _XmlNode.end('activity'),
          _XmlNode.end('application'),
          _XmlNode.end('manifest'),
        ],
      );

      expect(
        parseManifestIconResIds(manifest),
        [0x7f030003, 0x7f030001, 0x7f030002],
      );
    });

    test('preferredActivity overrides default launcher and deprioritizes disabled aliases', () {
      final manifest = _buildBinaryXml(
        strings: [
          'http://schemas.android.com/apk/res/android',
          'icon',
          'name',
          'enabled',
          'package',
          'manifest',
          'application',
          'activity',
          'activity-alias',
          'intent-filter',
          'action',
          'category',
          'android.intent.action.MAIN',
          'android.intent.category.LAUNCHER',
          'com.example.app',
          '.MainActivity',
          '.AltAlias',
        ],
        resMap: [0, 0x01010002, 0x01010003, 0x0101000e, 0],
        nodes: [
          _XmlNode.start('manifest', [
            _XmlAttr(ns: -1, name: 4, dataType: 0x03, data: 14),
          ]),
          _XmlNode.start('application', [
            _XmlAttr(ns: 0, name: 1, dataType: 0x01, data: 0x7f030001),
          ]),
          _XmlNode.start('activity', [
            _XmlAttr(ns: 0, name: 2, dataType: 0x03, data: 15),
            _XmlAttr(ns: 0, name: 1, dataType: 0x01, data: 0x7f030002),
          ]),
          _XmlNode.start('intent-filter', []),
          _XmlNode.start('action', [_XmlAttr(ns: 0, name: 2, dataType: 0x03, data: 12)]),
          _XmlNode.end('action'),
          _XmlNode.start('category', [_XmlAttr(ns: 0, name: 2, dataType: 0x03, data: 13)]),
          _XmlNode.end('category'),
          _XmlNode.end('intent-filter'),
          _XmlNode.end('activity'),
          // Disabled alias unless selected as preferredActivity
          _XmlNode.start('activity-alias', [
            _XmlAttr(ns: 0, name: 2, dataType: 0x03, data: 16),
            _XmlAttr(ns: 0, name: 3, dataType: 0x12, data: 0), // enabled=false
            _XmlAttr(ns: 0, name: 1, dataType: 0x01, data: 0x7f030009),
          ]),
          _XmlNode.start('intent-filter', []),
          _XmlNode.start('action', [_XmlAttr(ns: 0, name: 2, dataType: 0x03, data: 12)]),
          _XmlNode.end('action'),
          _XmlNode.start('category', [_XmlAttr(ns: 0, name: 2, dataType: 0x03, data: 13)]),
          _XmlNode.end('category'),
          _XmlNode.end('intent-filter'),
          _XmlNode.end('activity-alias'),
          _XmlNode.end('application'),
          _XmlNode.end('manifest'),
        ],
      );

      expect(
        parseManifestIconResIds(manifest),
        [0x7f030002, 0x7f030001, 0x7f030009],
      );
      expect(
        parseManifestIconResIds(manifest, preferredActivity: 'com.example.app/.AltAlias'),
        [0x7f030009, 0x7f030002, 0x7f030001],
      );
    });
  });

  group('labels and colors across tables', () {
    test('resolveAppLabel prefers launcher activity label over application label', () {
      final manifest = _buildBinaryXml(
        strings: [
          'http://schemas.android.com/apk/res/android',
          'label',
          'name',
          'manifest',
          'application',
          'activity',
          'intent-filter',
          'action',
          'category',
          'android.intent.action.MAIN',
          'android.intent.category.LAUNCHER',
          'App Fallback Name',
          'Launcher Display Name',
        ],
        resMap: [0, 0x01010001, 0x01010003],
        nodes: [
          _XmlNode.start('manifest', []),
          _XmlNode.start('application', [
            _XmlAttr(ns: 0, name: 1, dataType: 0x03, data: 11),
          ]),
          _XmlNode.start('activity', [
            _XmlAttr(ns: 0, name: 1, dataType: 0x03, data: 12),
          ]),
          _XmlNode.start('intent-filter', []),
          _XmlNode.start('action', [_XmlAttr(ns: 0, name: 2, dataType: 0x03, data: 9)]),
          _XmlNode.end('action'),
          _XmlNode.start('category', [_XmlAttr(ns: 0, name: 2, dataType: 0x03, data: 10)]),
          _XmlNode.end('category'),
          _XmlNode.end('intent-filter'),
          _XmlNode.end('activity'),
          _XmlNode.end('application'),
          _XmlNode.end('manifest'),
        ],
      );

      expect(resolveAppLabel(manifestBytes: manifest), 'Launcher Display Name');
    });

    test('resolveStringResIdFromArscTables resolves cross-split @string references', () {
      final baseArsc = _buildArscTable(
        strings: [],
        configs: [
          _TypeConfig(typeId: 4, entryIdx: 0, density: 0, dataType: 0x01, data: 0x7f040001),
        ],
      );
      final splitArsc = _buildArscTable(
        strings: ['Split App Name'],
        configs: [
          _TypeConfig(typeId: 4, entryIdx: 1, density: 0, dataType: 0x03, data: 0),
        ],
      );

      expect(
        resolveStringResIdFromArscTables(
          arscTables: [baseArsc, splitArsc],
          resId: 0x7f040000,
        ),
        'Split App Name',
      );
    });

    test('resolveColorResId decodes ARGB8, RGB8, ARGB4, RGB4, and references', () {
      final arsc = _buildArscTable(
        strings: [],
        configs: [
          _TypeConfig(typeId: 5, entryIdx: 0, density: 0, dataType: 0x1c, data: 0x80112233), // ARGB8
          _TypeConfig(typeId: 5, entryIdx: 1, density: 0, dataType: 0x1d, data: 0x00445566), // RGB8
          _TypeConfig(typeId: 5, entryIdx: 2, density: 0, dataType: 0x1e, data: 0x8ABC), // ARGB4
          _TypeConfig(typeId: 5, entryIdx: 3, density: 0, dataType: 0x1f, data: 0x0DEF), // RGB4
          _TypeConfig(typeId: 5, entryIdx: 4, density: 0, dataType: 0x01, data: 0x7f050001), // ref -> RGB8
        ],
      );

      expect(resolveColorResId(arscTables: [arsc], resId: 0x7f050000), 0x80112233);
      expect(resolveColorResId(arscTables: [arsc], resId: 0x7f050001), 0xFF445566);
      expect(resolveColorResId(arscTables: [arsc], resId: 0x7f050002), 0x88AABBCC);
      expect(resolveColorResId(arscTables: [arsc], resId: 0x7f050003), 0xFFDDEEFF);
      expect(resolveColorResId(arscTables: [arsc], resId: 0x7f050004), 0xFF445566);
    });
  });
}

// ---------------------------------------------------------------------------
// Minimal synthetic binary XML & resources.arsc builders
// ---------------------------------------------------------------------------

class _TypeConfig {
  final int typeId;
  final int entryIdx;
  final int density;
  final int dataType;
  final int data;
  _TypeConfig({
    required this.typeId,
    required this.entryIdx,
    required this.density,
    required this.dataType,
    required this.data,
  });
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
  bd.setUint32(12, 0, Endian.little);
  bd.setUint32(16, 0x0100, Endian.little); // UTF-8
  bd.setUint32(20, stringsStart, Endian.little);
  bd.setUint32(24, 0, Endian.little);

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
      // attrExt at 16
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
  final out = BytesBuilder();
  final hdr = ByteData(8);
  hdr.setUint16(0, 0x0003, Endian.little);
  hdr.setUint16(2, 8, Endian.little);
  hdr.setUint32(4, totalSize, Endian.little);
  out.add(hdr.buffer.asUint8List());
  out.add(poolBytes);
  out.add(resMapBd.buffer.asUint8List());
  out.add(body.toBytes());
  return out.toBytes();
}

Uint8List _buildArscTable({
  required List<String> strings,
  required List<_TypeConfig> configs,
}) {
  final poolBytes = _buildStringPool(strings);

  final typeChunks = BytesBuilder();
  for (final cfg in configs) {
    // headerSize: 20 + 64 (ResTable_config) = 84
    const headerSize = 84;
    final entryCount = cfg.entryIdx + 1;
    final entriesStart = headerSize + entryCount * 4;
    const entrySize = 16; // ResTable_entry (8) + Res_value (8)
    final chunkSize = entriesStart + entrySize;

    final bd = ByteData(chunkSize);
    bd.setUint16(0, 0x0201, Endian.little);
    bd.setUint16(2, headerSize, Endian.little);
    bd.setUint32(4, chunkSize, Endian.little);
    bd.setUint8(8, cfg.typeId);
    bd.setUint8(9, 0);
    bd.setUint16(10, 0, Endian.little);
    bd.setUint32(12, entryCount, Endian.little);
    bd.setUint32(16, entriesStart, Endian.little);
    // ResTable_config at offset 20
    bd.setUint32(20, 64, Endian.little); // config size
    bd.setUint16(20 + 14, cfg.density, Endian.little); // density at offset 14

    for (var i = 0; i < entryCount; i++) {
      bd.setUint32(
        headerSize + i * 4,
        i == cfg.entryIdx ? 0 : 0xFFFFFFFF,
        Endian.little,
      );
    }

    // ResTable_entry at entriesStart
    bd.setUint16(entriesStart, 8, Endian.little);
    bd.setUint16(entriesStart + 2, 0, Endian.little);
    bd.setUint32(entriesStart + 4, 0, Endian.little);
    // Res_value at entriesStart + 8
    bd.setUint16(entriesStart + 8, 8, Endian.little);
    bd.setUint8(entriesStart + 10, 0);
    bd.setUint8(entriesStart + 11, cfg.dataType);
    bd.setUint32(entriesStart + 12, cfg.data, Endian.little);

    typeChunks.add(bd.buffer.asUint8List());
  }

  const pkgHeaderSize = 288;
  final pkgSize = pkgHeaderSize + typeChunks.length;
  final pkgHdr = ByteData(pkgHeaderSize);
  pkgHdr.setUint16(0, 0x0200, Endian.little);
  pkgHdr.setUint16(2, pkgHeaderSize, Endian.little);
  pkgHdr.setUint32(4, pkgSize, Endian.little);
  pkgHdr.setUint32(8, 0x7f, Endian.little);

  final totalSize = 12 + poolBytes.length + pkgSize;
  final tblHdr = ByteData(12);
  tblHdr.setUint16(0, 0x0002, Endian.little);
  tblHdr.setUint16(2, 12, Endian.little);
  tblHdr.setUint32(4, totalSize, Endian.little);
  tblHdr.setUint32(8, 1, Endian.little);

  final out = BytesBuilder();
  out.add(tblHdr.buffer.asUint8List());
  out.add(poolBytes);
  out.add(pkgHdr.buffer.asUint8List());
  out.add(typeChunks.toBytes());
  return out.toBytes();
}
