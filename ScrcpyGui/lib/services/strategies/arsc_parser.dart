/// Minimal Android resources.arsc + binary AndroidManifest.xml parser.
///
/// Resolves the app icon path and app label from an APK without requiring
/// aapt2 or apktool.
///
/// Approach:
///   1. Parse binary AndroidManifest.xml to extract the android:icon or
///      android:label attribute.
///   2. Parse resources.arsc to resolve resource IDs to a file path string
///      (e.g. "res/Ab.png") or a localized label string.
library;

import 'dart:convert';
import 'dart:typed_data';

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Returns the icon file path(s) inside the APK for the given [arscBytes] and
/// [manifestBytes], ordered best-density-first.
///
/// Returns an empty list if parsing fails or no icon is found.
/// If [outResId] is provided, it will be set to the raw android:icon resource
/// ID found in the manifest (useful for debugging when resolution fails).
List<String> resolveIconPaths({
  required Uint8List arscBytes,
  required Uint8List manifestBytes,
  List<int?>? outResId,
}) {
  try {
    final iconResId = _parseManifestIconResId(manifestBytes);
    if (outResId != null) outResId.add(iconResId);
    if (iconResId == null) return [];
    return _resolveResId(arscBytes, iconResId);
  } catch (_) {
    return [];
  }
}

/// Resolves a resource ID directly against the given [arscBytes].
///
/// Useful for resolving a known res ID against a split APK's resources.arsc.
/// Returns an empty list if parsing fails or the ID is not found.
List<String> resolveResIdFromArsc({
  required Uint8List arscBytes,
  required int resId,
}) {
  try {
    return _resolveResId(arscBytes, resId);
  } catch (_) {
    return [];
  }
}

/// Resolves the application's friendly label (`<application android:label>`)
/// from [manifestBytes] and optional [arscBytes].
///
/// If [outResId] is provided and `android:label` is a resource reference, the
/// raw resource ID is appended to it (useful for split-APK fallback).
/// Returns null if parsing fails or no non-empty label is found.
String? resolveAppLabel({
  required Uint8List manifestBytes,
  Uint8List? arscBytes,
  List<int?>? outResId,
}) {
  try {
    final attr = _parseManifestApplicationAttr(
      manifestBytes,
      'label',
      targetAttrResId: _attrResIdLabel,
    );
    if (attr == null) return null;
    if (attr.dataType == 0x03 /* TYPE_STRING */) {
      final s = attr.str?.trim();
      return (s != null && s.isNotEmpty) ? s : null;
    }
    if (attr.dataType == 0x01 /* TYPE_REFERENCE */) {
      outResId?.add(attr.data);
      if (arscBytes != null) {
        return _resolveStringResId(arscBytes, attr.data);
      }
    }
    return null;
  } catch (_) {
    return null;
  }
}

/// Resolves a string resource ID directly against [arscBytes], preferring the
/// default locale, then English, then any available locale.
///
/// Returns null if parsing fails or no non-empty string is found.
String? resolveStringResIdFromArsc({
  required Uint8List arscBytes,
  required int resId,
}) {
  try {
    return _resolveStringResId(arscBytes, resId);
  } catch (_) {
    return null;
  }
}

// ---------------------------------------------------------------------------
// Binary AndroidManifest.xml parser: extract <application> attributes
// ---------------------------------------------------------------------------

/// Chunk types used in binary XML.
const int _xmlChunkType = 0x0003;
const int _stringPoolType = 0x0001;
const int _xmlStartElement = 0x0102;
const int _xmlResourceMapType = 0x0180;
const int _attrResIdLabel = 0x01010001;
const int _attrResIdIcon = 0x01010002;
const String _attrNamespaceAndroid =
    'http://schemas.android.com/apk/res/android';

/// Parses binary AndroidManifest.xml and returns the android:icon resource ID,
/// or null if not found.
int? _parseManifestIconResId(Uint8List bytes) {
  final attr = _parseManifestApplicationAttr(
    bytes,
    'icon',
    targetAttrResId: _attrResIdIcon,
  );
  if (attr != null && attr.dataType == 0x01 /* TYPE_REFERENCE */) {
    return attr.data;
  }
  return null;
}

/// Parses binary AndroidManifest.xml and returns `(dataType, data, str)` for
/// the named Android-namespaced attribute on `<application>`, or null.
({int dataType, int data, String? str})? _parseManifestApplicationAttr(
  Uint8List bytes,
  String targetAttrName, {
  int? targetAttrResId,
}) {
  final bd = ByteData.sublistView(bytes);
  int pos = 0;

  // File header: must be XML chunk (0x0003)
  if (bd.lengthInBytes < 8 ||
      bd.getUint16(0, Endian.little) != _xmlChunkType) {
    return null;
  }
  final fileSize = bd.getUint32(4, Endian.little);
  pos = bd.getUint16(2, Endian.little); // skip file header

  // String pool: we need it to find attribute names
  if (pos + 8 > fileSize ||
      bd.getUint16(pos, Endian.little) != _stringPoolType) {
    return null;
  }
  final pool = _StringPool.parse(bd, pos);
  pos += bd.getUint32(pos + 4, Endian.little);

  List<int>? resMap;

  // Walk remaining chunks looking for XML_RESOURCE_MAP and START_ELEMENT "application"
  while (pos < fileSize) {
    final chunkType = bd.getUint16(pos, Endian.little);
    final chunkSize = bd.getUint32(pos + 4, Endian.little);
    if (chunkSize == 0) break;

    if (chunkType == _xmlResourceMapType) {
      final count = (chunkSize - 8) ~/ 4;
      resMap = [
        for (var i = 0; i < count; i++)
          bd.getUint32(pos + 8 + i * 4, Endian.little),
      ];
    } else if (chunkType == _xmlStartElement) {
      // ResXMLTree_attrExt starts after 16-byte ResXMLTree_node header
      final extOffset = pos + 16;
      final nameIdx = bd.getInt32(extOffset + 4, Endian.little);
      final elementName = pool.getString(nameIdx);

      if (elementName == 'application') {
        final attrCount = bd.getUint16(extOffset + 12, Endian.little);
        final attrStart = extOffset + 20; // 20-byte attrExt header
        const attrSize = 20;

        for (var i = 0; i < attrCount; i++) {
          final aOff = attrStart + i * attrSize;
          final attrNsIdx = bd.getInt32(aOff, Endian.little);
          final attrNameIdx = bd.getInt32(aOff + 4, Endian.little);
          final attrName = pool.getString(attrNameIdx);
          final attrNs = attrNsIdx >= 0 ? pool.getString(attrNsIdx) : '';

          final matchesByName =
              attrName == targetAttrName && attrNs == _attrNamespaceAndroid;
          final matchesByResId = targetAttrResId != null &&
              resMap != null &&
              attrNameIdx >= 0 &&
              attrNameIdx < resMap.length &&
              resMap[attrNameIdx] == targetAttrResId;

          if (matchesByName || matchesByResId) {
            // typedValue: size(2) + res0(1) + dataType(1) + data(4)
            final dataType = bd.getUint8(aOff + 15);
            final data = bd.getUint32(aOff + 16, Endian.little);
            final str = dataType == 0x03 ? pool.getString(data) : null;
            return (dataType: dataType, data: data, str: str);
          }
        }
      }
    }

    pos += chunkSize;
  }
  return null;
}

// ---------------------------------------------------------------------------
// resources.arsc parser: resolve resource ID to file path(s)
// ---------------------------------------------------------------------------

const int _tableChunkType = 0x0002;
const int _packageChunkType = 0x0200;
// const int _typeSpecChunkType = 0x0202; // reserved for future use
const int _typeChunkType = 0x0201;
const int _noEntry = 0xFFFFFFFF;
const int _noEntry16 = 0xFFFF;
const int _typeFlagSparse = 0x01;
const int _typeFlagOffset16 = 0x02;
const int _flagComplex = 0x0001;
const int _flagCompact = 0x0008;

/// Walks all `ResTable_type` entries in [arscBytes] matching [resId],
/// invoking [onEntry] for each simple (non-complex) entry found.
void _walkMatchingEntries(
  Uint8List arscBytes,
  int resId,
  void Function(
    _StringPool globalPool,
    ByteData bd,
    int chunkStart,
    int dataType,
    int data,
  ) onEntry,
) {
  final bd = ByteData.sublistView(arscBytes);

  if (bd.lengthInBytes < 12 ||
      bd.getUint16(0, Endian.little) != _tableChunkType) {
    return;
  }
  final fileHeaderSize = bd.getUint16(2, Endian.little);
  final fileSize = bd.getUint32(4, Endian.little);

  // Global string pool immediately follows header
  final globalPool = _StringPool.parse(bd, fileHeaderSize);
  final globalPoolSize = bd.getUint32(fileHeaderSize + 4, Endian.little);

  final targetPkgId = (resId >> 24) & 0xFF;
  final targetTypeId = (resId >> 16) & 0xFF; // 1-based
  final targetEntryIdx = resId & 0xFFFF;

  int pos = fileHeaderSize + globalPoolSize;
  while (pos < fileSize) {
    final chunkType = bd.getUint16(pos, Endian.little);
    final chunkSize = bd.getUint32(pos + 4, Endian.little);
    if (chunkSize == 0) break;

    if (chunkType == _packageChunkType) {
      final pkgId = bd.getUint32(pos + 8, Endian.little);
      if (pkgId == targetPkgId) {
        final pkgHeaderSize = bd.getUint16(pos + 2, Endian.little);
        final typeIdOffset = pkgHeaderSize >= 288
            ? bd.getUint32(pos + 284, Endian.little)
            : 0;
        final adjustedTargetTypeId = targetTypeId - typeIdOffset;

        int typePos = pos + pkgHeaderSize;
        final pkgEnd = pos + chunkSize;
        while (typePos < pkgEnd) {
          if (typePos + 8 > pkgEnd) break;
          final tType = bd.getUint16(typePos, Endian.little);
          final tSize = bd.getUint32(typePos + 4, Endian.little);
          if (tSize == 0) break;

          if (tType == _typeChunkType) {
            final typeId = bd.getUint8(typePos + 8);
            if (typeId == adjustedTargetTypeId) {
              _readEntryFromTypeChunk(
                bd,
                typePos,
                globalPool,
                targetEntryIdx,
                onEntry,
              );
            }
          }
          typePos += tSize;
        }
      }
    }

    pos += chunkSize;
  }
}

void _readEntryFromTypeChunk(
  ByteData bd,
  int chunkStart,
  _StringPool globalPool,
  int targetEntryIdx,
  void Function(
    _StringPool globalPool,
    ByteData bd,
    int chunkStart,
    int dataType,
    int data,
  ) onEntry,
) {
  final headerSize = bd.getUint16(chunkStart + 2, Endian.little);
  final typeFlags = bd.getUint8(chunkStart + 9);
  final entryCount = bd.getUint32(chunkStart + 12, Endian.little);
  final entriesStart = bd.getUint32(chunkStart + 16, Endian.little);

  final offsetTableStart = chunkStart + headerSize;
  int? entryOffset;

  if ((typeFlags & _typeFlagSparse) != 0) {
    // Sparse type: entryCount sorted 4-byte pairs (uint16 idx, uint16 offset/4).
    var lo = 0;
    var hi = entryCount - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final idx = bd.getUint16(offsetTableStart + mid * 4, Endian.little);
      if (idx == targetEntryIdx) {
        entryOffset =
            bd.getUint16(offsetTableStart + mid * 4 + 2, Endian.little) * 4;
        break;
      } else if (idx < targetEntryIdx) {
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    if (entryOffset == null) return;
  } else if ((typeFlags & _typeFlagOffset16) != 0) {
    if (targetEntryIdx >= entryCount) return;
    final raw = bd.getUint16(
      offsetTableStart + targetEntryIdx * 2,
      Endian.little,
    );
    if (raw == _noEntry16) return;
    entryOffset = raw * 4;
  } else {
    if (targetEntryIdx >= entryCount) return;
    final raw = bd.getUint32(
      offsetTableStart + targetEntryIdx * 4,
      Endian.little,
    );
    if (raw == _noEntry) return;
    entryOffset = raw;
  }

  final entryStart = chunkStart + entriesStart + entryOffset;
  final entryFlags = bd.getUint16(entryStart + 2, Endian.little);

  final int dataType;
  final int data;
  if ((entryFlags & _flagCompact) != 0) {
    // Compact ResTable_entry (8 bytes): key(2), flags(2) with dataType in high byte, data(4)
    dataType = (entryFlags >> 8) & 0xFF;
    data = bd.getUint32(entryStart + 4, Endian.little);
  } else {
    if ((entryFlags & _flagComplex) != 0) return;
    final entrySize = bd.getUint16(entryStart, Endian.little);
    final valueOffset = entryStart + entrySize;
    dataType = bd.getUint8(valueOffset + 3);
    data = bd.getUint32(valueOffset + 4, Endian.little);
  }

  onEntry(globalPool, bd, chunkStart, dataType, data);
}

/// Resolves [resId] against [arscBytes], returning candidate file paths
/// ordered by density (highest first).
List<String> _resolveResId(Uint8List arscBytes, int resId, [Set<int>? visited]) {
  final seen = visited ?? <int>{};
  if (!seen.add(resId)) return []; // cycle guard

  final candidates = <_IconCandidate>[];
  _walkMatchingEntries(arscBytes, resId, (globalPool, bd, chunkStart, dataType, data) {
    // ResTable_config starts at chunkStart+20; density is at config offset 12.
    final density = bd.getUint16(chunkStart + 20 + 12, Endian.little);

    if (dataType == 0x03 /* TYPE_STRING */) {
      final path = globalPool.getString(data);
      if (path.isNotEmpty) {
        candidates.add(_IconCandidate(path, density));
      }
    } else if (dataType == 0x01 /* TYPE_REFERENCE */) {
      final resolved = _resolveResId(arscBytes, data, seen);
      for (final path in resolved) {
        candidates.add(_IconCandidate(path, density));
      }
    }
  });

  if (candidates.isEmpty) return [];

  // Filter out XML paths (adaptive icon descriptors, not raster images) and
  // ANYDPI sentinel (0xFFFE = 65534) which sorts numerically above real densities
  // but cannot be rendered directly as a bitmap.
  final rasterCandidates = candidates
      .where((c) => !c.path.endsWith('.xml') && c.density < 0xFFFE)
      .toList();

  // If filtering removed everything (e.g. app only ships adaptive icons), fall
  // back to the full list so callers can at least attempt extraction.
  final sorted = rasterCandidates.isNotEmpty ? rasterCandidates : candidates;

  // Sort: highest density first (density=0 means "any", treat as medium)
  sorted.sort((a, b) {
    final da = a.density == 0 ? 160 : a.density;
    final db = b.density == 0 ? 160 : b.density;
    return db.compareTo(da); // descending
  });

  return sorted.map((c) => c.path).toList();
}

/// Resolves a string [resId] against [arscBytes] with locale priority:
/// default (0), generic English (1), regional English (2), other (3).
String? _resolveStringResId(
  Uint8List arscBytes,
  int resId, [
  Set<int>? visited,
]) {
  final seen = visited ?? <int>{};
  if (!seen.add(resId)) return null; // cycle guard

  String? bestValue;
  var bestPriority = 4;

  _walkMatchingEntries(arscBytes, resId, (globalPool, bd, chunkStart, dataType, data) {
    // ResTable_config starts at chunkStart+20; locale bytes are at offsets 8..11.
    final configOffset = chunkStart + 20;
    final lang0 = bd.getUint8(configOffset + 8);
    final lang1 = bd.getUint8(configOffset + 9);
    final country0 = bd.getUint8(configOffset + 10);
    final country1 = bd.getUint8(configOffset + 11);

    final int priority;
    if (lang0 == 0 && lang1 == 0 && country0 == 0 && country1 == 0) {
      priority = 0; // default
    } else if (lang0 == 0x65 && lang1 == 0x6E && country0 == 0 && country1 == 0) {
      priority = 1; // generic English ("en")
    } else if (lang0 == 0x65 && lang1 == 0x6E) {
      priority = 2; // regional English ("en-XX")
    } else {
      priority = 3; // any other locale
    }

    if (priority >= bestPriority) return;

    String? value;
    if (dataType == 0x03 /* TYPE_STRING */) {
      value = globalPool.getString(data).trim();
    } else if (dataType == 0x01 /* TYPE_REFERENCE */) {
      value = _resolveStringResId(arscBytes, data, seen);
    }

    if (value != null && value.isNotEmpty) {
      bestValue = value;
      bestPriority = priority;
    }
  });

  return bestValue;
}

class _IconCandidate {
  final String path;
  final int density;
  _IconCandidate(this.path, this.density);
}

// ---------------------------------------------------------------------------
// String pool reader
// ---------------------------------------------------------------------------

class _StringPool {
  final List<String> _strings;
  _StringPool(this._strings);

  String getString(int idx) {
    if (idx < 0 || idx >= _strings.length) return '';
    return _strings[idx];
  }

  static _StringPool parse(ByteData bd, int start) {
    // Chunk header: type(2), headerSize(2), size(4)
    final headerSize = bd.getUint16(start + 2, Endian.little);
    final stringCount = bd.getUint32(start + 8, Endian.little);
    final flags = bd.getUint32(start + 16, Endian.little);
    final stringsStart = bd.getUint32(start + 20, Endian.little);
    final isUtf8 = (flags & 0x0100) != 0;

    final strings = <String>[];
    final offsetsBase = start + headerSize;

    for (var i = 0; i < stringCount; i++) {
      final strOffset = bd.getUint32(offsetsBase + i * 4, Endian.little);
      final absOffset = start + stringsStart + strOffset;
      try {
        strings.add(isUtf8
            ? _readUtf8String(bd, absOffset)
            : _readUtf16String(bd, absOffset));
      } catch (_) {
        strings.add('');
      }
    }
    return _StringPool(strings);
  }

  static String _readUtf16String(ByteData bd, int offset) {
    // uint16 charCount, then chars, then null terminator
    int len = bd.getUint16(offset, Endian.little);
    if (len == 0) return '';
    // Handle multi-word length (high bit set)
    int pos = offset + 2;
    if ((len & 0x8000) != 0) {
      len = ((len & 0x7FFF) << 16) | bd.getUint16(pos, Endian.little);
      pos += 2;
    }
    final chars = <int>[];
    for (var i = 0; i < len; i++) {
      chars.add(bd.getUint16(pos + i * 2, Endian.little));
    }
    return String.fromCharCodes(chars);
  }

  static String _readUtf8String(ByteData bd, int offset) {
    // uint8 charLen (UTF-16 char count), then uint8 byteLen, then bytes
    int pos = offset;
    int charLen = bd.getUint8(pos++);
    if ((charLen & 0x80) != 0) {
      charLen = ((charLen & 0x7F) << 8) | bd.getUint8(pos++);
    }
    int byteLen = bd.getUint8(pos++);
    if ((byteLen & 0x80) != 0) {
      byteLen = ((byteLen & 0x7F) << 8) | bd.getUint8(pos++);
    }
    if (byteLen == 0) return '';
    final bytes = Uint8List(byteLen);
    for (var i = 0; i < byteLen; i++) {
      bytes[i] = bd.getUint8(pos + i);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }
}
