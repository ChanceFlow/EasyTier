import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';

/// How Android routes device apps relative to the EasyTier tunnel.
enum SplitTunnelMode {
  all('all'),
  exclude('exclude'),
  include('include');

  const SplitTunnelMode(this.wireName);

  final String wireName;

  static SplitTunnelMode fromWire(Object? raw) {
    for (final mode in values) {
      if (mode.wireName == raw) return mode;
    }
    return SplitTunnelMode.all;
  }
}

/// Permissionless network-type rule for automatic connect/disconnect.
enum AutoTunnelRule {
  off('off'),
  cellularOnly('cellularOnly'),
  alwaysOn('alwaysOn');

  const AutoTunnelRule(this.wireName);

  final String wireName;

  static AutoTunnelRule fromWire(Object? raw) {
    for (final rule in values) {
      if (rule.wireName == raw) return rule;
    }
    return AutoTunnelRule.off;
  }
}

/// Physical default network transport reported by Android `ConnectivityManager`.
enum NetworkTransportKind {
  wifi('wifi'),
  cellular('cellular'),
  ethernet('ethernet'),
  other('other'),
  none('none');

  const NetworkTransportKind(this.wireName);

  final String wireName;

  static NetworkTransportKind fromWire(Object? raw) {
    for (final kind in values) {
      if (kind.wireName == raw) return kind;
    }
    return NetworkTransportKind.none;
  }
}

/// Persistent client-level settings (separate from per-network TOML configs).
class AppPreferences {
  const AppPreferences({
    this.themeMode = ThemeMode.system,
    this.localeCode = 'en',
    this.logLevel = 'info',
    this.configServerUrl = '',
    this.machineId = '',
    this.activeInstanceId,
    this.autoStartOnBoot = false,
    this.autoTunnelRule = AutoTunnelRule.off,
    this.bypassLan = true,
    this.splitTunnelMode = SplitTunnelMode.all,
    this.splitTunnelPackages = const <String>[],
    this.executionMode = 'in_process',
    this.daemonRpcAddress = '127.0.0.1:15888',
  });

  final ThemeMode themeMode;
  final String localeCode;
  final String logLevel;
  final String configServerUrl;
  final String machineId;
  final String? activeInstanceId;
  final bool autoStartOnBoot;
  final AutoTunnelRule autoTunnelRule;
  final bool bypassLan;
  final SplitTunnelMode splitTunnelMode;
  final List<String> splitTunnelPackages;
  final String executionMode;
  final String daemonRpcAddress;

  AppPreferences copyWith({
    ThemeMode? themeMode,
    String? localeCode,
    String? logLevel,
    String? configServerUrl,
    String? machineId,
    String? activeInstanceId,
    bool clearActiveInstanceId = false,
    bool? autoStartOnBoot,
    AutoTunnelRule? autoTunnelRule,
    bool? bypassLan,
    SplitTunnelMode? splitTunnelMode,
    List<String>? splitTunnelPackages,
    String? executionMode,
    String? daemonRpcAddress,
  }) => AppPreferences(
    themeMode: themeMode ?? this.themeMode,
    localeCode: localeCode ?? this.localeCode,
    logLevel: logLevel ?? this.logLevel,
    configServerUrl: configServerUrl ?? this.configServerUrl,
    machineId: machineId ?? this.machineId,
    activeInstanceId: clearActiveInstanceId
        ? null
        : (activeInstanceId ?? this.activeInstanceId),
    autoStartOnBoot: autoStartOnBoot ?? this.autoStartOnBoot,
    autoTunnelRule: autoTunnelRule ?? this.autoTunnelRule,
    bypassLan: bypassLan ?? this.bypassLan,
    splitTunnelMode: splitTunnelMode ?? this.splitTunnelMode,
    splitTunnelPackages: splitTunnelPackages ?? this.splitTunnelPackages,
    executionMode: executionMode ?? this.executionMode,
    daemonRpcAddress: daemonRpcAddress ?? this.daemonRpcAddress,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'version': 1,
    'themeMode': themeMode.name,
    'localeCode': localeCode,
    'logLevel': logLevel,
    'configServerUrl': configServerUrl,
    'machineId': machineId,
    'activeInstanceId': activeInstanceId,
    'autoStartOnBoot': autoStartOnBoot,
    'autoTunnelRule': autoTunnelRule.wireName,
    'bypassLan': bypassLan,
    'splitTunnelMode': splitTunnelMode.wireName,
    'splitTunnelPackages': splitTunnelPackages,
    'executionMode': executionMode,
    'daemonRpcAddress': daemonRpcAddress,
  };

  static AppPreferences fromJson(Map<String, dynamic> json) {
    final themeRaw = json['themeMode'] as String?;
    final theme = switch (themeRaw) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    final localeRaw = (json['localeCode'] as String?)?.trim();
    final localeCode = localeRaw == 'zh' ? 'zh' : 'en';
    final logRaw = (json['logLevel'] as String?)?.trim();
    final logLevel = switch (logRaw) {
      'trace' || 'debug' || 'info' || 'warn' || 'error' => logRaw!,
      _ => 'info',
    };
    final pkgs = (json['splitTunnelPackages'] as List?)
            ?.whereType<String>()
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList(growable: false) ??
        const <String>[];
    return AppPreferences(
      themeMode: theme,
      localeCode: localeCode,
      logLevel: logLevel,
      configServerUrl: (json['configServerUrl'] as String? ?? '').trim(),
      machineId: (json['machineId'] as String? ?? '').trim(),
      activeInstanceId: (json['activeInstanceId'] as String?)?.trim(),
      autoStartOnBoot: json['autoStartOnBoot'] == true,
      autoTunnelRule: AutoTunnelRule.fromWire(json['autoTunnelRule']),
      bypassLan: json['bypassLan'] is bool ? json['bypassLan'] as bool : true,
      splitTunnelMode: SplitTunnelMode.fromWire(json['splitTunnelMode']),
      splitTunnelPackages: pkgs,
      executionMode: (json['executionMode'] as String?) == 'daemon'
          ? 'daemon'
          : 'in_process',
      daemonRpcAddress: (json['daemonRpcAddress'] as String?)?.trim().isNotEmpty == true
          ? (json['daemonRpcAddress'] as String).trim()
          : '127.0.0.1:15888',
    );
  }

  /// Ensures a stable persistent machine id exists (used by Config Server).
  static String generateMachineId() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    String hex(int b) => b.toRadixString(16).padLeft(2, '0');
    final h = bytes.map(hex).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-'
        '${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }
}

abstract interface class AppPreferencesStore {
  Future<AppPreferences> load();
  Future<void> save(AppPreferences preferences);
}

class MemoryAppPreferencesStore implements AppPreferencesStore {
  MemoryAppPreferencesStore([AppPreferences? initial])
    : _value = initial ?? const AppPreferences();

  AppPreferences _value;

  @override
  Future<AppPreferences> load() async => _value;

  @override
  Future<void> save(AppPreferences preferences) async {
    _value = preferences;
  }
}

/// Atomic file store alongside `easytier_flutter.json`. Falls back gracefully
/// when the host has no writable directory (desktop mock / restricted sandbox).
class FileAppPreferencesStore implements AppPreferencesStore {
  FileAppPreferencesStore({this.directory, this.fileName = 'easytier_prefs.json'});

  final String? directory;
  final String fileName;

  AppPreferences _cached = const AppPreferences();

  File? get _file {
    final dir = directory?.trim();
    if (dir == null || dir.isEmpty) return null;
    return File('$dir${Platform.pathSeparator}$fileName');
  }

  @override
  Future<AppPreferences> load() async {
    final file = _file;
    if (file == null) return _cached;
    try {
      if (!await file.exists()) {
        return _cached;
      }
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        _cached = AppPreferences.fromJson(decoded);
      }
    } catch (_) {
      // Corrupt or unreadable prefs file never blocks app startup.
    }
    return _cached;
  }

  @override
  Future<void> save(AppPreferences preferences) async {
    _cached = preferences;
    final file = _file;
    if (file == null) return;
    try {
      await file.parent.create(recursive: true);
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(
        const JsonEncoder.withIndent('  ').convert(preferences.toJson()),
      );
      await tmp.rename(file.path);
    } catch (_) {
      // Keep the in-memory copy even if disk is read-only.
    }
  }
}
