import 'package:flutter_test/flutter_test.dart';
import 'package:scrcpy_gui_prod/utils/virtual_display_ratio.dart';

void main() {
  group('buildAppWindowTitle', () {
    test('joins friendly app name and device name with a dash', () {
      expect(
        buildAppWindowTitle(appName: 'Spotify', deviceName: 'Pixel 8'),
        'Spotify - Pixel 8',
      );
    });

    test('falls back to app name when device name is null or blank', () {
      expect(buildAppWindowTitle(appName: 'Spotify'), 'Spotify');
      expect(
        buildAppWindowTitle(appName: 'Spotify', deviceName: '   '),
        'Spotify',
      );
    });

    test('trims surrounding whitespace from both names', () {
      expect(
        buildAppWindowTitle(appName: '  Spotify  ', deviceName: '  Pixel 8  '),
        'Spotify - Pixel 8',
      );
    });
  });

  group('buildAppLaunchCommand window title', () {
    test('quotes window title when it contains spaces', () {
      final cmd = buildAppLaunchCommand(
        template: 'scrcpy',
        packageName: 'com.spotify.music',
        useVirtualDisplay: false,
        virtualDisplayRatio: 'Native',
        windowTitle: 'Spotify - Pixel 8',
      );

      expect(cmd, endsWith('--window-title="Spotify - Pixel 8"'));
    });

    test('respects quoteWindowTitle for single-word titles', () {
      final unquoted = buildAppLaunchCommand(
        template: 'scrcpy',
        packageName: 'com.spotify.music',
        useVirtualDisplay: false,
        virtualDisplayRatio: 'Native',
        windowTitle: 'Spotify',
        quoteWindowTitle: false,
      );
      final quoted = buildAppLaunchCommand(
        template: 'scrcpy',
        packageName: 'com.spotify.music',
        useVirtualDisplay: false,
        virtualDisplayRatio: 'Native',
        windowTitle: 'Spotify',
        quoteWindowTitle: true,
      );

      expect(unquoted, endsWith('--window-title=Spotify'));
      expect(quoted, endsWith('--window-title="Spotify"'));
    });

    test('escapes embedded double quotes in windowTitle', () {
      final cmd = buildAppLaunchCommand(
        template: 'scrcpy',
        packageName: 'com.example.app',
        useVirtualDisplay: false,
        virtualDisplayRatio: 'Native',
        windowTitle: 'App "X" - Pixel 8',
      );

      expect(cmd, endsWith(r'--window-title="App \"X\" - Pixel 8"'));
    });

    test('does not append --window-title when template already sets it', () {
      final cmd = buildAppLaunchCommand(
        template: 'scrcpy --window-title=Custom',
        packageName: 'com.spotify.music',
        useVirtualDisplay: false,
        virtualDisplayRatio: 'Native',
        windowTitle: 'Spotify - Pixel 8',
      );

      expect(cmd, 'scrcpy --window-title=Custom --start-app=com.spotify.music');
    });
  });
}
