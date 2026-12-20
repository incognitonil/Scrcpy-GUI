/// Pure Dart helpers for Virtual Display aspect-ratio parsing, scaling, and
/// App Drawer launch command assembly.
library;

import 'dart:math' as math;

import '../models/app_drawer_settings_model.dart';
import '../models/phone_info_model.dart';
import '../services/adb_service.dart';

typedef AspectRatioPair = ({double width, double height});

const List<String> kVirtualDisplayRatioPresets = [
  'Native',
  '16:9',
  '9:16',
  '4:3',
  '3:4',
  '2:3',
  '3:2',
  '1:1',
  '21:9',
];

const DisplaySize kFallbackDisplaySize = (width: 1080, height: 1920);

final RegExp _ratioPattern = RegExp(
  r'^\s*(\d+(?:\.\d+)?)\s*[:/]\s*(\d+(?:\.\d+)?)\s*$',
);

/// Parses a ratio string like `2:3`, `16:9`, `2.39:1`, or `4/3`.
/// Returns `null` for empty input, `'native'` (case-insensitive), or invalid
/// strings.
AspectRatioPair? parseAspectRatio(String input) {
  final trimmed = input.trim();
  if (trimmed.isEmpty || trimmed.toLowerCase() == 'native') return null;

  final match = _ratioPattern.firstMatch(trimmed);
  if (match == null) return null;

  final w = double.tryParse(match.group(1)!);
  final h = double.tryParse(match.group(2)!);
  if (w == null || h == null || !w.isFinite || !h.isFinite || w <= 0 || h <= 0) {
    return null;
  }
  return (width: w, height: h);
}

/// Returns `true` when [input] is empty, `'native'` (case-insensitive), or a
/// valid positive `W:H` / `W/H` ratio.
bool isValidAspectRatioInput(String input) {
  final trimmed = input.trim();
  return trimmed.isEmpty ||
      trimmed.toLowerCase() == 'native' ||
      parseAspectRatio(trimmed) != null;
}

int _gcd(int a, int b) {
  var x = a.abs();
  var y = b.abs();
  while (y != 0) {
    final t = y;
    y = x % y;
    x = t;
  }
  return x == 0 ? 1 : x;
}

/// Formats [size] as a simplified ratio (e.g. `9:20`) when both reduced terms
/// are at most 32, or falls back to `WxH` (e.g. `1080x2408`) otherwise.
String formatNativeRatio(DisplaySize size) {
  final g = _gcd(size.width, size.height);
  final rw = size.width ~/ g;
  final rh = size.height ~/ g;
  if (rw <= 32 && rh <= 32) return '$rw:$rh';
  return '${size.width}x${size.height}';
}

int _roundToEven(double value) => math.max(2, (value / 2).round() * 2);

/// Scales [ratio] to fit within [deviceSize] using orientation-matched bounds
/// so neither axis exceeds the device's native resolution, rounded to even
/// integers (`>= 2`).
DisplaySize scaleRatioToResolution(
  AspectRatioPair ratio,
  DisplaySize deviceSize,
) {
  final shortSide = math.min(deviceSize.width, deviceSize.height);
  final longSide = math.max(deviceSize.width, deviceSize.height);

  final int boxW;
  final int boxH;
  if (ratio.width > ratio.height) {
    boxW = longSide;
    boxH = shortSide;
  } else if (ratio.width < ratio.height) {
    boxW = shortSide;
    boxH = longSide;
  } else {
    boxW = shortSide;
    boxH = shortSide;
  }

  final scale = math.min(boxW / ratio.width, boxH / ratio.height);
  return (
    width: _roundToEven(ratio.width * scale),
    height: _roundToEven(ratio.height * scale),
  );
}

/// Resolves the target virtual display dimensions for [ratioInput] on
/// [deviceSize].
///
/// Empty / `'native'` (and invalid inputs) fall back to [deviceSize] (which
/// may be `null` when unknown, meaning bare `--new-display`). Valid custom
/// ratios use [deviceSize] or [kFallbackDisplaySize] when [deviceSize] is
/// `null`.
DisplaySize? resolveVirtualDisplaySize({
  required String ratioInput,
  DisplaySize? deviceSize,
}) {
  final trimmed = ratioInput.trim();
  if (trimmed.isEmpty || trimmed.toLowerCase() == 'native') {
    return deviceSize;
  }
  final parsed = parseAspectRatio(trimmed);
  if (parsed == null) return deviceSize;
  return scaleRatioToResolution(parsed, deviceSize ?? kFallbackDisplaySize);
}

/// Quote-aware token splitter that preserves the original quoting of each
/// token so kept tokens can be rejoined verbatim.
List<String> _splitPreservingQuotes(String command) {
  final tokens = <String>[];
  final buf = StringBuffer();
  String? quote;
  var inToken = false;

  for (var i = 0; i < command.length; i++) {
    final ch = command[i];
    if (quote != null) {
      buf.write(ch);
      if (ch == '\\' && i + 1 < command.length && quote == '"') {
        buf.write(command[++i]);
      } else if (ch == quote) {
        quote = null;
      }
    } else if (ch == '"' || ch == "'") {
      quote = ch;
      buf.write(ch);
      inToken = true;
    } else if (ch.trim().isEmpty) {
      if (inToken) {
        tokens.add(buf.toString());
        buf.clear();
        inToken = false;
      }
    } else {
      buf.write(ch);
      inToken = true;
    }
  }
  if (inToken) tokens.add(buf.toString());
  return tokens;
}

const Set<String> _extraVdFlags = {
  '--no-vd-system-decorations',
  '--no-vd-destroy-content',
  '--flex-display',
};

/// Strips `--new-display` (including `--new-display=...` and
/// `--new-display <value>`) from [command]. When [stripAllVdFlags] is `true`,
/// also strips `--no-vd-system-decorations`, `--no-vd-destroy-content`, and
/// `--flex-display`. Preserves original quoting of kept tokens.
String stripVirtualDisplayFlags(
  String command, {
  required bool stripAllVdFlags,
}) {
  final tokens = _splitPreservingQuotes(command);
  final kept = <String>[];

  for (var i = 0; i < tokens.length; i++) {
    final token = tokens[i];
    if (token == '--new-display') {
      // Consume a following non-flag value if present.
      if (i + 1 < tokens.length && !tokens[i + 1].startsWith('-')) {
        i++;
      }
      continue;
    }
    if (token.startsWith('--new-display=')) {
      continue;
    }
    if (stripAllVdFlags && _extraVdFlags.contains(token)) {
      continue;
    }
    kept.add(token);
  }

  return kept.join(' ');
}

/// Builds the default scrcpy window title for an app launched from the App
/// Drawer: `<appName> - <deviceName>` when a friendly device name is known,
/// or `<appName>` otherwise.
String buildAppWindowTitle({
  required String appName,
  String? deviceName,
}) {
  final app = appName.trim();
  final device = deviceName?.trim() ?? '';
  if (device.isEmpty) return app;
  if (app.isEmpty) return device;
  return '$app - $device';
}

/// Assembles the full scrcpy launch command for [packageName] in the App
/// Drawer, applying Virtual Display settings and target resolution.
String buildAppLaunchCommand({
  required String template,
  required String packageName,
  required bool useVirtualDisplay,
  required String virtualDisplayRatio,
  DisplaySize? deviceDisplaySize,
  String? serial,
  String? windowTitle,
  bool quoteWindowTitle = false,
}) {
  var base = template.trim();
  if (base.isEmpty) base = AppDrawerSettings.defaultCommand;
  base = AdbService.normalizeScrcpyExecutable(base);

  final stripped = stripVirtualDisplayFlags(
    base,
    stripAllVdFlags: !useVirtualDisplay,
  );

  final buffer = StringBuffer(stripped);

  if (useVirtualDisplay) {
    final resolved = resolveVirtualDisplaySize(
      ratioInput: virtualDisplayRatio,
      deviceSize: deviceDisplaySize,
    );
    if (resolved != null) {
      buffer.write(' --new-display=${resolved.width}x${resolved.height}');
    } else {
      buffer.write(' --new-display');
    }
    if (!stripped.contains('--no-vd-system-decorations')) {
      buffer.write(' --no-vd-system-decorations');
    }
  }

  if (serial != null &&
      !stripped.contains('--serial') &&
      !AdbService.hasDeviceSelector(stripped)) {
    buffer.write(' --serial=$serial');
  }

  buffer.write(' --start-app=$packageName');

  if (!stripped.contains('--window-title')) {
    final title = windowTitle ?? packageName;
    final escaped = title.replaceAll('"', '\\"');
    if (quoteWindowTitle || title.contains(' ') || title.contains('"')) {
      buffer.write(' --window-title="$escaped"');
    } else {
      buffer.write(' --window-title=$escaped');
    }
  }

  return buffer.toString();
}
