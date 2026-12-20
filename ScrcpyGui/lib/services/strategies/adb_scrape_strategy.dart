/// ADB Scrape Strategy
///
/// Fetches icons and labels for Android packages directly from device APKs
/// via ADB, following Android launcher resolution order:
///   1. Active `MAIN`+`LAUNCHER` activity/alias before `<application>`
///   2. `AndroidManifest.xml` + `resources.arsc` (including `<adaptive-icon>`
///      and `<vector>` PNG rasterization) before filename heuristic fallback
///   3. Cross-split `resources.arsc` resolution for icons and labels
library;

import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:archive/archive_io.dart';
import '../app_icon_cache.dart';
import '../icon_fetch_strategy.dart';
import '../log_service.dart';
import '../adb_service.dart';
import 'arsc_parser.dart';
import 'vector_drawable_renderer.dart';

class AdbScrapeStrategy implements IconFetchStrategy {
  const AdbScrapeStrategy();

  @override
  Future<void> fetchAll({
    required String deviceId,
    required List<String> packages,
    required Map<String, String> labels,
    required int batchSize,
    required bool forceUpdate,
    required bool Function() isCancelled,
    required void Function(String pkg, String label) onLabelDiscovered,
    required void Function(Map<String, File?> partial) onBatchDone,
    void Function(Map<String, String> categories)? onCategoriesLoaded,
    void Function(int current, int total, String status)? onProgress,
  }) async {
    // Build pending sets, skipping already-cached icons/labels when not forcing.
    final pendingIcon = <String>{};
    final pendingLabel = <String>{};
    final failureReasons = <String, String>{};

    LogService.info(
      'AdbScrapeStrategy',
      'Starting fetch for device=${LogService.sanitizeDevice(deviceId)} '
          'packages=${packages.length} forceUpdate=$forceUpdate',
    );
    for (final pkg in packages) {
      if (forceUpdate) {
        pendingIcon.add(pkg);
        pendingLabel.add(pkg);
      } else {
        final cached = await AppIconCache.getCachedIconIfExists(pkg);
        if (cached == null) pendingIcon.add(pkg);
        final knownLabel = labels[pkg];
        if (knownLabel == null || knownLabel.isEmpty || knownLabel == pkg) {
          pendingLabel.add(pkg);
        }
      }
    }

    final total = packages.length;
    var current = 0;

    // Process packages in concurrent chunks of batchSize.
    for (var i = 0; i < packages.length; i += batchSize) {
      if (isCancelled()) return;

      final chunk = packages.sublist(i, (i + batchSize).clamp(0, packages.length));

      final futures = chunk.map((pkg) async {
        final File? result;
        if (!pendingIcon.contains(pkg) && !pendingLabel.contains(pkg)) {
          result = await AppIconCache.getCachedIconIfExists(pkg);
          current++;
          onProgress?.call(current, total, 'Skipped $pkg');
        } else {
          result = await _processAdb(
            pkg: pkg,
            deviceId: deviceId,
            pendingIcon: pendingIcon,
            pendingLabel: pendingLabel,
            failureReasons: failureReasons,
            onLabelDiscovered: onLabelDiscovered,
          );
          current++;
          onProgress?.call(current, total, 'Fetched $pkg');
        }
        return MapEntry(pkg, result);
      });

      final results = await Future.wait(futures);
      final partial = Map.fromEntries(results);
      onBatchDone(partial);
    }

    // Sentinels for anything still missing.
    final sentinels = <String, File?>{};
    for (final pkg in packages) {
      if (pendingIcon.contains(pkg)) sentinels[pkg] = File('');
    }
    if (sentinels.isNotEmpty) onBatchDone(sentinels);

    final stillMissing = <String>[];
    for (final pkg in packages) {
      final missIcon = pendingIcon.contains(pkg);
      final missLabel = pendingLabel.contains(pkg);
      if (missIcon || missLabel) {
        final what = [
          if (missIcon) 'icon',
          if (missLabel) 'label',
        ].join('&');
        final reason = failureReasons[pkg] ?? 'unresolved';
        stillMissing.add('$pkg ($what: $reason)');
      }
    }
    if (stillMissing.isNotEmpty) {
      LogService.warning(
        'AdbScrapeStrategy',
        'Still missing (${stillMissing.length}): ${stillMissing.join(', ')}',
      );
    }

    LogService.info(
      'AdbScrapeStrategy',
      'Fetch complete for device=${LogService.sanitizeDevice(deviceId)}: '
          '${packages.length - pendingIcon.length}/${packages.length} icons resolved',
    );
    onProgress?.call(total, total, 'Done');
  }

  // Density suffix priority order (highest first)
  static const _densityOrder = [
    'xxxhdpi', 'xxhdpi', 'xhdpi', 'hdpi', 'mdpi', 'ldpi',
  ];

  static bool _isAbiSplit(String apkPath) {
    final lower = apkPath.toLowerCase();
    return lower.contains('split_config.arm64_v8a') ||
        lower.contains('split_config.armeabi_v7a') ||
        lower.contains('split_config.x86_64') ||
        lower.contains('split_config.x86');
  }

  static bool _isDensitySplit(String apkPath) {
    return _densityOrder.any((d) => apkPath.contains('split_config.$d'));
  }

  static int _apkDensityScore(String path) {
    for (var i = 0; i < _densityOrder.length; i++) {
      if (path.contains('split_config.${_densityOrder[i]}')) return i;
    }
    return _densityOrder.length;
  }

  /// Queries Android's PackageManager for the currently active `MAIN`+`LAUNCHER`
  /// component of [pkg] (e.g. `com.example/.MainActivity`).
  Future<String?> _resolveLauncherActivity(String deviceId, String pkg) async {
    try {
      final result = await AdbService.runAdbProcess([
        '-s',
        deviceId,
        'shell',
        'cmd',
        'package',
        'resolve-activity',
        '--brief',
        '-a',
        'android.intent.action.MAIN',
        '-c',
        'android.intent.category.LAUNCHER',
        pkg,
      ]);
      if (result.exitCode != 0) return null;
      final lines = result.stdout
          .toString()
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      for (final line in lines.reversed) {
        if (line.contains('/') && !line.toLowerCase().contains('no activity')) {
          return line;
        }
      }
    } catch (e) {
      LogService.debug(
        'AdbScrapeStrategy',
        'resolve-activity failed for $pkg: $e',
      );
    }
    return null;
  }

  // Last-resort heuristic zip scan for launcher icon PNG/WebP by density.
  ArchiveFile? _findIconEntry(Archive archive) {
    final candidates = archive.files.where((f) {
      if (!f.isFile) return false;
      final name = f.name;
      if (!name.startsWith('res/mipmap') && !name.startsWith('res/drawable')) {
        return false;
      }
      final basename = name.substring(name.lastIndexOf('/') + 1);
      return basename.contains('ic_launcher') &&
          !basename.contains('_background') &&
          !basename.contains('_monochrome') &&
          !basename.endsWith('.9.png') &&
          (basename.endsWith('.png') || basename.endsWith('.webp'));
    }).toList();

    if (candidates.isEmpty) return null;

    int densityScore(ArchiveFile f) {
      final name = f.name;
      for (var i = 0; i < _densityOrder.length; i++) {
        if (name.contains('-${_densityOrder[i]}')) return i;
      }
      return _densityOrder.length;
    }

    int variantScore(ArchiveFile f) {
      final basename = f.name.substring(f.name.lastIndexOf('/') + 1);
      if (basename == 'ic_launcher.png' || basename == 'ic_launcher.webp') {
        return 0;
      }
      if (basename.endsWith('_round.png') || basename.endsWith('_round.webp')) {
        return 2;
      }
      if (basename.endsWith('_foreground.png') ||
          basename.endsWith('_foreground.webp')) {
        return 3;
      }
      return 1;
    }

    candidates.sort((a, b) {
      final d = densityScore(a).compareTo(densityScore(b));
      return d != 0 ? d : variantScore(a).compareTo(variantScore(b));
    });
    return candidates.first;
  }

  Future<File?> _processAdb({
    required String pkg,
    required String deviceId,
    required Set<String> pendingIcon,
    required Set<String> pendingLabel,
    required Map<String, String> failureReasons,
    required void Function(String pkg, String label) onLabelDiscovered,
  }) async {
    File? tempApk;
    try {
      final pmResult = await AdbService.runAdbProcess(
        ['-s', deviceId, 'shell', 'pm', 'path', pkg],
      );
      final pmOutput = pmResult.stdout.toString().trim();

      final allApkPaths = RegExp(r'package:(.+)')
          .allMatches(pmOutput)
          .map((m) => m.group(1)!.trim())
          .toList();

      if (allApkPaths.isEmpty) {
        failureReasons[pkg] = 'no pm path';
        return pendingIcon.contains(pkg)
            ? null
            : await AppIconCache.getCachedIconIfExists(pkg);
      }

      final basePath = allApkPaths.firstWhere(
        (p) => p.endsWith('base.apk'),
        orElse: () => allApkPaths.first,
      );

      final nonBaseSplits = allApkPaths
          .where((p) => p != basePath && !_isAbiSplit(p))
          .toList()
        ..sort((a, b) => _apkDensityScore(a).compareTo(_apkDensityScore(b)));

      File? iconFile = pendingIcon.contains(pkg)
          ? null
          : await AppIconCache.getCachedIconIfExists(pkg);

      final apkTempFile = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}${pkg}_icon_tmp.apk',
      );
      tempApk = apkTempFile;

      final preferredActivity = await _resolveLauncherActivity(deviceId, pkg);

      // Step 1: Pull base APK for AndroidManifest.xml + base resources.arsc.
      final pulledArchives = <String, Archive>{};
      final arscTables = <Uint8List>[];
      final assetBytesCache = <String, Uint8List>{};
      final unpulledSplits = List<String>.from(nonBaseSplits);

      Future<Archive?> pullArchive(String apkPath) async {
        final existing = pulledArchives[apkPath];
        if (existing != null) return existing;
        final pullResult = await AdbService.runAdbProcess(
          ['-s', deviceId, 'pull', apkPath, apkTempFile.path],
        );
        if (pullResult.exitCode != 0) {
          LogService.debug(
            'AdbScrapeStrategy',
            'adb pull failed for $pkg ($apkPath): ${pullResult.stderr}',
          );
          return null;
        }
        try {
          final arc = ZipDecoder().decodeBytes(await apkTempFile.readAsBytes());
          pulledArchives[apkPath] = arc;
          unpulledSplits.remove(apkPath);
          final arscEntry = _findEntry(arc, 'resources.arsc');
          if (arscEntry != null && arscEntry.size > 0) {
            arscTables.add(Uint8List.fromList(arscEntry.content as List<int>));
          }
          return arc;
        } catch (e) {
          LogService.debug(
            'AdbScrapeStrategy',
            'zip decode failed for $pkg ($apkPath): $e',
          );
          return null;
        }
      }

      final baseArchive = await pullArchive(basePath);
      if (baseArchive == null) {
        failureReasons[pkg] = 'pull/decode base.apk failed';
        return iconFile;
      }

      final manifestEntry = _findEntry(baseArchive, 'AndroidManifest.xml');
      final manifestBytes = (manifestEntry != null && manifestEntry.size > 0)
          ? Uint8List.fromList(manifestEntry.content as List<int>)
          : null;

      // Try label resolution from base.apk first.
      if (pendingLabel.contains(pkg) && manifestBytes != null) {
        final label = resolveAppLabel(
          manifestBytes: manifestBytes,
          arscTables: arscTables,
          preferredActivity: preferredActivity,
        );
        if (label != null && label.isNotEmpty) {
          pendingLabel.remove(pkg);
          onLabelDiscovered(pkg, label);
        }
      }

      // Helper to locate an asset path across pulled archives (density splits
      // first, then base), pulling remaining splits on demand if needed.
      Uint8List? findInPulledArchives(String path) {
        final cached = assetBytesCache[path];
        if (cached != null) return cached;

        for (final splitPath in nonBaseSplits) {
          final arc = pulledArchives[splitPath];
          if (arc == null) continue;
          final entry = _findEntry(arc, path);
          if (entry != null && entry.size > 0) {
            final bytes = Uint8List.fromList(entry.content as List<int>);
            assetBytesCache[path] = bytes;
            return bytes;
          }
        }
        final baseEntry = _findEntry(baseArchive, path);
        if (baseEntry != null && baseEntry.size > 0) {
          final bytes = Uint8List.fromList(baseEntry.content as List<int>);
          assetBytesCache[path] = bytes;
          return bytes;
        }
        return null;
      }

      Future<Uint8List?> loadAssetBytes(String path) async {
        final immediate = findInPulledArchives(path);
        if (immediate != null) return immediate;

        while (unpulledSplits.isNotEmpty) {
          final nextSplit = unpulledSplits.first;
          final arc = await pullArchive(nextSplit);
          if (arc != null) {
            final entry = _findEntry(arc, path);
            if (entry != null && entry.size > 0) {
              final bytes = Uint8List.fromList(entry.content as List<int>);
              assetBytesCache[path] = bytes;
              return bytes;
            }
          }
        }
        return null;
      }

      // Step 2: Icon resolution — Manifest + resources.arsc primary,
      // heuristic zip scan last.
      if (pendingIcon.contains(pkg)) {
        // Pull density splits up front when present so highest-density
        // resources and ARSC tables are available before resolving.
        final densitySplits = nonBaseSplits.where(_isDensitySplit).toList();
        for (final splitPath in densitySplits) {
          await pullArchive(splitPath);
        }

        Uint8List? resolvedIconBytes;

        if (manifestBytes != null && arscTables.isNotEmpty) {
          final iconResIds = parseManifestIconResIds(
            manifestBytes,
            preferredActivity: preferredActivity,
          );
          if (iconResIds.isEmpty) {
            failureReasons[pkg] = 'no icon in manifest';
          } else {
            resolvedIconBytes = await _resolveIconViaManifest(
              iconResIds: iconResIds,
              arscTables: arscTables,
              loadAssetBytes: loadAssetBytes,
            );
            if (resolvedIconBytes == null) {
              failureReasons[pkg] = 'manifest/arsc icon unresolved';
            }
          }
        } else {
          failureReasons[pkg] = 'missing manifest or resources.arsc';
        }

        // Last-resort fallback: heuristic zip scan across pulled archives,
        // pulling remaining non-ABI splits if needed.
        if (resolvedIconBytes == null) {
          final scanOrder = <Archive>[
            for (final s in nonBaseSplits)
              if (pulledArchives[s] != null) pulledArchives[s]!,
            baseArchive,
          ];
          for (final arc in scanOrder) {
            final entry = _findIconEntry(arc);
            if (entry != null) {
              final bytes = Uint8List.fromList(entry.content as List<int>);
              if (AppIconCache.isValidImageBytes(bytes)) {
                resolvedIconBytes = bytes;
                break;
              }
            }
          }
          if (resolvedIconBytes == null) {
            while (unpulledSplits.isNotEmpty) {
              final arc = await pullArchive(unpulledSplits.first);
              if (arc == null) continue;
              final entry = _findIconEntry(arc);
              if (entry != null) {
                final bytes = Uint8List.fromList(entry.content as List<int>);
                if (AppIconCache.isValidImageBytes(bytes)) {
                  resolvedIconBytes = bytes;
                  break;
                }
              }
            }
          }
        }

        if (resolvedIconBytes != null &&
            AppIconCache.isValidImageBytes(resolvedIconBytes)) {
          final cacheFile = await AppIconCache.cacheFile(pkg);
          await cacheFile.writeAsBytes(resolvedIconBytes);
          iconFile = cacheFile;
          pendingIcon.remove(pkg);
        }
      }

      // Step 3: Cross-split label fallback (preferring English splits, skipping
      // ABI splits).
      if (pendingLabel.contains(pkg) && manifestBytes != null) {
        // Re-check in case density splits pulled during icon resolution added
        // strings to arscTables.
        var label = resolveAppLabel(
          manifestBytes: manifestBytes,
          arscTables: arscTables,
          preferredActivity: preferredActivity,
        );
        if (label == null || label.isEmpty) {
          final remainingForLabels = List<String>.from(unpulledSplits)
            ..sort((a, b) {
              final aEn = a.contains('split_config.en') ? 0 : 1;
              final bEn = b.contains('split_config.en') ? 0 : 1;
              return aEn.compareTo(bEn);
            });
          for (final splitPath in remainingForLabels) {
            await pullArchive(splitPath);
            label = resolveAppLabel(
              manifestBytes: manifestBytes,
              arscTables: arscTables,
              preferredActivity: preferredActivity,
            );
            if (label != null && label.isNotEmpty) break;
          }
        }

        if (label != null && label.isNotEmpty) {
          pendingLabel.remove(pkg);
          onLabelDiscovered(pkg, label);
        } else {
          failureReasons[pkg] ??= 'label unresolved in manifest/arsc';
        }
      }

      return iconFile;
    } catch (e) {
      LogService.debug('AdbScrapeStrategy', 'Error processing $pkg: $e');
      failureReasons[pkg] = 'exception: $e';
      return pendingIcon.contains(pkg)
          ? null
          : await AppIconCache.getCachedIconIfExists(pkg);
    } finally {
      try {
        if (tempApk != null && await tempApk.exists()) await tempApk.delete();
      } catch (_) {}
    }
  }

  ArchiveFile? _findEntry(Archive archive, String path) {
    for (final f in archive.files) {
      if (f.isFile && f.name == path) return f;
    }
    return null;
  }

  /// Resolves an icon from [iconResIds] in priority order, preferring Android 8+
  /// `<adaptive-icon>` compositing over legacy raster drawables, and falling back
  /// to standalone `<vector>` or container XML indirections.
  Future<Uint8List?> _resolveIconViaManifest({
    required List<int> iconResIds,
    required List<Uint8List> arscTables,
    required Future<Uint8List?> Function(String path) loadAssetBytes,
  }) async {
    final visited = <int>{};
    for (final resId in iconResIds) {
      final bytes = await _resolveDrawableResIdToPng(
        resId: resId,
        arscTables: arscTables,
        loadAssetBytes: loadAssetBytes,
        visited: visited,
        depth: 0,
      );
      if (bytes != null) return bytes;
    }
    return null;
  }

  Future<Uint8List?> _resolveDrawableResIdToPng({
    required int resId,
    required List<Uint8List> arscTables,
    required Future<Uint8List?> Function(String path) loadAssetBytes,
    required Set<int> visited,
    required int depth,
  }) async {
    if (depth > 3 || !visited.add(resId)) return null;

    final candidates = resolveDrawableCandidates(
      arscTables: arscTables,
      resId: resId,
    );

    // 1. Prefer <adaptive-icon> XMLs (matches Android 8+ launcher behavior).
    final parsedXmls = <BinaryXmlNode>[];
    for (final xmlPath in candidates.xmlPaths) {
      final xmlBytes = await loadAssetBytes(xmlPath);
      if (xmlBytes == null) continue;
      final node = parseBinaryXml(xmlBytes);
      if (node == null) continue;
      parsedXmls.add(node);

      if (node.name == 'adaptive-icon') {
        try {
          final png = await renderAdaptiveIconToPng(
            adaptiveIconNode: node,
            arscTables: arscTables,
            loadAssetBytes: loadAssetBytes,
          );
          if (png != null && AppIconCache.isValidImageBytes(png)) {
            return png;
          }
        } catch (e) {
          LogService.debug(
            'AdbScrapeStrategy',
            'renderAdaptiveIconToPng failed for $xmlPath: $e',
          );
        }
      }
    }

    // 2. Next, highest-density valid raster asset.
    for (final rasterPath in candidates.rasterPaths) {
      final bytes = await loadAssetBytes(rasterPath);
      if (bytes != null && AppIconCache.isValidImageBytes(bytes)) {
        return bytes;
      }
    }

    // 3. Standalone <vector> XML.
    for (final node in parsedXmls) {
      if (node.name == 'vector') {
        try {
          final png = await renderVectorToPng(
            vectorNode: node,
            arscTables: arscTables,
          );
          if (png != null && AppIconCache.isValidImageBytes(png)) {
            return png;
          }
        } catch (e) {
          LogService.debug(
            'AdbScrapeStrategy',
            'renderVectorToPng failed: $e',
          );
        }
      }
    }

    // 4. Container XML indirections (<inset>, <bitmap>, <layer-list>, etc.).
    for (final xmlPath in candidates.xmlPaths) {
      final xmlBytes = await loadAssetBytes(xmlPath);
      if (xmlBytes == null) continue;
      for (final refId in parseDrawableXmlRefIds(xmlBytes)) {
        final nested = await _resolveDrawableResIdToPng(
          resId: refId,
          arscTables: arscTables,
          loadAssetBytes: loadAssetBytes,
          visited: visited,
          depth: depth + 1,
        );
        if (nested != null) return nested;
      }
    }

    return null;
  }
}
