import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import '../../models/models.dart';
import '../core_client.dart';
import '../ffi/ffi_bindings.dart';
import '../ffi/ffi_core_client.dart';
import '../ffi/native_library.dart';

/// Desktop [CoreClient] connecting to an external `easytier-core --rpc-portal`
/// daemon (`tcp://127.0.0.1:15888`) via `easytier-ffi`'s `daemon_call_rpc`.
///
/// Implements ADR 0001 §Bridge design ("Optional desktop daemon — UI ↔ core
/// daemon over the core's RPC/JSON bridge"): the UI stays unprivileged while
/// a system service (`systemd`, Windows Service, LaunchDaemon) owns the TUN
/// device and persists configs in `--config-dir`.
class RpcDaemonCoreClient
    implements CoreClient, DiagnosticsCapable, TomlParserCapable {
  RpcDaemonCoreClient({
    required this.rpcAddress,
    EasytierFfi? native,
    this.rpcInvoker,
  }) : _providedNative = native;

  final String rpcAddress;
  final EasytierFfi? _providedNative;
  final Future<Map<String, dynamic>> Function(
    String addr,
    String service,
    String method,
    Map<String, dynamic> payload,
  )? rpcInvoker;

  late final EasytierFfiBindings _bindings;
  String? _libraryPath;
  bool _initialized = false;
  bool _disposed = false;

  final FfiCoreClient _decoder = FfiCoreClient();
  final StreamController<NetworkEvent> _events =
      StreamController<NetworkEvent>.broadcast();
  final Map<String, NetworkConfig> _cachedConfigs = <String, NetworkConfig>{};
  final Map<String, String> _nameById = <String, String>{};

  @override
  Stream<NetworkEvent> get events => _events.stream;

  @override
  Future<void> init() async {
    if (_initialized) return;
    if (rpcInvoker == null) {
      final native = _providedNative ?? EasytierFfi.load();
      _bindings = native.bindings;
      _libraryPath = native.path;
      if (_bindings.daemonCallRpc == null) {
        throw CoreClientException(
          'Native library does not export daemon_call_rpc.',
        );
      }
    }
    // Probe daemon connectivity immediately so invalid address fails cleanly.
    await _callRpc('api.manage.WebClientService', 'list_network_instance', {});
    _initialized = true;
  }

  @override
  Future<List<NetworkInstance>> listInstances() async {
    final listResp = await _callRpc(
      'api.manage.WebClientService',
      'list_network_instance',
      {},
    );
    final rawIds = listResp['inst_ids'] as List? ?? const [];
    final uuids = <String>[];
    final pbUuids = <Map<String, int>>[];
    for (final item in rawIds) {
      if (item is Map) {
        final pb = <String, int>{
          'part1': (item['part1'] as num?)?.toInt() ?? 0,
          'part2': (item['part2'] as num?)?.toInt() ?? 0,
          'part3': (item['part3'] as num?)?.toInt() ?? 0,
          'part4': (item['part4'] as num?)?.toInt() ?? 0,
        };
        pbUuids.add(pb);
        uuids.add(uuidFromPb(pb));
      }
    }
    if (uuids.isEmpty) return const <NetworkInstance>[];

    final metaResp = await _callRpc(
      'api.manage.WebClientService',
      'list_network_instance_meta',
      {'inst_ids': pbUuids},
    );
    final metas = metaResp['metas'] as List? ?? const [];
    final out = <NetworkInstance>[];
    _nameById.clear();
    for (final rawMeta in metas) {
      if (rawMeta is! Map) continue;
      final idMap = rawMeta['inst_id'];
      if (idMap is! Map) continue;
      final id = uuidFromPb(Map<String, dynamic>.from(idMap));
      final instName = (rawMeta['instance_name'] as String?) ?? id;
      final netName = (rawMeta['network_name'] as String?) ?? '';
      _nameById[id] = instName;
      var cfg = _cachedConfigs[id];
      if (cfg == null) {
        cfg = await _fetchConfig(id) ??
            NetworkConfig(
              instanceName: instName,
              hostname: instName,
              networkName: netName,
            );
        _cachedConfigs[id] = cfg;
      }
      out.add(NetworkInstance(id: id, config: cfg, enabled: true, source: 'daemon'));
    }
    return out;
  }

  Future<NetworkConfig?> _fetchConfig(String id) async {
    try {
      final resp = await _callRpc(
        'api.manage.WebClientService',
        'get_network_instance_config',
        {'inst_id': pbUuidFromString(id)},
      );
      final rawCfg = resp['config'];
      if (rawCfg is! Map) return null;
      return NetworkConfig(
        instanceName: (rawCfg['hostname'] as String?) ?? _nameById[id] ?? id,
        hostname: (rawCfg['hostname'] as String?) ?? '',
        networkName: (rawCfg['network_name'] as String?) ?? '',
        networkSecret: (rawCfg['network_secret'] as String?) ?? '',
        dhcp: rawCfg['dhcp'] != false,
        virtualIpv4: (rawCfg['virtual_ipv4'] as String?) ?? '',
        networkLength: (rawCfg['network_length'] as num?)?.toInt() ?? 24,
        peerUrls: (rawCfg['peer_urls'] as List?)?.whereType<String>().toList() ?? const [],
        listenerUrls: (rawCfg['listener_urls'] as List?)?.whereType<String>().toList() ?? const [],
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String> runInstance(NetworkConfig config) async {
    final existingId = _cachedConfigs.entries
        .where((e) => e.value.instanceName == config.instanceName)
        .firstOrNull
        ?.key;
    final id = existingId ?? pbRandomUuidString();
    final resp = await _callRpc(
      'api.manage.WebClientService',
      'run_network_instance',
      {
        'inst_id': pbUuidFromString(id),
        'overwrite': true,
        'config': {
          'instance_id': id,
          'hostname': config.hostname,
          'network_name': config.networkName,
          'network_secret': config.networkSecret,
          'dhcp': config.dhcp,
          if (!config.dhcp && config.virtualIpv4.isNotEmpty)
            'virtual_ipv4': config.virtualIpv4,
          if (!config.dhcp) 'network_length': config.networkLength,
          'peer_urls': config.peerUrls,
          'listener_urls': config.listenerUrls,
          'exit_nodes': config.exitNodes,
          'routes': config.manualRoutes,
          'enable_manual_routes': config.manualRoutes.isNotEmpty,
          'proxy_cidrs': config.proxyCidrs,
          'latency_first': config.latencyFirst,
          'multi_thread': config.multiThread,
          'use_smoltcp': config.useSmoltcp,
          'bind_device': config.bindDevice,
          'no_tun': config.noTun,
          'disable_encryption': config.disableEncryption,
          'disable_ipv6': config.disableIpv6,
          'disable_p2p': config.disableP2p,
          'p2p_only': config.p2pOnly,
          'relay_all_peer_rpc': config.relayAllPeerRpc,
          'enable_exit_node': config.enableExitNode,
          'enable_magic_dns': config.enableMagicDns,
          'enable_kcp_proxy': config.enableKcpProxy,
          'enable_quic_proxy': config.enableQuicProxy,
          if (config.encryptionAlgorithm.isNotEmpty)
            'encryption_algorithm': config.encryptionAlgorithm,
          if (config.mtu != null) 'mtu': config.mtu,
          if (config.devName.isNotEmpty) 'dev_name': config.devName,
        },
      },
    );
    final outId = resp['inst_id'] is Map
        ? uuidFromPb(Map<String, dynamic>.from(resp['inst_id'] as Map))
        : id;
    _cachedConfigs[outId] = config;
    _nameById[outId] = config.instanceName;
    return outId;
  }

  @override
  Future<void> stopInstance(String id) async {
    await _callRpc(
      'api.manage.WebClientService',
      'delete_network_instance',
      {
        'inst_ids': [pbUuidFromString(id)],
      },
    );
  }

  @override
  Future<void> deleteInstance(String id) async {
    await stopInstance(id);
    _cachedConfigs.remove(id);
    _nameById.remove(id);
  }

  @override
  Future<void> saveConfig(NetworkConfig config, {String? instanceId}) async {
    final targetId = instanceId ??
        _cachedConfigs.entries
            .where((e) => e.value.instanceName == config.instanceName)
            .firstOrNull
            ?.key ??
        pbRandomUuidString();
    _cachedConfigs[targetId] = config;
  }

  @override
  Future<NetworkConfig?> getConfig(String id) async =>
      _cachedConfigs[id] ?? await _fetchConfig(id);

  @override
  Future<String?> validateConfig(NetworkConfig config) async {
    try {
      await _callRpc(
        'api.manage.WebClientService',
        'validate_config',
        {
          'config': {
            'hostname': config.hostname,
            'network_name': config.networkName,
            'network_secret': config.networkSecret,
            'dhcp': config.dhcp,
            if (!config.dhcp && config.virtualIpv4.isNotEmpty)
              'virtual_ipv4': config.virtualIpv4,
            'network_length': config.networkLength,
          },
        },
      );
      return null;
    } catch (error) {
      return error.toString();
    }
  }

  @override
  Future<InstanceStatus> collectStatus(String id) async {
    final resp = await _callRpc(
      'api.manage.WebClientService',
      'collect_network_info',
      {
        'inst_ids': [pbUuidFromString(id)],
      },
    );
    final infoMap = resp['info'] is Map ? resp['info']['map'] : null;
    if (infoMap is! Map || infoMap.isEmpty) {
      return InstanceStatus(instanceId: id, phase: ConnectionPhase.stopped);
    }
    final raw = infoMap[id] ?? infoMap.values.first;
    if (raw is! Map) {
      return InstanceStatus(instanceId: id, phase: ConnectionPhase.stopped);
    }
    return _decoder.statusFromRunningInfo(
      id,
      _cachedConfigs[id],
      Map<String, dynamic>.from(raw),
    );
  }

  @override
  Future<String> dumpRoute(String instanceId) async {
    final name = _cachedConfigs[instanceId]?.instanceName ?? _nameById[instanceId];
    final resp = await _callRpc(
      'api.instance.PeerManageRpcService',
      'dump_route',
      name == null
          ? {}
          : {
              'instance': {
                'instance_selector': {'name': name},
              },
            },
    );
    return (resp['result'] as String?) ?? '';
  }

  @override
  Future<void> setCoreLogLevel(String level) async {
    final protoLevel = switch (level.trim().toLowerCase()) {
      'off' || 'disabled' => 0,
      'error' => 1,
      'warn' || 'warning' => 2,
      'debug' => 4,
      'trace' => 5,
      _ => 3,
    };
    await _callRpc(
      'api.logger.LoggerRpcService',
      'set_logger_config',
      {'level': protoLevel},
    );
  }

  @override
  Future<({String? instanceId, NetworkConfig config})> parseTomlToConfig(
    String toml,
  ) async {
    if (rpcInvoker != null) {
      throw UnsupportedError('parseTomlToConfig requires native bindings');
    }
    final fn = _bindings.parseConfigToJson;
    if (fn == null) {
      throw CoreClientException('parse_config_to_json missing from library');
    }
    final cfgPtr = _bindings.allocateCString(toml);
    final outSlot = _bindings.allocatePointerSlot();
    try {
      final rc = fn(cfgPtr, outSlot);
      if (rc != 0) {
        throw CoreClientException(
          _bindings.takeLastError() ?? 'Failed to parse TOML configuration.',
        );
      }
      final ptr = outSlot.value;
      if (ptr == nullptr) {
        throw CoreClientException('parse_config_to_json returned null.');
      }
      final text = _bindings.copyCString(ptr);
      _bindings.freeString(ptr);
      final decoded = jsonDecode(text) as Map<String, dynamic>;
      return (
        instanceId: decoded['instanceId'] as String?,
        config: FfiCoreClient.configFromJson(
          Map<String, dynamic>.from(decoded['config'] as Map),
        ),
      );
    } finally {
      _bindings.freeCString(cfgPtr);
      _bindings.freeNative(outSlot);
    }
  }

  @override
  Future<String> version() async {
    if (rpcInvoker != null) return '2.6.4-daemon';
    final slot = _bindings.allocatePointerSlot();
    try {
      _bindings.getVersion(slot);
      final ptr = slot.value;
      if (ptr == nullptr) return '2.6.4-daemon';
      final v = _bindings.copyCString(ptr);
      _bindings.freeString(ptr);
      return v.isEmpty ? '2.6.4-daemon' : v;
    } finally {
      _bindings.freeNative(slot);
    }
  }

  Future<Map<String, dynamic>> _callRpc(
    String service,
    String method,
    Map<String, dynamic> payload,
  ) async {
    final invoker = rpcInvoker;
    if (invoker != null) {
      return invoker(rpcAddress, service, method, payload);
    }
    final path = _libraryPath;
    final encodedPayload = jsonEncode(payload);
    final raw = await Isolate.run(
      () => _invokeDaemonInWorker(
        rpcAddress,
        service,
        method,
        encodedPayload,
        path,
      ),
    );
    if (raw[0] != 0) {
      throw CoreClientException(
        (raw[1] as String?) ?? 'Daemon RPC call $service.$method failed.',
      );
    }
    final text = raw[2] as String? ?? '{}';
    final decoded = jsonDecode(text);
    return decoded is Map<String, dynamic>
        ? decoded
        : <String, dynamic>{'value': decoded};
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _events.close();
    await _decoder.dispose();
  }

  /// Converts `{part1, part2, part3, part4}` uint32 protobuf UUID to standard
  /// hyphenated UUIDv4 text.
  static String uuidFromPb(Map<String, dynamic> pb) {
    String u32(int v) => (v & 0xffffffff).toRadixString(16).padLeft(8, '0');
    final p1 = u32((pb['part1'] as num?)?.toInt() ?? 0);
    final p2 = u32((pb['part2'] as num?)?.toInt() ?? 0);
    final p3 = u32((pb['part3'] as num?)?.toInt() ?? 0);
    final p4 = u32((pb['part4'] as num?)?.toInt() ?? 0);
    final hex = '$p1$p2$p3$p4';
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  /// Converts standard hyphenated UUID text into `{part1, part2, part3, part4}`.
  static Map<String, int> pbUuidFromString(String uuid) {
    final hex = uuid.replaceAll('-', '').padLeft(32, '0');
    return <String, int>{
      'part1': int.parse(hex.substring(0, 8), radix: 16),
      'part2': int.parse(hex.substring(8, 16), radix: 16),
      'part3': int.parse(hex.substring(16, 24), radix: 16),
      'part4': int.parse(hex.substring(24, 32), radix: 16),
    };
  }

  static String pbRandomUuidString() =>
      '00000000-0000-4000-8000-'
      '${DateTime.now().microsecondsSinceEpoch.toRadixString(16).padLeft(12, '0').substring(0, 12)}';
}

List<Object?> _invokeDaemonInWorker(
  String addr,
  String service,
  String method,
  String payloadJson,
  String? libraryPath,
) {
  final native = EasytierFfi.load(overridePath: libraryPath);
  final bindings = native.bindings;
  final fn = bindings.daemonCallRpc;
  if (fn == null) {
    return <Object?>[-1, 'daemon_call_rpc missing from native library', null];
  }
  final addrPtr = bindings.allocateCString(addr);
  final svcPtr = bindings.allocateCString(service);
  final methodPtr = bindings.allocateCString(method);
  final payloadPtr = bindings.allocateCString(payloadJson);
  final outSlot = bindings.allocatePointerSlot();
  try {
    final rc = fn(addrPtr, svcPtr, methodPtr, payloadPtr, outSlot);
    if (rc != 0) {
      return <Object?>[rc, bindings.takeLastError(), null];
    }
    final respPtr = outSlot.value;
    if (respPtr == nullptr) return <Object?>[0, null, '{}'];
    final text = bindings.copyCString(respPtr);
    bindings.freeString(respPtr);
    return <Object?>[0, null, text];
  } finally {
    bindings.freeCString(addrPtr);
    bindings.freeCString(svcPtr);
    bindings.freeCString(methodPtr);
    bindings.freeCString(payloadPtr);
    bindings.freeNative(outSlot);
  }
}
