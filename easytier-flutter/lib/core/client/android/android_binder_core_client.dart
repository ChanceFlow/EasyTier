import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../../config/canonical_toml.dart';
import '../../models/models.dart';
import '../core_client.dart';
import '../ffi/ffi_core_client.dart';

/// [CoreClient] backed by EasyTier's dedicated Android `:vpn` process over
/// Binder/AIDL (`VpnHostBridge` ↔ `EasyTierVpnService` ↔ `EasyTierJNI`).
///
/// The `:vpn` process owns the Rust core, config storage (`easytier_flutter.json`),
/// TUN fd lifecycle, live notification rates, and background survival
/// independently of Flutter UI restarts or Recents swipes.
class AndroidBinderCoreClient
    implements
        CoreClient,
        StorageAwareCoreClient,
        ConfigServerCapable,
        DiagnosticsCapable,
        VpnOptionsAwareCoreClient,
        TomlParserCapable {
  AndroidBinderCoreClient({
    MethodChannel? serviceChannel,
    EventChannel? eventChannel,
  }) : _service = serviceChannel ?? const MethodChannel('com.kkrainbow.easytier/vpn_service'),
       _eventsChannel = eventChannel ?? const EventChannel('com.kkrainbow.easytier/vpn/events');

  final MethodChannel _service;
  final EventChannel _eventsChannel;

  // Used strictly as a pure-Dart JSON decoder (`statusFromRunningInfo`) without
  // ever calling `init()` or loading `libeasytier_ffi.so`.
  final FfiCoreClient _decoder = FfiCoreClient();

  final StreamController<NetworkEvent> _events =
      StreamController<NetworkEvent>.broadcast();
  final StreamController<void> _configServerUpdates =
      StreamController<void>.broadcast();
  final StreamController<void> _stateUpdates =
      StreamController<void>.broadcast();

  StreamSubscription<Object?>? _eventSub;
  final Map<String, String> _idByInstanceName = <String, String>{};
  final Map<String, NetworkConfig> _configsById = <String, NetworkConfig>{};

  String? _storageWarning;
  String? _configStorePath;
  bool _configServerConnected = false;
  bool _initialized = false;
  bool _disposed = false;

  Map<String, Object?> _vpnOptions = <String, Object?>{
    'bypassLan': true,
    'splitTunnelMode': 'all',
    'splitTunnelPackages': const <String>[],
  };

  @override
  String? get storageWarning => _storageWarning;

  @override
  String? get configStorePath => _configStorePath;

  @override
  Stream<NetworkEvent> get events => _events.stream;

  @override
  Stream<void> get configServerUpdates => _configServerUpdates.stream;

  @override
  Stream<void> get stateUpdates => _stateUpdates.stream;

  @override
  Future<void> init() async {
    if (_initialized) return;
    final infoRaw = await _service.invokeMethod<String>('init');
    if (infoRaw != null && infoRaw.isNotEmpty) {
      final decoded = jsonDecode(infoRaw);
      if (decoded is Map<String, dynamic>) {
        _configStorePath = decoded['path'] as String?;
        _storageWarning = decoded['warning'] as String?;
      }
    }
    _eventSub = _eventsChannel.receiveBroadcastStream().listen(
      _onNativeEvent,
      onError: (_) {},
    );
    _initialized = true;
  }

  void _onNativeEvent(Object? raw) {
    if (_disposed || raw is! Map) return;
    final type = raw['type'];
    if (type == 'stateSnapshot') {
      if (!_stateUpdates.isClosed) _stateUpdates.add(null);
      return;
    }
    if (type != 'coreEvent') return;
    final jsonText = raw['json'];
    if (jsonText is! String || jsonText.isEmpty) return;
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map<String, dynamic>) return;
      if (decoded['source'] == 'config_server') {
        if (!_configServerUpdates.isClosed) _configServerUpdates.add(null);
        return;
      }
      final eventName = decoded['event'] as String?;
      if (eventName == null || eventName.isEmpty) return;
      final detail = decoded['detail']?.toString();
      final mapped = _mapCoreEvent(eventName, detail);
      if (mapped != null && !_events.isClosed) {
        _events.add(mapped);
      }
      if (!_stateUpdates.isClosed) _stateUpdates.add(null);
    } catch (_) {}
  }

  static NetworkEvent? _mapCoreEvent(String name, String? detail) {
    final now = DateTime.now();
    return switch (name) {
      'tun_device_ready' || 'dhcp_ip_changed' => NetworkEvent(
        at: now,
        kind: EventKind.connected,
        title: name == 'dhcp_ip_changed' ? 'Virtual IP assigned' : 'Tunnel up',
        detail: detail,
      ),
      'peer_added' => NetworkEvent(
        at: now,
        kind: EventKind.peerJoined,
        title: 'Peer joined',
        detail: detail,
      ),
      'peer_removed' => NetworkEvent(
        at: now,
        kind: EventKind.peerLeft,
        title: 'Peer left',
        detail: detail,
      ),
      'connection_error' => NetworkEvent(
        at: now,
        kind: EventKind.error,
        title: 'Connection error',
        detail: detail,
      ),
      _ => NetworkEvent(
        at: now,
        kind: EventKind.info,
        title: name,
        detail: detail,
      ),
    };
  }

  @override
  Future<List<NetworkInstance>> listInstances() async {
    final raw = await _service.invokeMethod<String>('listInstances');
    if (raw == null || raw.isEmpty) return const <NetworkInstance>[];
    final list = jsonDecode(raw);
    if (list is! List) return const <NetworkInstance>[];

    final out = <NetworkInstance>[];
    _idByInstanceName.clear();
    _configsById.clear();
    for (final item in list) {
      if (item is! Map) continue;
      final id = item['id'] as String?;
      final cfgMap = item['config'];
      if (id == null || cfgMap is! Map) continue;
      final cfg = FfiCoreClient.configFromJson(Map<String, dynamic>.from(cfgMap));
      _idByInstanceName[cfg.instanceName] = id;
      _configsById[id] = cfg;
      out.add(
        NetworkInstance(
          id: id,
          config: cfg,
          enabled: item['enabled'] == true,
          source: (item['source'] as String?) ?? 'user',
        ),
      );
    }
    return out;
  }

  @override
  Future<void> saveConfig(NetworkConfig config, {String? instanceId}) async {
    final targetId = instanceId ?? _idByInstanceName[config.instanceName];
    final toml = targetId != null
        ? encodeConfigToml(config, instanceId: targetId)
        : null;
    final raw = await _service.invokeMethod<String>('saveConfig', {
      'instanceId': targetId,
      'configJson': jsonEncode(FfiCoreClient.configToJson(config)),
      'toml': toml,
    });
    if (raw != null && raw.isNotEmpty) {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final savedId = decoded['id'] as String?;
        if (savedId != null && savedId.isNotEmpty) {
          _idByInstanceName[config.instanceName] = savedId;
          _configsById[savedId] = config;
          // Ensure canonical TOML embeds the final UUID if newly assigned.
          if (toml == null) {
            await _service.invokeMethod<String>('saveConfig', {
              'instanceId': savedId,
              'configJson': jsonEncode(FfiCoreClient.configToJson(config)),
              'toml': encodeConfigToml(config, instanceId: savedId),
            });
          }
        }
        _storageWarning = decoded['warning'] as String?;
      }
    }
  }

  @override
  Future<NetworkConfig?> getConfig(String id) async {
    if (!_configsById.containsKey(id)) {
      await listInstances();
    }
    return _configsById[id];
  }

  @override
  Future<void> deleteInstance(String id) async {
    await _service.invokeMethod<void>('deleteInstance', id);
    _configsById.remove(id);
  }

  @override
  Future<String?> validateConfig(NetworkConfig config) async {
    final toml = encodeConfigToml(
      config,
      instanceId:
          _idByInstanceName[config.instanceName] ??
          '00000000-0000-4000-8000-000000000001',
    );
    return _service.invokeMethod<String?>('validateToml', toml);
  }

  @override
  Future<String> runInstance(NetworkConfig config) async {
    var id = _idByInstanceName[config.instanceName];
    if (id == null) {
      await saveConfig(config);
      id = _idByInstanceName[config.instanceName];
    }
    if (id == null) {
      throw StateError('Failed to resolve instance id for ${config.instanceName}.');
    }
    await _service.invokeMethod<void>('connectInstance', {
      'instanceId': id,
      'vpnOptionsJson': jsonEncode(_vpnOptions),
    });
    return id;
  }

  @override
  Future<void> stopInstance(String id) async {
    await _service.invokeMethod<void>('disconnect');
  }

  @override
  Future<void> cancelConnect() async {
    await _service.invokeMethod<void>('cancelConnect');
  }

  @override
  Future<void> updateVpnOptions({
    required bool bypassLan,
    required String splitTunnelMode,
    required List<String> splitTunnelPackages,
  }) async {
    _vpnOptions = <String, Object?>{
      'bypassLan': bypassLan,
      'splitTunnelMode': splitTunnelMode,
      'splitTunnelPackages': splitTunnelPackages,
    };
    if (!_initialized) return;
    await _service.invokeMethod<void>(
      'updateVpnOptions',
      jsonEncode(_vpnOptions),
    );
  }

  @override
  Future<InstanceStatus> collectStatus(String id) async {
    final raw = await _service.invokeMethod<String>('collectStatus', id);
    if (raw == null || raw.isEmpty) {
      return InstanceStatus(instanceId: id, phase: ConnectionPhase.stopped);
    }
    final snap = jsonDecode(raw);
    if (snap is! Map<String, dynamic>) {
      return InstanceStatus(instanceId: id, phase: ConnectionPhase.stopped);
    }

    final phase = switch (snap['phase']) {
      'connecting' => ConnectionPhase.connecting,
      'connected' => ConnectionPhase.connected,
      'degraded' => ConnectionPhase.degraded,
      'error' => ConnectionPhase.error,
      _ => ConnectionPhase.stopped,
    };
    final rxBps = (snap['rxBps'] as num?)?.toInt() ?? 0;
    final txBps = (snap['txBps'] as num?)?.toInt() ?? 0;
    final uptimeMs = (snap['uptimeMs'] as num?)?.toInt() ?? 0;
    final connectError = snap['connectError'] as String?;

    final rawHist = snap['history'] as List? ?? const [];
    final history = <TrafficSample>[
      for (final item in rawHist)
        if (item is Map)
          TrafficSample(
            at: DateTime.fromMillisecondsSinceEpoch(
              (item['atMs'] as num?)?.toInt() ?? 0,
            ),
            rxBps: (item['rxBps'] as num?)?.toInt() ?? 0,
            txBps: (item['txBps'] as num?)?.toInt() ?? 0,
          ),
    ];

    final rawInfo = snap['rawRunningInfo'];
    if (rawInfo is Map<String, dynamic>) {
      final decoded = _decoder.statusFromRunningInfo(
        id,
        _configsById[id],
        rawInfo,
      );
      return decoded.copyWith(
        phase: phase,
        rxBps: rxBps,
        txBps: txBps,
        uptime: Duration(milliseconds: uptimeMs),
        history: history,
        error: connectError ?? decoded.error,
      );
    }

    return InstanceStatus(
      instanceId: id,
      phase: phase,
      rxBps: rxBps,
      txBps: txBps,
      uptime: Duration(milliseconds: uptimeMs),
      history: history,
      error: connectError,
    );
  }

  @override
  Future<String> version() async =>
      await _service.invokeMethod<String>('getCoreVersion') ?? '2.6.4-jni';

  @override
  Future<void> startConfigServer({
    required String url,
    required String machineId,
    String? hostname,
    bool secureMode = false,
  }) async {
    await _service.invokeMethod<void>('startConfigServer', {
      'url': url,
      'hostname': hostname,
      'machineId': machineId,
      'secureMode': secureMode,
    });
    _configServerConnected =
        await _service.invokeMethod<bool>('isConfigServerConnected') ?? false;
  }

  @override
  Future<void> stopConfigServer() async {
    await _service.invokeMethod<void>('stopConfigServer');
    _configServerConnected = false;
  }

  @override
  bool isConfigServerConnected() {
    if (_initialized && !_disposed) {
      unawaited(
        _service.invokeMethod<bool>('isConfigServerConnected').then((value) {
          if (value != null) _configServerConnected = value;
        }).catchError((_) {}),
      );
    }
    return _configServerConnected;
  }

  @override
  Future<({String? instanceId, NetworkConfig config})> parseTomlToConfig(
    String toml,
  ) async {
    final jsonText = await _service.invokeMethod<String>(
      'parseConfigToJson',
      toml,
    );
    if (jsonText == null || jsonText.isEmpty) {
      throw StateError('parseConfigToJson returned empty result.');
    }
    final decoded = jsonDecode(jsonText) as Map<String, dynamic>;
    return (
      instanceId: decoded['instanceId'] as String?,
      config: FfiCoreClient.configFromJson(
        Map<String, dynamic>.from(decoded['config'] as Map),
      ),
    );
  }

  @override
  Future<String> dumpRoute(String instanceId) async =>
      await _service.invokeMethod<String>('dumpRoute', instanceId) ?? '';

  @override
  Future<void> setCoreLogLevel(String level) async {
    await _service.invokeMethod<void>('setCoreLogLevel', level);
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _eventSub?.cancel();
    await _events.close();
    await _configServerUpdates.close();
    await _stateUpdates.close();
    await _decoder.dispose();
  }
}
