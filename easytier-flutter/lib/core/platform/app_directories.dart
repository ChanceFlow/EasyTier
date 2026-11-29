import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Installed Android application summary for the Split Tunneling picker.
class InstalledAppInfo {
  const InstalledAppInfo({
    required this.packageName,
    required this.label,
    required this.isSystem,
  });

  final String packageName;
  final String label;
  final bool isSystem;

  static InstalledAppInfo? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final pkg = raw['packageName'];
    final label = raw['label'];
    if (pkg is! String || pkg.isEmpty) return null;
    return InstalledAppInfo(
      packageName: pkg,
      label: label is String && label.isNotEmpty ? label : pkg,
      isSystem: raw['isSystem'] == true,
    );
  }
}

/// File contents returned by the native SAF picker (`pickConfigFile`).
class PickedConfigFile {
  const PickedConfigFile({required this.name, required this.content});

  final String name;
  final String content;
}

/// Host facts, file pickers, and OS background-keepalive helpers that `dart:io`
/// cannot reach directly inside a mobile sandbox.
abstract final class AppDirectories {
  static const MethodChannel _channel = MethodChannel(
    'com.kkrainbow.easytier/app',
  );

  /// Directory for persisted network configurations, or `null` when the host
  /// does not expose one (desktop, web, unsupported platform).
  static Future<String?> configDirectory() async {
    if (kIsWeb) return null;
    if (!Platform.isAndroid && !Platform.isIOS) return null;
    for (var attempt = 0; attempt < 5; attempt++) {
      final directory = await _filesDir();
      if (directory != null) {
        return '$directory${Platform.pathSeparator}easytier';
      }
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    return null;
  }

  static Future<String?> _filesDir() async {
    try {
      final filesDir = await _channel.invokeMethod<String>('filesDir');
      if (filesDir == null || filesDir.trim().isEmpty) return null;
      return filesDir.trim();
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// App-private cache directory, used only for diagnostics.
  static Future<String?> cacheDirectory() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('cacheDir');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Installed app `versionName+versionCode` reported by Android PackageManager.
  static Future<String?> appVersion() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('appVersion');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Whether Android exempts this app from battery optimization (Doze).
  /// Returns `null` on non-Android platforms or when no host channel exists.
  static Future<bool?> isIgnoringBatteryOptimizations() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<bool>(
        'isIgnoringBatteryOptimizations',
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Opens the Android dialog/settings to exempt this VPN from Doze/OEM kills.
  static Future<bool> requestIgnoreBatteryOptimizations() async {
    if (kIsWeb || !Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>(
            'requestIgnoreBatteryOptimizations',
          ) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Opens the OS App Info screen (for OEM Autostart / Background restrictions).
  static Future<void> openAppSettings() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('openAppSettings');
    } on MissingPluginException {
      // Headless / test environment without Android channel.
    } on PlatformException {
      // Same.
    }
  }

  /// Syncs the "auto-start on device boot" flag to native SharedPreferences so
  /// `BootAndUpdateReceiver` can restore the tunnel without booting Dart first.
  static Future<void> setAutoStartOnBoot(bool enabled) async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('setAutoStartOnBoot', enabled);
    } on MissingPluginException {
      // Non-Android / test environment.
    } on PlatformException {
      // Ignore.
    }
  }

  /// Syncs the Auto-Tunnel rule (`off | cellularOnly | alwaysOn`) to `:vpn`
  /// so `AutoTunnelJobService` reacts even when the UI process is closed.
  static Future<void> setAutoTunnelRule(String rule) async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('setAutoTunnelRule', rule);
    } on MissingPluginException {
      // Non-Android / test environment.
    } on PlatformException {
      // Ignore if :vpn service is not bound yet.
    }
  }

  /// Drains any pending `.toml`/`.conf` or `easytier://` payload opened via
  /// Android `ACTION_VIEW`.
  static Future<PickedConfigFile?> consumePendingImport() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'consumePendingImport',
      );
      if (raw == null) return null;
      final content = raw['content'];
      if (content is! String || content.trim().isEmpty) return null;
      final name = raw['name'] is String ? raw['name'] as String : 'imported.toml';
      return PickedConfigFile(name: name, content: content);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Reads the current default physical network transport (`wifi`, `cellular`,
  /// `ethernet`, `other`, `none`).
  static Future<String?> getNetworkTransport() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('getNetworkTransport');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Enumerates installed Android applications for Split Tunneling selection.
  static Future<List<InstalledAppInfo>> listInstalledApps() async {
    if (kIsWeb || !Platform.isAndroid) return const <InstalledAppInfo>[];
    try {
      final raw = await _channel.invokeMethod<List<dynamic>>(
        'listInstalledApps',
      );
      if (raw == null) return const <InstalledAppInfo>[];
      return raw
          .map(InstalledAppInfo.fromMap)
          .whereType<InstalledAppInfo>()
          .toList(growable: false);
    } on MissingPluginException {
      return const <InstalledAppInfo>[];
    } on PlatformException {
      return const <InstalledAppInfo>[];
    }
  }

  /// Opens the native Android document picker to import a `.toml`/`.conf` file.
  static Future<PickedConfigFile?> pickConfigFile() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
      'pickConfigFile',
    );
    if (raw == null) return null;
    final content = raw['content'];
    if (content is! String) return null;
    final name = raw['name'] is String ? raw['name'] as String : 'config.toml';
    return PickedConfigFile(name: name, content: content);
  }

  /// Opens the native Android save-file dialog to export a `.toml` file.
  static Future<bool> saveConfigFile({
    required String fileName,
    required String content,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return false;
    final ok = await _channel.invokeMethod<bool>('saveConfigFile', {
      'fileName': fileName,
      'content': content,
    });
    return ok == true;
  }
}
