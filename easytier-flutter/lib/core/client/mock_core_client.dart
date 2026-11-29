import 'dart:async';
import 'dart:math' as math;

import '../models/models.dart';
import 'core_client.dart';

/// A deterministic-enough simulation of the EasyTier core.
///
/// It exists for two reasons: the UI can be built, reviewed and golden-tested
/// without a Rust toolchain; and the transport semantics (async start, status
/// polling, event push) are pinned down before the FFI client is written.
class MockCoreClient
    implements CoreClient, ConfigServerCapable, DiagnosticsCapable {
  MockCoreClient({
    this.startDelay = const Duration(milliseconds: 900),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Duration startDelay;

  /// Injectable clock so golden tests are deterministic.
  final DateTime Function() _clock;
  final _events = StreamController<NetworkEvent>.broadcast();
  final _random = math.Random(42);
  final Map<String, _SimInstance> _sims = {};
  int _nextId = 1;

  @override
  Future<void> init() async {
    if (_sims.isNotEmpty) return;
    final cfg = _defaultConfig();
    final inst = NetworkInstance(id: 'inst-1', config: cfg, enabled: true);
    _sims[inst.id] = _SimInstance(inst);
    _events.add(NetworkEvent(
      at: _clock(),
      kind: EventKind.info,
      title: 'Client ready',
      detail: 'Mock core — 1 network configured',
    ));
  }

  @override
  Future<List<NetworkInstance>> listInstances() async =>
      _sims.values.map((s) => s.instance).toList(growable: false);

  @override
  Future<String> runInstance(NetworkConfig config) async {
    final existing = _sims.values.where((s) => s.instance.config.instanceName == config.instanceName);
    final id = existing.isNotEmpty ? existing.first.instance.id : 'inst-${_nextId++}';
    final sim = _sims.putIfAbsent(id, () => _SimInstance(NetworkInstance(id: id, config: config, enabled: true)));
    _sims[id] = sim.copyWith(instance: sim.instance.copyWith(config: config, enabled: true));

    final current = _sims[id]!;
    if (current.phase.isUp) return id;
    current.phase = ConnectionPhase.connecting;
    current.connectedAt = null;
    current.error = null;
    _events.add(NetworkEvent(
      at: _clock(),
      kind: EventKind.info,
      title: 'Connecting to ${config.networkName}',
      detail: config.instanceName,
    ));

    // Zero delay must resolve as a microtask: widget tests run in FakeAsync,
    // where a zero-duration timer only fires when the tester elapses time.
    await (startDelay == Duration.zero
        ? Future<void>.microtask(() {})
        : Future<void>.delayed(startDelay));
    final now = _sims[id];
    if (now == null || now.phase != ConnectionPhase.connecting) return id;
    now.phase = ConnectionPhase.connected;
    // Seeded a few minutes in the past so the mock (and goldens) show a
    // realistic uptime instead of "up 0s" on the first frame.
    now.connectedAt = _clock().subtract(const Duration(minutes: 14, seconds: 32));
    now.peers = _seedPeers();
    now.error = null;
    now.history = seedTrafficHistory(baseRx: 820000, baseTx: 160000, now: _clock());
    _events.add(NetworkEvent(
      at: _clock(),
      kind: EventKind.connected,
      title: 'Connected to ${config.networkName}',
      detail: '${now.peers.length} peers · ${now.peers.first.ipv4}',
    ));
    return id;
  }

  @override
  Future<void> stopInstance(String id) async {
    final sim = _sims[id];
    if (sim == null) return;
    final wasUp = sim.phase.isUp;
    sim.phase = ConnectionPhase.stopped;
    sim.connectedAt = null;
    sim.peers = const [];
    sim.history = const [];
    if (wasUp) {
      _events.add(NetworkEvent(
        at: _clock(),
        kind: EventKind.disconnected,
        title: 'Disconnected',
        detail: sim.instance.config.networkName,
      ));
    }
  }

  @override
  Future<void> deleteInstance(String id) async {
    final sim = _sims.remove(id);
    if (sim != null) {
      _events.add(NetworkEvent(
        at: _clock(),
        kind: EventKind.info,
        title: 'Network removed',
        detail: sim.instance.config.networkName,
      ));
    }
  }

  @override
  Future<void> saveConfig(NetworkConfig config, {String? instanceId}) async {
    // An explicit id wins: it is an edit of that record, even after a rename.
    final existingId = instanceId != null && _sims.containsKey(instanceId)
        ? instanceId
        : _sims.entries
            .where(
              (entry) => entry.value.instance.config.instanceName ==
                  config.instanceName,
            )
            .map((entry) => entry.key)
            .firstOrNull;
    if (existingId != null) {
      final sim = _sims[existingId]!;
      _sims[existingId] = sim.copyWith(
        instance: sim.instance.copyWith(config: config),
      );
      return;
    }
    final id = 'inst-${_nextId++}';
    _sims[id] = _SimInstance(NetworkInstance(id: id, config: config));
  }

  @override
  Future<NetworkConfig?> getConfig(String id) async => _sims[id]?.instance.config;

  @override
  Future<String?> validateConfig(NetworkConfig config) async {
    if (config.networkName.trim().isEmpty) return 'Network name is required.';
    if (config.instanceName.trim().isEmpty) return 'Instance name is required.';
    if (!config.dhcp && config.virtualIpv4.trim().isEmpty) {
      return 'Static mode needs a virtual IPv4 address.';
    }
    if (!config.dhcp &&
        (config.networkLength < 1 || config.networkLength > 32)) {
      return 'Prefix length must be between 1 and 32.';
    }
    return null;
  }

  @override
  Future<InstanceStatus> collectStatus(String id) async {
    final sim = _sims[id];
    if (sim == null) return InstanceStatus.stopped;
    if (!sim.phase.isUp) {
      return InstanceStatus(
        instanceId: id,
        phase: sim.phase,
        error: sim.error,
        virtualIp: sim.instance.config.virtualIpv4,
        virtualIpPrefixLength: sim.instance.config.networkLength,
      );
    }

    final now = _clock();
    // Seconds since midnight, not since the epoch: the golden fixtures pin the
    // clock to "today at 12:00" (the Activity feed must group as Today), and an
    // epoch-based tick made every rate/latency sample change with the calendar
    // date, so goldens could never pass on a later day.
    final tick = now.hour * 3600 + now.minute * 60 + now.second;
    final rx = 620000 + (math.sin(tick / 3) * 180000).round() + _random.nextInt(40000);
    final tx = 140000 + (math.cos(tick / 4) * 60000).round() + _random.nextInt(20000);
    final latency = 18 + (math.sin(tick / 5) * 6).round() + _random.nextInt(4);

    sim.history = [
      ...sim.history.skip(sim.history.length > 59 ? 1 : 0),
      TrafficSample(at: now, rxBps: rx, txBps: tx),
    ];

    sim.peers = sim.peers
        .map((p) => Peer(
              id: p.id,
              hostname: p.hostname,
              ipv4: p.ipv4,
              path: p.path,
              relayVia: p.relayVia,
              latencyMs: p.latencyMs == null
                  ? null
                  : math.max(3, p.latencyMs! + _random.nextInt(5) - 2),
              online: p.online,
              lastSeen: p.lastSeen,
              protocols: p.protocols,
              rxBytes: p.rxBytes,
              txBytes: p.txBytes,
              lossRate: p.lossRate,
              natType: p.natType,
              version: p.version,
              canBeExitNode: p.canBeExitNode,
            ))
        .toList(growable: false);

    final peers = sim.peers;
    final allRelay = peers.where((p) => p.online).every((p) => p.path == 'relay');
    return InstanceStatus(
      instanceId: id,
      phase: allRelay && peers.isNotEmpty ? ConnectionPhase.degraded : sim.phase,
      virtualIp: sim.instance.config.dhcp ? '10.144.0.${17 + _nextId}' : sim.instance.config.virtualIpv4,
      virtualIpPrefixLength: sim.instance.config.networkLength,
      latencyMs: latency,
      peerCount: peers.length,
      routeCount: peers.where((p) => p.online).length + 1,
      rxBps: rx,
      txBps: tx,
      uptime: sim.connectedAt == null ? Duration.zero : now.difference(sim.connectedAt!),
      peers: peers,
      myPeerId: '1001',
      udpNatType: 'Port Restricted',
      tcpNatType: 'Full Cone',
      publicIpv4: '203.0.113.42',
      listeners: sim.instance.config.listenerUrls,
      history: sim.history,
    );
  }

  @override
  Future<String> version() async => '2.7.0-mock';

  @override
  Stream<NetworkEvent> get events => _events.stream;

  final _configServerUpdates = StreamController<void>.broadcast();
  bool _configServerConnected = false;
  String _coreLogLevel = 'info';

  @override
  Stream<void> get configServerUpdates => _configServerUpdates.stream;

  @override
  Future<void> startConfigServer({
    required String url,
    required String machineId,
    String? hostname,
    bool secureMode = false,
  }) async {
    _configServerConnected = url.trim().isNotEmpty;
  }

  @override
  Future<void> stopConfigServer() async {
    _configServerConnected = false;
  }

  @override
  bool isConfigServerConnected() => _configServerConnected;

  @override
  Future<String> dumpRoute(String instanceId) async {
    final sim = _sims[instanceId];
    if (sim == null) return '';
    final lines = <String>[
      'instance: ${sim.instance.config.instanceName} (log=$_coreLogLevel)',
      for (final p in sim.peers)
        'peer=${p.id} host=${p.hostname} ip=${p.ipv4} path=${p.path} proto=${p.protocols.join(",")}',
    ];
    return lines.join('\n');
  }

  @override
  Future<void> setCoreLogLevel(String level) async {
    _coreLogLevel = level;
  }

  @override
  Future<void> dispose() async {
    await _configServerUpdates.close();
    await _events.close();
  }

  NetworkConfig _defaultConfig() => const NetworkConfig(
        instanceName: 'office-mesh',
        hostname: 'chance-desktop',
        networkName: 'EasyTier Home',
        networkSecret: 'correct-horse-battery',
        dhcp: true,
        peerUrls: ['tcp://public.easytier.top:11010'],
        listenerUrls: ['tcp://0.0.0.0:11010', 'udp://0.0.0.0:11010', 'wg://0.0.0.0:11011'],
      );

  List<Peer> _seedPeers() => const [
        Peer(
          id: 'p1',
          hostname: 'nas',
          ipv4: '10.144.0.4',
          path: 'direct',
          latencyMs: 8,
          protocols: ['udp'],
          rxBytes: 12800000,
          txBytes: 4200000,
          natType: 'Full Cone',
          version: '2.6.4',
          canBeExitNode: true,
        ),
        Peer(
          id: 'p2',
          hostname: 'macbook',
          ipv4: '10.144.0.6',
          path: 'direct',
          latencyMs: 14,
          protocols: ['wg'],
          rxBytes: 3400000,
          txBytes: 1900000,
          natType: 'Port Restricted',
          version: '2.6.4',
        ),
        Peer(
          id: 'p3',
          hostname: 'homeserver',
          ipv4: '10.144.0.9',
          path: 'direct',
          latencyMs: 21,
          protocols: ['udp', 'tcp'],
          rxBytes: 850000,
          txBytes: 320000,
          natType: 'Full Cone',
          version: '2.6.4',
          canBeExitNode: true,
        ),
        Peer(
          id: 'p4',
          hostname: 'shenzhen-edge',
          ipv4: '10.144.0.12',
          path: 'relay',
          relayVia: 'nas',
          latencyMs: 58,
          protocols: ['tcp'],
          rxBytes: 420000,
          txBytes: 210000,
          lossRate: 0.02,
          natType: 'Symmetric',
          version: '2.6.4',
        ),
        Peer(
          id: 'p5',
          hostname: 'laptop-old',
          ipv4: '10.144.0.15',
          path: 'direct',
          latencyMs: 9,
          online: true,
          protocols: ['udp'],
          version: '2.6.4',
        ),
        Peer(
          id: 'p6',
          hostname: 'pi-lab',
          ipv4: '10.144.0.18',
          path: 'lost',
          latencyMs: null,
          online: false,
          lastSeen: null,
          version: '2.6.3',
        ),
      ];
}

class _SimInstance {
  _SimInstance(this.instance);

  NetworkInstance instance;
  ConnectionPhase phase = ConnectionPhase.stopped;
  DateTime? connectedAt;
  List<Peer> peers = const [];
  List<TrafficSample> history = const [];
  String? error;

  _SimInstance copyWith({NetworkInstance? instance}) =>
      _SimInstance(instance ?? this.instance)
        ..phase = phase
        ..connectedAt = connectedAt
        ..peers = peers
        ..history = history
        ..error = error;
}
