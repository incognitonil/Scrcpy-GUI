/// Minimal Android resources.arsc + binary AndroidManifest.xml parser.
///
/// Resolves the app icon path and app label from an APK without requiring
/// aapt2 or apktool.
///
/// Approach:
///   1. Parse binary AndroidManifest.xml to extract android:icon,
///      android:roundIcon, launcher activity icons, or android:label.
///   2. Parse resources.arsc to resolve resource IDs to file path strings
///      (e.g. "res/Ab.png") or localized label strings.
///   3. Parse binary drawable XML (e.g. <adaptive-icon>, <inset>, <bitmap>)
///      to follow indirections to raster foreground/drawable assets.
library;

import 'dart:convert';
import 'dart:typed_data';

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Returns the raster icon file path(s) inside the APK for the given
/// [arscBytes] and [manifestBytes], ordered best-density-first.
///
/// Returns an empty list if parsing fails or no raster icon is found.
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

/// Resolves a resource ID directly against the given [arscBytes], returning
/// only raster icon paths ordered best-density-first.
///
/// Useful for resolving a known res ID against a split APK's resources.arsc.
/// Returns an empty list if parsing fails or no raster path is found.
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

/// Extracts candidate icon resource IDs from binary [manifestBytes] in
/// Android launcher priority order:
///   1. [preferredActivity] `android:icon` and `android:roundIcon` (if given)
///   2. Enabled `MAIN`+`LAUNCHER` `<activity>` / `<activity-alias>` icons
///   3. `<application android:icon>` and `<application android:roundIcon>`
///   4. Disabled `MAIN`+`LAUNCHER` entries as last-resort fallback
///
/// Returned list is deduplicated while preserving priority order.
List<int> parseManifestIconResIds(
  Uint8List manifestBytes, {
  String? preferredActivity,
}) {
  try {
    return _parseManifestIconResIdsInternal(
      manifestBytes,
      preferredActivity: preferredActivity,
    );
  } catch (_) {
    return [];
  }
}

/// Extracts candidate `android:label` values from binary [manifestBytes] in
/// Android launcher priority order:
///   1. [preferredActivity] `android:label` (if given)
///   2. Enabled `MAIN`+`LAUNCHER` `<activity>` / `<activity-alias>` `android:label`
///   3. `<application android:label>`
///   4. Disabled `MAIN`+`LAUNCHER` entries as last-resort fallback
List<ManifestLabelCandidate> parseManifestLabelCandidates(
  Uint8List manifestBytes, {
  String? preferredActivity,
}) {
  try {
    return _parseManifestLabelCandidatesInternal(
      manifestBytes,
      preferredActivity: preferredActivity,
    );
  } catch (_) {
    return [];
  }
}

/// Resolves [resId] across all [arscTables] (base + split APKs), separating
/// raster image paths (sorted best-density-first, excluding `.xml` and `.9.png`)
/// from drawable `.xml` paths.
({List<String> rasterPaths, List<String> xmlPaths}) resolveDrawableCandidates({
  required List<Uint8List> arscTables,
  required int resId,
}) {
  try {
    final seen = <int>{};
    final rasterCandidates = <_IconCandidate>[];
    final xmlCandidates = <String>[];
    _collectDrawableCandidates(
      arscTables,
      resId,
      seen,
      rasterCandidates,
      xmlCandidates,
    );

    rasterCandidates.sort((a, b) => _densityScore(b.density).compareTo(_densityScore(a.density)));

    final rasterPaths = <String>[];
    final seenRaster = <String>{};
    for (final c in rasterCandidates) {
      if (seenRaster.add(c.path)) rasterPaths.add(c.path);
    }

    final xmlPaths = <String>[];
    final seenXml = <String>{};
    for (final p in xmlCandidates) {
      if (seenXml.add(p)) xmlPaths.add(p);
    }

    return (rasterPaths: rasterPaths, xmlPaths: xmlPaths);
  } catch (_) {
    return (rasterPaths: const [], xmlPaths: const []);
  }
}

/// Parses a binary Android drawable XML ([xmlBytes]) and returns referenced
/// drawable resource IDs (`android:drawable` or `android:src`).
///
/// - For `<vector>` / `<animated-vector>`, returns `[]`.
/// - For `<adaptive-icon>`, extracts refs from `<foreground>` and `<monochrome>`
///   (ignoring `<background>`), ordered foreground-first.
/// - For container drawables (`inset`, `bitmap`, `layer-list`, `scale`, `clip`,
///   `rotate`, `selector`, `level-list`), collects all `android:drawable` /
///   `android:src` references.
List<int> parseDrawableXmlRefIds(Uint8List xmlBytes) {
  try {
    return _parseDrawableXmlRefIdsInternal(xmlBytes);
  } catch (_) {
    return [];
  }
}

/// Resolves the application's friendly label from [manifestBytes] and
/// optional [arscBytes] / [arscTables] in Android launcher priority order:
///   1. [preferredActivity] `android:label` (if provided and matched)
///   2. Enabled `MAIN`+`LAUNCHER` `<activity>` / `<activity-alias>` `android:label`
///   3. `<application android:label>`
///   4. Disabled `MAIN`+`LAUNCHER` entries as last-resort fallback
///
/// If [outResId] is provided and a candidate `android:label` is a resource
/// reference, its raw resource ID is appended to [outResId] (useful for
/// split-APK fallback). Returns null if parsing fails or no non-empty label
/// is found.
String? resolveAppLabel({
  required Uint8List manifestBytes,
  Uint8List? arscBytes,
  List<Uint8List>? arscTables,
  String? preferredActivity,
  List<int?>? outResId,
}) {
  try {
    final tables = <Uint8List>[
      if (arscTables != null) ...arscTables,
      if (arscBytes != null) arscBytes,
    ];
    final candidates = parseManifestLabelCandidates(
      manifestBytes,
      preferredActivity: preferredActivity,
    );
    for (final candidate in candidates) {
      final lit = candidate.literal?.trim();
      if (lit != null && lit.isNotEmpty) {
        return lit;
      }
      final resId = candidate.resId;
      if (resId != null && resId != 0) {
        outResId?.add(resId);
        if (tables.isNotEmpty) {
          final resolved = _resolveStringResId(tables, resId);
          if (resolved != null && resolved.isNotEmpty) {
            return resolved;
          }
        }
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
  return resolveStringResIdFromArscTables(
    arscTables: [arscBytes],
    resId: resId,
  );
}

/// Resolves a string resource ID across all [arscTables] (base + split APKs),
/// preferring the default locale, then English, then any available locale.
String? resolveStringResIdFromArscTables({
  required List<Uint8List> arscTables,
  required int resId,
}) {
  try {
    return _resolveStringResId(arscTables, resId);
  } catch (_) {
    return null;
  }
}

/// Resolves a color resource ID across [arscTables] to an ARGB `0xAARRGGBB`
/// integer, following `@color/...` reference chains.
int? resolveColorResId({
  required List<Uint8List> arscTables,
  required int resId,
}) {
  try {
    return _resolveColorResId(arscTables, resId, <int>{});
  } catch (_) {
    return null;
  }
}

/// A parsed attribute from a binary Android XML element.
class BinaryXmlAttr {
  final String namespace;
  final String name;
  final int? resId;
  final int dataType;
  final int data;
  final String? stringValue;

  const BinaryXmlAttr({
    required this.namespace,
    required this.name,
    this.resId,
    required this.dataType,
    required this.data,
    this.stringValue,
  });
}

/// A parsed element node from a binary Android XML document.
class BinaryXmlNode {
  final String name;
  final List<BinaryXmlAttr> attrs;
  final List<BinaryXmlNode> children;

  const BinaryXmlNode({
    required this.name,
    required this.attrs,
    required this.children,
  });

  /// Looks up an attribute by [name] (in [namespace], defaulting to the
  /// Android namespace) or by its compiled resource ID [resId].
  BinaryXmlAttr? attr(
    String name, {
    int? resId,
    String namespace = _attrNamespaceAndroid,
  }) {
    for (final a in attrs) {
      if (a.name == name && a.namespace == namespace) return a;
      if (resId != null && a.resId == resId) return a;
    }
    return null;
  }

  /// Returns direct child elements whose tag name equals [name].
  List<BinaryXmlNode> childrenNamed(String name) =>
      [for (final c in children) if (c.name == name) c];
}

/// Parses a binary Android XML document into a [BinaryXmlNode] tree.
/// Returns null if [bytes] is not a valid binary XML chunk.
BinaryXmlNode? parseBinaryXml(Uint8List bytes) {
  try {
    return _parseBinaryXmlInternal(bytes);
  } catch (_) {
    return null;
  }
}

/// A candidate `android:label` extracted from `AndroidManifest.xml`.
class ManifestLabelCandidate {
  final String? literal;
  final int? resId;
  const ManifestLabelCandidate({this.literal, this.resId});
}

// ---------------------------------------------------------------------------
// Binary XML constants & helpers
// ---------------------------------------------------------------------------

const int _xmlChunkType = 0x0003;
const int _stringPoolType = 0x0001;
const int _xmlStartElement = 0x0102;
const int _xmlEndElement = 0x0103;
const int _xmlResourceMapType = 0x0180;

const int _attrResIdLabel = 0x01010001;
const int _attrResIdIcon = 0x01010002;
const int _attrResIdName = 0x01010003;
const int _attrResIdEnabled = 0x0101000e;
const int _attrResIdSrc = 0x01010119;
const int _attrResIdDrawable = 0x01010199;
const int _attrResIdRoundIcon = 0x0101052c;

const int _typeReference = 0x01;
const int _typeString = 0x03;
const int _typeDynamicReference = 0x07;
const int _typeIntDec = 0x10;
const int _typeIntBoolean = 0x12;
const int _typeIntColorArgb8 = 0x1c;
const int _typeIntColorRgb8 = 0x1d;
const int _typeIntColorArgb4 = 0x1e;
const int _typeIntColorRgb4 = 0x1f;

const String _attrNamespaceAndroid =
    'http://schemas.android.com/apk/res/android';

bool _isRefType(int dataType) =>
    dataType == _typeReference || dataType == _typeDynamicReference;

bool _matchesAttr(
  _StringPool pool,
  List<int>? resMap,
  int attrNsIdx,
  int attrNameIdx,
  String targetName,
  int? targetResId,
) {
  final attrName = pool.getString(attrNameIdx);
  final attrNs = attrNsIdx >= 0 ? pool.getString(attrNsIdx) : '';
  if (attrName == targetName && attrNs == _attrNamespaceAndroid) return true;
  if (targetResId != null &&
      resMap != null &&
      attrNameIdx >= 0 &&
      attrNameIdx < resMap.length &&
      resMap[attrNameIdx] == targetResId) {
    return true;
  }
  return false;
}

({int attrStart, int attrSize, int attrCount}) _readStartElementAttrBounds(
  ByteData bd,
  int extOffset,
) {
  final rawAttrStart = bd.getUint16(extOffset + 8, Endian.little);
  final rawAttrSize = bd.getUint16(extOffset + 10, Endian.little);
  final attrCount = bd.getUint16(extOffset + 12, Endian.little);
  final attrStart = extOffset + (rawAttrStart > 0 ? rawAttrStart : 20);
  final attrSize = rawAttrSize > 0 ? rawAttrSize : 20;
  return (attrStart: attrStart, attrSize: attrSize, attrCount: attrCount);
}

// ---------------------------------------------------------------------------
// Binary AndroidManifest.xml parser
// ---------------------------------------------------------------------------

int? _parseManifestIconResId(Uint8List bytes) {
  final attr = _parseManifestApplicationAttr(
    bytes,
    'icon',
    targetAttrResId: _attrResIdIcon,
  );
  if (attr != null && _isRefType(attr.dataType)) {
    return attr.data;
  }
  return null;
}

({int dataType, int data, String? str})? _parseManifestApplicationAttr(
  Uint8List bytes,
  String targetAttrName, {
  int? targetAttrResId,
}) {
  final bd = ByteData.sublistView(bytes);
  if (bd.lengthInBytes < 8 ||
      bd.getUint16(0, Endian.little) != _xmlChunkType) {
    return null;
  }
  final rawFileSize = bd.getUint32(4, Endian.little);
  final fileSize = rawFileSize <= bd.lengthInBytes ? rawFileSize : bd.lengthInBytes;
  int pos = bd.getUint16(2, Endian.little);

  if (pos + 8 > fileSize ||
      bd.getUint16(pos, Endian.little) != _stringPoolType) {
    return null;
  }
  final pool = _StringPool.parse(bd, pos);
  pos += bd.getUint32(pos + 4, Endian.little);

  List<int>? resMap;

  while (pos + 8 <= fileSize) {
    final chunkType = bd.getUint16(pos, Endian.little);
    final chunkSize = bd.getUint32(pos + 4, Endian.little);
    if (chunkSize < 8 || pos + chunkSize > fileSize) break;

    if (chunkType == _xmlResourceMapType) {
      final count = (chunkSize - 8) ~/ 4;
      resMap = [
        for (var i = 0; i < count; i++)
          bd.getUint32(pos + 8 + i * 4, Endian.little),
      ];
    } else if (chunkType == _xmlStartElement && pos + 36 <= fileSize) {
      final extOffset = pos + 16;
      final nameIdx = bd.getInt32(extOffset + 4, Endian.little);
      final elementName = pool.getString(nameIdx);

      if (elementName == 'application') {
        final bounds = _readStartElementAttrBounds(bd, extOffset);
        for (var i = 0; i < bounds.attrCount; i++) {
          final aOff = bounds.attrStart + i * bounds.attrSize;
          if (aOff + 20 > pos + chunkSize) break;
          final attrNsIdx = bd.getInt32(aOff, Endian.little);
          final attrNameIdx = bd.getInt32(aOff + 4, Endian.little);

          if (_matchesAttr(
            pool,
            resMap,
            attrNsIdx,
            attrNameIdx,
            targetAttrName,
            targetAttrResId,
          )) {
            final dataType = bd.getUint8(aOff + 15);
            final data = bd.getUint32(aOff + 16, Endian.little);
            final str = dataType == _typeString ? pool.getString(data) : null;
            return (dataType: dataType, data: data, str: str);
          }
        }
      }
    }

    pos += chunkSize;
  }
  return null;
}

bool _matchesActivityName(
  String? manifestPkg,
  String? attrName,
  String? preferredActivity,
) {
  if (preferredActivity == null ||
      preferredActivity.isEmpty ||
      attrName == null ||
      attrName.isEmpty) {
    return false;
  }

  final slashIdx = preferredActivity.indexOf('/');
  final prefPkg = slashIdx >= 0 ? preferredActivity.substring(0, slashIdx) : null;
  final prefCls = slashIdx >= 0
      ? preferredActivity.substring(slashIdx + 1)
      : preferredActivity;
  final fullPref = (prefCls.startsWith('.') && prefPkg != null && prefPkg.isNotEmpty)
      ? '$prefPkg$prefCls'
      : prefCls;

  final String fullAttr;
  if (attrName.startsWith('.') && manifestPkg != null && manifestPkg.isNotEmpty) {
    fullAttr = '$manifestPkg$attrName';
  } else if (!attrName.contains('.') &&
      manifestPkg != null &&
      manifestPkg.isNotEmpty) {
    fullAttr = '$manifestPkg.$attrName';
  } else {
    fullAttr = attrName;
  }

  if (fullAttr == fullPref || attrName == prefCls) return true;
  if (prefPkg != null &&
      prefPkg.isNotEmpty &&
      attrName.startsWith('.') &&
      '$prefPkg$attrName' == fullPref) {
    return true;
  }
  return false;
}

class _ManifestParsedData {
  final int? appIcon;
  final int? appRoundIcon;
  final ManifestLabelCandidate? appLabel;
  final List<int> preferredIcons;
  final List<int> enabledLauncherIcons;
  final List<int> disabledLauncherIcons;
  final List<ManifestLabelCandidate> preferredLabels;
  final List<ManifestLabelCandidate> enabledLauncherLabels;
  final List<ManifestLabelCandidate> disabledLauncherLabels;

  _ManifestParsedData({
    this.appIcon,
    this.appRoundIcon,
    this.appLabel,
    required this.preferredIcons,
    required this.enabledLauncherIcons,
    required this.disabledLauncherIcons,
    required this.preferredLabels,
    required this.enabledLauncherLabels,
    required this.disabledLauncherLabels,
  });
}

_ManifestParsedData? _parseManifestData(
  Uint8List bytes, {
  String? preferredActivity,
}) {
  final bd = ByteData.sublistView(bytes);
  if (bd.lengthInBytes < 8 ||
      bd.getUint16(0, Endian.little) != _xmlChunkType) {
    return null;
  }
  final rawFileSize = bd.getUint32(4, Endian.little);
  final fileSize = rawFileSize <= bd.lengthInBytes ? rawFileSize : bd.lengthInBytes;
  int pos = bd.getUint16(2, Endian.little);

  if (pos + 8 > fileSize ||
      bd.getUint16(pos, Endian.little) != _stringPoolType) {
    return null;
  }
  final pool = _StringPool.parse(bd, pos);
  pos += bd.getUint32(pos + 4, Endian.little);

  List<int>? resMap;
  String? manifestPkg;
  int? appIcon;
  int? appRoundIcon;
  ManifestLabelCandidate? appLabel;
  final preferredIcons = <int>[];
  final enabledLauncherIcons = <int>[];
  final disabledLauncherIcons = <int>[];
  final preferredLabels = <ManifestLabelCandidate>[];
  final enabledLauncherLabels = <ManifestLabelCandidate>[];
  final disabledLauncherLabels = <ManifestLabelCandidate>[];

  // State for tracking the current <activity> or <activity-alias>
  int depth = 0;
  int? activityDepth;
  String? activityName;
  bool activityEnabled = true;
  int? activityIcon;
  int? activityRoundIcon;
  ManifestLabelCandidate? activityLabel;
  bool inIntentFilter = false;
  int? intentFilterDepth;
  bool hasMainAction = false;
  bool hasLauncherCategory = false;

  ManifestLabelCandidate? readLabelAttr(
    int attrNsIdx,
    int attrNameIdx,
    int dataType,
    int data,
  ) {
    if (!_matchesAttr(pool, resMap, attrNsIdx, attrNameIdx, 'label', _attrResIdLabel)) {
      return null;
    }
    if (dataType == _typeString) {
      final str = pool.getString(data).trim();
      if (str.isNotEmpty) return ManifestLabelCandidate(literal: str);
    } else if (_isRefType(dataType) && data != 0) {
      return ManifestLabelCandidate(resId: data);
    }
    return null;
  }

  while (pos + 8 <= fileSize) {
    final chunkType = bd.getUint16(pos, Endian.little);
    final chunkSize = bd.getUint32(pos + 4, Endian.little);
    if (chunkSize < 8 || pos + chunkSize > fileSize) break;

    if (chunkType == _xmlResourceMapType) {
      final count = (chunkSize - 8) ~/ 4;
      resMap = [
        for (var i = 0; i < count; i++)
          bd.getUint32(pos + 8 + i * 4, Endian.little),
      ];
    } else if (chunkType == _xmlStartElement && pos + 36 <= fileSize) {
      depth++;
      final extOffset = pos + 16;
      final nameIdx = bd.getInt32(extOffset + 4, Endian.little);
      final elementName = pool.getString(nameIdx);
      final bounds = _readStartElementAttrBounds(bd, extOffset);

      if (elementName == 'manifest') {
        for (var i = 0; i < bounds.attrCount; i++) {
          final aOff = bounds.attrStart + i * bounds.attrSize;
          if (aOff + 20 > pos + chunkSize) break;
          final attrNsIdx = bd.getInt32(aOff, Endian.little);
          final attrNameIdx = bd.getInt32(aOff + 4, Endian.little);
          final attrName = pool.getString(attrNameIdx);
          final attrNs = attrNsIdx >= 0 ? pool.getString(attrNsIdx) : '';
          if (attrName == 'package' && attrNs.isEmpty) {
            final dataType = bd.getUint8(aOff + 15);
            final data = bd.getUint32(aOff + 16, Endian.little);
            if (dataType == _typeString) {
              manifestPkg = pool.getString(data).trim();
            }
          }
        }
      } else if (elementName == 'application') {
        for (var i = 0; i < bounds.attrCount; i++) {
          final aOff = bounds.attrStart + i * bounds.attrSize;
          if (aOff + 20 > pos + chunkSize) break;
          final attrNsIdx = bd.getInt32(aOff, Endian.little);
          final attrNameIdx = bd.getInt32(aOff + 4, Endian.little);
          final dataType = bd.getUint8(aOff + 15);
          final data = bd.getUint32(aOff + 16, Endian.little);

          appLabel ??= readLabelAttr(attrNsIdx, attrNameIdx, dataType, data);
          if (!_isRefType(dataType) || data == 0) continue;

          if (_matchesAttr(pool, resMap, attrNsIdx, attrNameIdx, 'icon', _attrResIdIcon)) {
            appIcon ??= data;
          } else if (_matchesAttr(pool, resMap, attrNsIdx, attrNameIdx, 'roundIcon', _attrResIdRoundIcon)) {
            appRoundIcon ??= data;
          }
        }
      } else if (elementName == 'activity' || elementName == 'activity-alias') {
        activityDepth = depth;
        activityName = null;
        activityEnabled = true;
        activityIcon = null;
        activityRoundIcon = null;
        activityLabel = null;
        hasMainAction = false;
        hasLauncherCategory = false;

        for (var i = 0; i < bounds.attrCount; i++) {
          final aOff = bounds.attrStart + i * bounds.attrSize;
          if (aOff + 20 > pos + chunkSize) break;
          final attrNsIdx = bd.getInt32(aOff, Endian.little);
          final attrNameIdx = bd.getInt32(aOff + 4, Endian.little);
          final dataType = bd.getUint8(aOff + 15);
          final data = bd.getUint32(aOff + 16, Endian.little);

          if (_matchesAttr(pool, resMap, attrNsIdx, attrNameIdx, 'name', _attrResIdName)) {
            if (dataType == _typeString) {
              activityName = pool.getString(data).trim();
            }
          } else if (_matchesAttr(pool, resMap, attrNsIdx, attrNameIdx, 'enabled', _attrResIdEnabled)) {
            if (dataType == _typeIntBoolean || dataType == _typeIntDec) {
              activityEnabled = data != 0;
            }
          } else {
            activityLabel ??= readLabelAttr(attrNsIdx, attrNameIdx, dataType, data);
            if (_isRefType(dataType) && data != 0) {
              if (_matchesAttr(pool, resMap, attrNsIdx, attrNameIdx, 'icon', _attrResIdIcon)) {
                activityIcon ??= data;
              } else if (_matchesAttr(pool, resMap, attrNsIdx, attrNameIdx, 'roundIcon', _attrResIdRoundIcon)) {
                activityRoundIcon ??= data;
              }
            }
          }
        }
      } else if (activityDepth != null && elementName == 'intent-filter') {
        inIntentFilter = true;
        intentFilterDepth = depth;
      } else if (inIntentFilter &&
          (elementName == 'action' || elementName == 'category')) {
        for (var i = 0; i < bounds.attrCount; i++) {
          final aOff = bounds.attrStart + i * bounds.attrSize;
          if (aOff + 20 > pos + chunkSize) break;
          final attrNsIdx = bd.getInt32(aOff, Endian.little);
          final attrNameIdx = bd.getInt32(aOff + 4, Endian.little);
          if (_matchesAttr(pool, resMap, attrNsIdx, attrNameIdx, 'name', _attrResIdName)) {
            final dataType = bd.getUint8(aOff + 15);
            final data = bd.getUint32(aOff + 16, Endian.little);
            if (dataType == _typeString) {
              final val = pool.getString(data);
              if (elementName == 'action' && val == 'android.intent.action.MAIN') {
                hasMainAction = true;
              } else if (elementName == 'category' &&
                  val == 'android.intent.category.LAUNCHER') {
                hasLauncherCategory = true;
              }
            }
          }
        }
      }
    } else if (chunkType == _xmlEndElement) {
      if (inIntentFilter && depth == intentFilterDepth) {
        inIntentFilter = false;
        intentFilterDepth = null;
      }
      if (activityDepth != null && depth == activityDepth) {
        final isPreferred = _matchesActivityName(
          manifestPkg,
          activityName,
          preferredActivity,
        );
        final isLauncher = hasMainAction && hasLauncherCategory;

        if (isPreferred) {
          if (activityIcon != null) preferredIcons.add(activityIcon);
          if (activityRoundIcon != null) preferredIcons.add(activityRoundIcon);
          if (activityLabel != null) preferredLabels.add(activityLabel);
        } else if (isLauncher) {
          final targetIcons = activityEnabled
              ? enabledLauncherIcons
              : disabledLauncherIcons;
          final targetLabels = activityEnabled
              ? enabledLauncherLabels
              : disabledLauncherLabels;
          if (activityIcon != null) targetIcons.add(activityIcon);
          if (activityRoundIcon != null) targetIcons.add(activityRoundIcon);
          if (activityLabel != null) targetLabels.add(activityLabel);
        }

        activityDepth = null;
        activityName = null;
        activityEnabled = true;
        activityIcon = null;
        activityRoundIcon = null;
        activityLabel = null;
        hasMainAction = false;
        hasLauncherCategory = false;
      }
      if (depth > 0) depth--;
    }

    pos += chunkSize;
  }

  return _ManifestParsedData(
    appIcon: appIcon,
    appRoundIcon: appRoundIcon,
    appLabel: appLabel,
    preferredIcons: preferredIcons,
    enabledLauncherIcons: enabledLauncherIcons,
    disabledLauncherIcons: disabledLauncherIcons,
    preferredLabels: preferredLabels,
    enabledLauncherLabels: enabledLauncherLabels,
    disabledLauncherLabels: disabledLauncherLabels,
  );
}

List<int> _parseManifestIconResIdsInternal(
  Uint8List bytes, {
  String? preferredActivity,
}) {
  final parsed = _parseManifestData(bytes, preferredActivity: preferredActivity);
  if (parsed == null) return [];

  final result = <int>[];
  final seen = <int>{};
  void add(int? id) {
    if (id != null && id != 0 && seen.add(id)) result.add(id);
  }

  for (final id in parsed.preferredIcons) {
    add(id);
  }
  for (final id in parsed.enabledLauncherIcons) {
    add(id);
  }
  add(parsed.appIcon);
  add(parsed.appRoundIcon);
  for (final id in parsed.disabledLauncherIcons) {
    add(id);
  }
  return result;
}

List<ManifestLabelCandidate> _parseManifestLabelCandidatesInternal(
  Uint8List bytes, {
  String? preferredActivity,
}) {
  final parsed = _parseManifestData(bytes, preferredActivity: preferredActivity);
  if (parsed == null) return [];

  final result = <ManifestLabelCandidate>[];
  final seenKeys = <String>{};
  void add(ManifestLabelCandidate? c) {
    if (c == null) return;
    final key = c.literal != null ? 's:${c.literal}' : 'r:${c.resId}';
    if (seenKeys.add(key)) result.add(c);
  }

  for (final c in parsed.preferredLabels) {
    add(c);
  }
  for (final c in parsed.enabledLauncherLabels) {
    add(c);
  }
  add(parsed.appLabel);
  for (final c in parsed.disabledLauncherLabels) {
    add(c);
  }
  return result;
}

BinaryXmlNode? _parseBinaryXmlInternal(Uint8List bytes) {
  final bd = ByteData.sublistView(bytes);
  if (bd.lengthInBytes < 8 ||
      bd.getUint16(0, Endian.little) != _xmlChunkType) {
    return null;
  }
  final rawFileSize = bd.getUint32(4, Endian.little);
  final fileSize = rawFileSize <= bd.lengthInBytes ? rawFileSize : bd.lengthInBytes;
  int pos = bd.getUint16(2, Endian.little);

  if (pos + 8 > fileSize ||
      bd.getUint16(pos, Endian.little) != _stringPoolType) {
    return null;
  }
  final pool = _StringPool.parse(bd, pos);
  pos += bd.getUint32(pos + 4, Endian.little);

  List<int>? resMap;
  final stack = <BinaryXmlNode>[];
  BinaryXmlNode? root;

  while (pos + 8 <= fileSize) {
    final chunkType = bd.getUint16(pos, Endian.little);
    final chunkSize = bd.getUint32(pos + 4, Endian.little);
    if (chunkSize < 8 || pos + chunkSize > fileSize) break;

    if (chunkType == _xmlResourceMapType) {
      final count = (chunkSize - 8) ~/ 4;
      resMap = [
        for (var i = 0; i < count; i++)
          bd.getUint32(pos + 8 + i * 4, Endian.little),
      ];
    } else if (chunkType == _xmlStartElement && pos + 36 <= fileSize) {
      final extOffset = pos + 16;
      final nameIdx = bd.getInt32(extOffset + 4, Endian.little);
      final elementName = pool.getString(nameIdx);
      final bounds = _readStartElementAttrBounds(bd, extOffset);

      final attrs = <BinaryXmlAttr>[];
      for (var i = 0; i < bounds.attrCount; i++) {
        final aOff = bounds.attrStart + i * bounds.attrSize;
        if (aOff + 20 > pos + chunkSize) break;
        final attrNsIdx = bd.getInt32(aOff, Endian.little);
        final attrNameIdx = bd.getInt32(aOff + 4, Endian.little);
        final rawValueIdx = bd.getInt32(aOff + 8, Endian.little);
        final dataType = bd.getUint8(aOff + 15);
        final data = bd.getUint32(aOff + 16, Endian.little);

        final ns = attrNsIdx >= 0 ? pool.getString(attrNsIdx) : '';
        final attrName = pool.getString(attrNameIdx);
        final resId = (resMap != null &&
                attrNameIdx >= 0 &&
                attrNameIdx < resMap.length)
            ? resMap[attrNameIdx]
            : null;
        String? strVal;
        if (dataType == _typeString) {
          strVal = pool.getString(data);
        } else if (rawValueIdx >= 0) {
          strVal = pool.getString(rawValueIdx);
        }

        attrs.add(BinaryXmlAttr(
          namespace: ns,
          name: attrName,
          resId: resId,
          dataType: dataType,
          data: data,
          stringValue: strVal,
        ));
      }

      final node = BinaryXmlNode(
        name: elementName,
        attrs: attrs,
        children: [],
      );
      if (stack.isNotEmpty) {
        stack.last.children.add(node);
      } else {
        root = node;
      }
      stack.add(node);
    } else if (chunkType == _xmlEndElement) {
      if (stack.isNotEmpty) {
        stack.removeLast();
      }
    }

    pos += chunkSize;
  }

  return root;
}

// ---------------------------------------------------------------------------
// Binary drawable XML parser
// ---------------------------------------------------------------------------

const Set<String> _supportedDrawableContainers = {
  'inset',
  'bitmap',
  'layer-list',
  'scale',
  'clip',
  'rotate',
  'selector',
  'level-list',
  'ripple',
  'transition',
  'animation-list',
};

List<int> _parseDrawableXmlRefIdsInternal(Uint8List bytes) {
  final bd = ByteData.sublistView(bytes);
  if (bd.lengthInBytes < 8 ||
      bd.getUint16(0, Endian.little) != _xmlChunkType) {
    return [];
  }
  final rawFileSize = bd.getUint32(4, Endian.little);
  final fileSize = rawFileSize <= bd.lengthInBytes ? rawFileSize : bd.lengthInBytes;
  int pos = bd.getUint16(2, Endian.little);

  if (pos + 8 > fileSize ||
      bd.getUint16(pos, Endian.little) != _stringPoolType) {
    return [];
  }
  final pool = _StringPool.parse(bd, pos);
  pos += bd.getUint32(pos + 4, Endian.little);

  List<int>? resMap;
  String? rootElement;
  int depth = 0;
  int? foregroundDepth;
  int? monochromeDepth;
  final foregroundRefs = <int>[];
  final monochromeRefs = <int>[];
  final containerRefs = <int>[];

  while (pos + 8 <= fileSize) {
    final chunkType = bd.getUint16(pos, Endian.little);
    final chunkSize = bd.getUint32(pos + 4, Endian.little);
    if (chunkSize < 8 || pos + chunkSize > fileSize) break;

    if (chunkType == _xmlResourceMapType) {
      final count = (chunkSize - 8) ~/ 4;
      resMap = [
        for (var i = 0; i < count; i++)
          bd.getUint32(pos + 8 + i * 4, Endian.little),
      ];
    } else if (chunkType == _xmlStartElement && pos + 36 <= fileSize) {
      depth++;
      final extOffset = pos + 16;
      final nameIdx = bd.getInt32(extOffset + 4, Endian.little);
      final elementName = pool.getString(nameIdx);
      rootElement ??= elementName;

      if (rootElement == 'vector' || rootElement == 'animated-vector') {
        return [];
      }

      if (rootElement == 'adaptive-icon') {
        if (elementName == 'foreground' && foregroundDepth == null) {
          foregroundDepth = depth;
        } else if (elementName == 'monochrome' && monochromeDepth == null) {
          monochromeDepth = depth;
        }
      }

      final collectForAdaptive = rootElement == 'adaptive-icon' &&
          (foregroundDepth != null || monochromeDepth != null);
      final collectForContainer =
          _supportedDrawableContainers.contains(rootElement);

      if (collectForAdaptive || collectForContainer) {
        final bounds = _readStartElementAttrBounds(bd, extOffset);
        for (var i = 0; i < bounds.attrCount; i++) {
          final aOff = bounds.attrStart + i * bounds.attrSize;
          if (aOff + 20 > pos + chunkSize) break;
          final attrNsIdx = bd.getInt32(aOff, Endian.little);
          final attrNameIdx = bd.getInt32(aOff + 4, Endian.little);
          final isDrawable = _matchesAttr(
            pool,
            resMap,
            attrNsIdx,
            attrNameIdx,
            'drawable',
            _attrResIdDrawable,
          );
          final isSrc = _matchesAttr(
            pool,
            resMap,
            attrNsIdx,
            attrNameIdx,
            'src',
            _attrResIdSrc,
          );
          if (!isDrawable && !isSrc) continue;

          final dataType = bd.getUint8(aOff + 15);
          final data = bd.getUint32(aOff + 16, Endian.little);
          if (!_isRefType(dataType) || data == 0) continue;

          if (foregroundDepth != null) {
            foregroundRefs.add(data);
          } else if (monochromeDepth != null) {
            monochromeRefs.add(data);
          } else {
            containerRefs.add(data);
          }
        }
      }
    } else if (chunkType == _xmlEndElement) {
      if (foregroundDepth != null && depth == foregroundDepth) {
        foregroundDepth = null;
      }
      if (monochromeDepth != null && depth == monochromeDepth) {
        monochromeDepth = null;
      }
      if (depth > 0) depth--;
    }

    pos += chunkSize;
  }

  final out = <int>[];
  final seen = <int>{};
  final ordered = rootElement == 'adaptive-icon'
      ? [...foregroundRefs, ...monochromeRefs]
      : containerRefs;
  for (final id in ordered) {
    if (seen.add(id)) out.add(id);
  }
  return out;
}

// ---------------------------------------------------------------------------
// resources.arsc parser: resolve resource ID to file path(s)
// ---------------------------------------------------------------------------

const int _tableChunkType = 0x0002;
const int _packageChunkType = 0x0200;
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
  final rawFileSize = bd.getUint32(4, Endian.little);
  final fileSize = rawFileSize <= bd.lengthInBytes ? rawFileSize : bd.lengthInBytes;

  if (fileHeaderSize + 8 > fileSize) return;
  final globalPool = _StringPool.parse(bd, fileHeaderSize);
  final globalPoolSize = bd.getUint32(fileHeaderSize + 4, Endian.little);
  if (globalPoolSize < 8) return;

  final targetPkgId = (resId >> 24) & 0xFF;
  final targetTypeId = (resId >> 16) & 0xFF; // 1-based
  final targetEntryIdx = resId & 0xFFFF;

  int pos = fileHeaderSize + globalPoolSize;
  while (pos + 8 <= fileSize) {
    final chunkType = bd.getUint16(pos, Endian.little);
    final chunkSize = bd.getUint32(pos + 4, Endian.little);
    if (chunkSize < 8 || pos + chunkSize > fileSize) break;

    if (chunkType == _packageChunkType && pos + 288 <= fileSize) {
      final pkgId = bd.getUint32(pos + 8, Endian.little);
      if (pkgId == targetPkgId) {
        final pkgHeaderSize = bd.getUint16(pos + 2, Endian.little);
        final typeIdOffset = pkgHeaderSize >= 288
            ? bd.getUint32(pos + 284, Endian.little)
            : 0;
        final adjustedTargetTypeId = targetTypeId - typeIdOffset;

        int typePos = pos + pkgHeaderSize;
        final pkgEnd = pos + chunkSize;
        while (typePos + 8 <= pkgEnd) {
          final tType = bd.getUint16(typePos, Endian.little);
          final tSize = bd.getUint32(typePos + 4, Endian.little);
          if (tSize < 8 || typePos + tSize > pkgEnd) break;

          if (tType == _typeChunkType && typePos + 24 <= pkgEnd) {
            final typeId = bd.getUint8(typePos + 8);
            if (typeId == adjustedTargetTypeId) {
              _readEntryFromTypeChunk(
                bd,
                typePos,
                typePos + tSize,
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
  int chunkEnd,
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
  if (headerSize < 20 || chunkStart + headerSize > chunkEnd) return;
  final typeFlags = bd.getUint8(chunkStart + 9);
  final entryCount = bd.getUint32(chunkStart + 12, Endian.little);
  final entriesStart = bd.getUint32(chunkStart + 16, Endian.little);

  final offsetTableStart = chunkStart + headerSize;
  int? entryOffset;

  if ((typeFlags & _typeFlagSparse) != 0) {
    if (offsetTableStart + entryCount * 4 > chunkEnd) return;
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
    if (offsetTableStart + (targetEntryIdx + 1) * 2 > chunkEnd) return;
    final raw = bd.getUint16(
      offsetTableStart + targetEntryIdx * 2,
      Endian.little,
    );
    if (raw == _noEntry16) return;
    entryOffset = raw * 4;
  } else {
    if (targetEntryIdx >= entryCount) return;
    if (offsetTableStart + (targetEntryIdx + 1) * 4 > chunkEnd) return;
    final raw = bd.getUint32(
      offsetTableStart + targetEntryIdx * 4,
      Endian.little,
    );
    if (raw == _noEntry) return;
    entryOffset = raw;
  }

  final entryStart = chunkStart + entriesStart + entryOffset;
  if (entryStart + 8 > chunkEnd) return;
  final entryFlags = bd.getUint16(entryStart + 2, Endian.little);

  final int dataType;
  final int data;
  if ((entryFlags & _flagCompact) != 0) {
    dataType = (entryFlags >> 8) & 0xFF;
    data = bd.getUint32(entryStart + 4, Endian.little);
  } else {
    if ((entryFlags & _flagComplex) != 0) return;
    final entrySize = bd.getUint16(entryStart, Endian.little);
    final valueOffset = entryStart + entrySize;
    if (valueOffset + 8 > chunkEnd) return;
    dataType = bd.getUint8(valueOffset + 3);
    data = bd.getUint32(valueOffset + 4, Endian.little);
  }

  onEntry(globalPool, bd, chunkStart, dataType, data);
}

int _readDensityFromChunk(ByteData bd, int chunkStart) {
  final configOffset = chunkStart + 20;
  if (configOffset + 4 > bd.lengthInBytes) return 0;
  final configSize = bd.getUint32(configOffset, Endian.little);
  if (configSize < 16 || configOffset + 16 > bd.lengthInBytes) return 0;
  return bd.getUint16(configOffset + 14, Endian.little);
}

int _densityScore(int density) {
  if (density == 0) return 160;
  if (density == 0xFFFF) return 480; // nodpi
  if (density == 0xFFFE) return 160; // anydpi
  return density;
}

bool _isRasterPath(String path) =>
    !path.endsWith('.xml') && !path.endsWith('.9.png');

void _collectDrawableCandidates(
  List<Uint8List> arscTables,
  int resId,
  Set<int> visited,
  List<_IconCandidate> rasterCandidates,
  List<String> xmlCandidates,
) {
  if (!visited.add(resId)) return;

  for (final arscBytes in arscTables) {
    _walkMatchingEntries(arscBytes, resId, (globalPool, bd, chunkStart, dataType, data) {
      final density = _readDensityFromChunk(bd, chunkStart);

      if (dataType == _typeString) {
        final path = globalPool.getString(data);
        if (path.isEmpty) return;
        if (path.endsWith('.xml')) {
          xmlCandidates.add(path);
        } else if (_isRasterPath(path)) {
          rasterCandidates.add(_IconCandidate(path, density));
        }
      } else if (_isRefType(dataType) && data != 0) {
        _collectDrawableCandidates(
          arscTables,
          data,
          visited,
          rasterCandidates,
          xmlCandidates,
        );
      }
    });
  }
}

/// Resolves [resId] against [arscBytes], returning raster candidate file paths
/// ordered by density (highest first). Never returns `.xml` or `.9.png` paths.
List<String> _resolveResId(Uint8List arscBytes, int resId) {
  return resolveDrawableCandidates(arscTables: [arscBytes], resId: resId)
      .rasterPaths;
}

/// Resolves a string [resId] across [arscTables] with locale priority:
/// default (0), generic English (1), regional English (2), other (3).
String? _resolveStringResId(
  List<Uint8List> arscTables,
  int resId, [
  Set<int>? visited,
]) {
  final seen = visited ?? <int>{};
  if (!seen.add(resId)) return null; // cycle guard

  String? bestValue;
  var bestPriority = 4;

  for (final arscBytes in arscTables) {
    _walkMatchingEntries(arscBytes, resId, (globalPool, bd, chunkStart, dataType, data) {
      final configOffset = chunkStart + 20;
      if (configOffset + 4 > bd.lengthInBytes) return;
      final configSize = bd.getUint32(configOffset, Endian.little);

      final int priority;
      if (configSize < 12 || configOffset + 12 > bd.lengthInBytes) {
        priority = 0;
      } else {
        final lang0 = bd.getUint8(configOffset + 8);
        final lang1 = bd.getUint8(configOffset + 9);
        final country0 = bd.getUint8(configOffset + 10);
        final country1 = bd.getUint8(configOffset + 11);

        if (lang0 == 0 && lang1 == 0 && country0 == 0 && country1 == 0) {
          priority = 0; // default
        } else if (lang0 == 0x65 && lang1 == 0x6E && country0 == 0 && country1 == 0) {
          priority = 1; // generic English ("en")
        } else if (lang0 == 0x65 && lang1 == 0x6E) {
          priority = 2; // regional English ("en-XX")
        } else {
          priority = 3; // any other locale
        }
      }

      if (priority >= bestPriority) return;

      String? value;
      if (dataType == _typeString) {
        value = globalPool.getString(data).trim();
      } else if (_isRefType(dataType) && data != 0) {
        value = _resolveStringResId(arscTables, data, seen);
      }

      if (value != null && value.isNotEmpty) {
        bestValue = value;
        bestPriority = priority;
      }
    });
  }

  return bestValue;
}

int? _decodeColorValue(int dataType, int data) {
  switch (dataType) {
    case _typeIntColorArgb8:
      return data & 0xFFFFFFFF;
    case _typeIntColorRgb8:
      return 0xFF000000 | (data & 0x00FFFFFF);
    case _typeIntColorArgb4:
      final a = ((data >> 12) & 0xF) * 0x11;
      final r = ((data >> 8) & 0xF) * 0x11;
      final g = ((data >> 4) & 0xF) * 0x11;
      final b = (data & 0xF) * 0x11;
      return (a << 24) | (r << 16) | (g << 8) | b;
    case _typeIntColorRgb4:
      final r = ((data >> 8) & 0xF) * 0x11;
      final g = ((data >> 4) & 0xF) * 0x11;
      final b = (data & 0xF) * 0x11;
      return 0xFF000000 | (r << 16) | (g << 8) | b;
    default:
      return null;
  }
}

int? _resolveColorResId(
  List<Uint8List> arscTables,
  int resId,
  Set<int> visited,
) {
  if (!visited.add(resId)) return null;

  int? found;
  for (final arscBytes in arscTables) {
    _walkMatchingEntries(arscBytes, resId, (globalPool, bd, chunkStart, dataType, data) {
      if (found != null) return;
      final direct = _decodeColorValue(dataType, data);
      if (direct != null) {
        found = direct;
      } else if (_isRefType(dataType) && data != 0) {
        found = _resolveColorResId(arscTables, data, visited);
      }
    });
    if (found != null) return found;
  }
  return null;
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
    if (start + 28 > bd.lengthInBytes) return _StringPool(const []);
    final headerSize = bd.getUint16(start + 2, Endian.little);
    final stringCount = bd.getUint32(start + 8, Endian.little);
    final flags = bd.getUint32(start + 16, Endian.little);
    final stringsStart = bd.getUint32(start + 20, Endian.little);
    final isUtf8 = (flags & 0x0100) != 0;

    final strings = <String>[];
    final offsetsBase = start + headerSize;

    for (var i = 0; i < stringCount; i++) {
      if (offsetsBase + (i + 1) * 4 > bd.lengthInBytes) break;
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
    int len = bd.getUint16(offset, Endian.little);
    if (len == 0) return '';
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
