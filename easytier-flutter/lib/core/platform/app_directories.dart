import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Host facts and OS background-keepalive helpers that `dart:io` cannot reach
/// inside a mobile sandbox.
abstract final class AppDirectories {
  static const MethodChannel _channel = MethodChannel(
    'com.kkrainbow.easytier/app',
  );

  /// Directory for persisted network configurations, or `null` when the host
  /// does not expose one (desktop, web, unsupported platform). A `null` result
  /// lets [FfiCoreClient] keep its own desktop defaults.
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
}
