/// Pure disk cache operations for app icons and labels.
/// No network, no ADB. Safe to call from anywhere.
library;

import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'app_directories.dart';
import 'settings_service.dart';

class AppIconCache {
  /// Folder created inside the configured location to hold the cache.
  ///
  /// Never skipped, even when the user picked the location themselves:
  /// [clearCache] empties this directory recursively, so it has to be one this
  /// app created. Pointing the setting at Documents must clear
  /// `Documents/app_icons`, never Documents itself.
  static const String _cacheFolderName = 'app_icons';

  /// The cache directory held inside [location].
  static String cachePathIn(String location) =>
      p.join(location, _cacheFolderName);

  /// Returns the icon cache directory, creating it if necessary.
  ///
  /// The configured location wins; the platform cache directory is the fallback
  /// for settings written before it was configurable, and for the window before
  /// settings finish loading.
  ///
  /// ponytail: read live on every call, so changing the location mid-fetch
  /// splits that run across both folders. Icons are regenerable, so the cost
  /// is a few refetches; take a snapshot per run if that ever stops being true.
  static Future<Directory> cacheDir() async {
    final configured = SettingsService.currentSettings?.appIconsDirectory;
    final location = configured == null || configured.isEmpty
        ? (await AppDirectories.resolve()).cache
        : configured;
    final dir = Directory(cachePathIn(location));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// Copies the cached icons and labels from the cache under [fromLocation] to
  /// the one under [toLocation].
  ///
  /// Best effort by design: a file that fails to copy is skipped, and the
  /// originals are left where they are. Nothing here is irreplaceable, a lost
  /// icon is refetched, so a partial copy is not worth guarding with a
  /// rollback.
  static Future<void> copyCache(
    String fromLocation,
    String toLocation,
  ) async {
    // p.equals, not ==: on Windows the same folder has several spellings, and
    // copying a file onto itself fails for every entry.
    if (p.equals(fromLocation, toLocation)) return;

    final source = Directory(cachePathIn(fromLocation));
    if (!await source.exists()) return;

    final targetPath = cachePathIn(toLocation);
    final target = Directory(targetPath);
    if (!await target.exists()) await target.create(recursive: true);

    await for (final entity in source.list()) {
      if (entity is! File) continue;
      try {
        await entity.copy(p.join(targetPath, p.basename(entity.path)));
      } catch (_) {
        // Skip this one; the rest of the cache still moves.
      }
    }
  }

  /// Returns the cache file path for [packageName].
  static Future<File> cacheFile(String packageName) async {
    final dir = await cacheDir();
    return File(p.join(dir.path, '$packageName.png'));
  }

  /// Returns true when [bytes] begins with a Flutter-decodable raster image
  /// signature (PNG, WebP, JPEG, GIF, or BMP).
  ///
  /// Used to reject non-raster payloads (such as Android binary XML `03 00 08 00`
  /// adaptive-icon descriptors) that may have been written to `.png` files.
  static bool isValidImageBytes(List<int> bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A) {
      return true; // PNG
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return true; // WebP (RIFF....WEBP)
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return true; // JPEG
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38) {
      return true; // GIF (GIF8)
    }
    if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
      return true; // BMP (BM)
    }
    return false;
  }

  /// Returns the cached [File] for [packageName] if it exists on disk and
  /// begins with a valid raster image header.
  /// Returns null if not cached or corrupt. Does NOT fetch anything.
  static Future<File?> getCachedIconIfExists(String packageName) async {
    final file = await cacheFile(packageName);
    if (!await file.exists()) return null;
    try {
      final raf = await file.open();
      final List<int> header;
      try {
        header = await raf.read(12);
      } finally {
        await raf.close();
      }
      return isValidImageBytes(header) ? file : null;
    } catch (_) {
      return null;
    }
  }

  static Future<File> _labelCacheFile() async {
    final dir = await cacheDir();
    return File(p.join(dir.path, '_labels.json'));
  }

  /// Loads the persisted label map from disk. Returns {} if none exists.
  static Future<Map<String, String>> loadCachedLabels() async {
    try {
      final file = await _labelCacheFile();
      if (!await file.exists()) return {};
      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      return json.map((k, v) => MapEntry(k, v as String));
    } catch (_) {
      return {};
    }
  }

  /// Merges [newLabels] into the persisted label map and writes to disk.
  static Future<void> saveLabels(Map<String, String> newLabels) async {
    try {
      final file = await _labelCacheFile();
      final existing = await loadCachedLabels();
      existing.addAll(newLabels);
      await file.writeAsString(jsonEncode(existing));
    } catch (_) {}
  }

  /// Deletes the cache contents (icons + labels) but keeps the folder.
  ///
  /// Safe against a user-chosen location only because [cacheDir] always nests
  /// [_cacheFolderName] inside it; this recurses.
  static Future<void> clearCache() async {
    final dir = await cacheDir();
    if (!await dir.exists()) return;
    for (final entity in dir.listSync()) {
      await entity.delete(recursive: true);
    }
  }
}
