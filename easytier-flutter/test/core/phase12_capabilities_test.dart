import 'dart:async';
import 'dart:io';

import 'package:easytier_flutter/core/client/core_client.dart';
import 'package:easytier_flutter/core/ui/et_shell.dart';
import 'package:easytier_flutter/core/client/ffi/ffi_core_client.dart';
import 'package:easytier_flutter/core/client/mock_core_client.dart';
import 'package:easytier_flutter/core/config/canonical_toml.dart';
import 'package:easytier_flutter/core/models/models.dart';
import 'package:easytier_flutter/core/platform/app_directories.dart';
import 'package:easytier_flutter/core/state/app_preferences.dart';
import 'package:easytier_flutter/core/state/app_state.dart';
import 'package:easytier_flutter/core/vpn/vpn_controller.dart';
import 'package:easytier_flutter/core/vpn/vpn_service.dart';
import 'package:easytier_flutter/features/devices/peer_detail_sheet.dart';
import 'package:easytier_flutter/features/home/home_widgets.dart';
import 'package:easytier_flutter/features/settings/split_tunneling_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_app.dart';

class _AutoTunnelClient implements CoreClient, TunFdCapable {
  _AutoTunnelClient(this.config);

  NetworkConfig config;
  final _events = StreamController<NetworkEvent>.broadcast();
  bool running = false;
  int runCalls = 0;
  int stopCalls = 0;

  @override
  Future<void> init() async {}

  @override
  Future<List<NetworkInstance>> listInstances() async => [
    NetworkInstance(id: 'inst-1', config: config, enabled: running),
  ];

  @override
  Future<String> runInstance(NetworkConfig cfg) async {
    runCalls++;
    running = true;
    return 'inst-1';
  }

  @override
  Future<void> stopInstance(String id) async {
    stopCalls++;
    running = false;
  }

  @override
  Future<void> deleteInstance(String id) async {}

  @override
  Future<void> saveConfig(NetworkConfig cfg, {String? instanceId}) async {
    config = cfg;
  }

  @override
  Future<NetworkConfig?> getConfig(String id) async => config;

  @override
  Future<String?> validateConfig(NetworkConfig cfg) async => null;

  @override
  Future<InstanceStatus> collectStatus(String id) async => running
      ? const InstanceStatus(
          instanceId: 'inst-1',
          phase: ConnectionPhase.connected,
          virtualIp: '10.144.0.10',
          virtualIpPrefixLength: 24,
        )
      : const InstanceStatus(
          instanceId: 'inst-1',
          phase: ConnectionPhase.stopped,
        );

  @override
  Future<String> version() async => '2.6.4-test';

  @override
  Stream<NetworkEvent> get events => _events.stream;

  @override
  Future<void> setTunFd(String instanceId, int fd) async {}

  @override
  Future<void> dispose() async => _events.close();
}

void main() {
  setUpAll(loadEtFonts);

  group('AppPreferences persistence', () {
    test('FileAppPreferencesStore persists across AppState restarts', () async {
      final dir = await Directory.systemTemp.createTemp('et_prefs_test_');
      addTearDown(() => dir.delete(recursive: true));

      final store1 = FileAppPreferencesStore(directory: dir.path);
      final client1 = MockCoreClient(startDelay: Duration.zero);
      final state1 = AppState(
        client: client1,
        pollInterval: null,
        preferencesStore: store1,
      );
      await state1.bootstrap();

      expect(state1.machineId, isNotEmpty);
      final generatedMachineId = state1.machineId;

      state1.setThemeMode(ThemeMode.light);
      state1.setLocale(const Locale('zh'));
      state1.setLogLevel('debug');
      await state1.setConfigServerUrl('https://config.example.com');
      await state1.setAutoStartOnBoot(true);
      await state1.setAutoTunnelRule(AutoTunnelRule.cellularOnly);
      await state1.setBypassLan(false);
      await state1.setSplitTunnel(
        mode: SplitTunnelMode.exclude,
        packages: const ['com.bank.app'],
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      state1.dispose();

      // Reopen with a brand-new AppState reading the same directory.
      final store2 = FileAppPreferencesStore(directory: dir.path);
      final client2 = MockCoreClient(startDelay: Duration.zero);
      final state2 = AppState(
        client: client2,
        pollInterval: null,
        preferencesStore: store2,
      );
      addTearDown(state2.dispose);
      await state2.bootstrap();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(state2.machineId, generatedMachineId);
      expect(state2.themeMode, ThemeMode.light);
      expect(state2.locale.languageCode, 'zh');
      expect(state2.logLevel, 'debug');
      expect(state2.configServerUrl, 'https://config.example.com');
      expect(state2.configServerConnected, isTrue);
      expect(state2.autoStartOnBoot, isTrue);
      expect(state2.autoTunnelRule, AutoTunnelRule.cellularOnly);
      expect(state2.bypassLan, isFalse);
      expect(state2.splitTunnelMode, SplitTunnelMode.exclude);
      expect(state2.splitTunnelPackages, ['com.bank.app']);
    });
  });

  group('canonical_toml extended fields', () {
    test('round-trips exit_nodes, routes, socks5_proxy, stun, mapped_listeners and flags', () {
      const config = NetworkConfig(
        instanceName: 'redmi',
        hostname: 'redmi',
        networkName: 'mynet',
        networkSecret: 'secret',
        dhcp: false,
        virtualIpv4: '10.144.0.10',
        networkLength: 24,
        exitNodes: ['10.144.0.4'],
        manualRoutes: ['192.168.50.0/24'],
        socks5Proxy: 'socks5://127.0.0.1:1080',
        mappedListeners: ['udp://203.0.113.5:11010'],
        stunServers: ['stun.easytier.cn:3478'],
        encryptionAlgorithm: 'chacha20',
        enableKcpProxy: true,
        enableQuicProxy: true,
      );

      final toml = encodeConfigToml(config, instanceId: 'id-1');
      final parsed = parseConfigToml(toml, base: const NetworkConfig(
        instanceName: '',
        hostname: '',
        networkName: '',
      ));

      expect(parsed.ok, isTrue);
      expect(parsed.unsupported, isEmpty);
      expect(parsed.config!.exitNodes, ['10.144.0.4']);
      expect(parsed.config!.manualRoutes, ['192.168.50.0/24']);
      expect(parsed.config!.socks5Proxy, 'socks5://127.0.0.1:1080');
      expect(parsed.config!.mappedListeners, ['udp://203.0.113.5:11010']);
      expect(parsed.config!.stunServers, ['stun.easytier.cn:3478']);
      expect(parsed.config!.encryptionAlgorithm, 'chacha20');
      expect(parsed.config!.enableKcpProxy, isTrue);
      expect(parsed.config!.enableQuicProxy, isTrue);
    });
  });

  group('Exit Node, Split Tunneling, and LAN bypass VpnRequest building', () {
    test('buildVpnRequest emits 0.0.0.0/0 only for exitNodes, not enableExitNode', () {
      const serverConfig = NetworkConfig(
        instanceName: 'server',
        hostname: 'server',
        networkName: 'mynet',
        dhcp: false,
        virtualIpv4: '10.144.0.4',
        enableExitNode: true,
      );
      const clientConfig = NetworkConfig(
        instanceName: 'phone',
        hostname: 'phone',
        networkName: 'mynet',
        dhcp: false,
        virtualIpv4: '10.144.0.10',
        exitNodes: ['10.144.0.4'],
        manualRoutes: ['192.168.88.0/24'],
      );
      const status = InstanceStatus(
        instanceId: 'inst-1',
        phase: ConnectionPhase.connected,
        virtualIp: '10.144.0.10',
        virtualIpPrefixLength: 24,
      );

      final serverReq = AppState.buildVpnRequest(serverConfig, status);
      expect(serverReq.routes, isNot(contains('0.0.0.0/0')));

      final clientReq = AppState.buildVpnRequest(
        clientConfig,
        status,
        bypassLan: true,
        splitMode: 'include',
        splitPackages: const ['com.termux'],
      );
      expect(clientReq.routes, containsAll(['0.0.0.0/0', '10.144.0.0/24', '192.168.88.0/24']));
      expect(clientReq.bypassLan, isTrue);
      expect(clientReq.splitMode, 'include');
      expect(clientReq.allowedApplications, ['com.termux']);
      expect(clientReq.disallowedApplications, isEmpty);
    });
  });

  group('FfiCoreClient diagnostic fields decoding', () {
    test('decodes STUN NAT, public IPv4, listeners, peer protocols, traffic, and loss', () {
      final client = FfiCoreClient();
      final status = client.statusFromRunningInfo(
        'inst-1',
        const NetworkConfig(
          instanceName: 'redmi',
          hostname: 'redmi',
          networkName: 'mynet',
        ),
        <String, dynamic>{
          'running': true,
          'events': ['started', 'peer_added nas'],
          'my_node_info': {
            'peer_id': 42,
            'virtual_ipv4': {
              'address': {'addr': (10 << 24) | (144 << 16) | 10},
              'network_length': 24,
            },
            'stun_info': {
              'udp_nat_type': 3,
              'tcp_nat_type': 5,
              'public_ip': ['203.0.113.10'],
            },
            'listeners': [
              {'url': 'udp://0.0.0.0:11010'},
              'tcp://0.0.0.0:11010',
            ],
          },
          'peer_route_pairs': [
            {
              'route': {
                'peer_id': 99,
                'hostname': 'nas',
                'ipv4_addr': {
                  'address': {'addr': (10 << 24) | (144 << 16) | 4},
                  'network_length': 24,
                },
                'cost': 1,
                'next_hop_peer_id': 99,
                'proxy_cidrs': ['0.0.0.0/0', '192.168.1.0/24'],
                'stun_info': {'udp_nat_type': 3},
                'version': '2.6.4',
              },
              'peer': {
                'peer_id': 99,
                'conns': [
                  {
                    'is_closed': false,
                    'loss_rate': 0.015,
                    'tunnel': {'tunnel_type': 'wg'},
                    'stats': {'latency_us': 9000, 'rx_bytes': 4096, 'tx_bytes': 2048},
                  },
                ],
              },
            },
          ],
        },
      );

      expect(status.myPeerId, '42');
      expect(status.udpNatType, 'Full Cone');
      expect(status.tcpNatType, 'Port Restricted');
      expect(status.publicIpv4, '203.0.113.10');
      expect(status.listeners, ['udp://0.0.0.0:11010', 'tcp://0.0.0.0:11010']);
      expect(status.coreEvents, ['started', 'peer_added nas']);

      expect(status.peers, hasLength(1));
      final nas = status.peers.first;
      expect(nas.protocols, ['wg']);
      expect(nas.rxBytes, 4096);
      expect(nas.txBytes, 2048);
      expect(nas.lossRate, closeTo(0.015, 0.0001));
      expect(nas.natType, 'Full Cone');
      expect(nas.version, '2.6.4');
      expect(nas.canBeExitNode, isTrue);
    });
  });

  group('Auto-tunnel rule & user override', () {
    test('cellularOnly connects on cellular, disconnects on Wi-Fi, and respects manual stop', () async {
      final client = _AutoTunnelClient(
        const NetworkConfig(
          instanceName: 'redmi',
          hostname: 'redmi',
          networkName: 'mynet',
          dhcp: false,
          virtualIpv4: '10.144.0.10',
        ),
      );
      final vpnService = FakeVpnService();
      final state = AppState(
        client: client,
        vpn: VpnController(service: vpnService),
        pollInterval: null,
        virtualIpPollInterval: const Duration(milliseconds: 10),
      );
      addTearDown(state.dispose);

      await state.bootstrap();
      await state.setAutoTunnelRule(AutoTunnelRule.cellularOnly);

      vpnService.emitNetworkChanged(transport: 'cellular');
      for (var i = 0; i < 15 && !state.connected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      expect(state.connected, isTrue);

      // Manual disconnect pauses auto-tunnel on cellular until network changes.
      await state.disconnect();
      expect(state.connected, isFalse);

      vpnService.emitNetworkChanged(transport: 'cellular');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(state.connected, isFalse);

      // Moving to Wi-Fi clears the manual pause, so returning to cellular auto-connects.
      vpnService.emitNetworkChanged(transport: 'wifi');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      vpnService.emitNetworkChanged(transport: 'cellular');
      for (var i = 0; i < 15 && !state.connected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      expect(state.connected, isTrue);

      // Moving back to Wi-Fi disconnects automatically.
      vpnService.emitNetworkChanged(transport: 'wifi');
      for (var i = 0; i < 15 && state.connected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      expect(state.connected, isFalse);
    });
  });

  group('UI integrations: Lockdown banner, SplitTunnelingPage, Peer exit node', () {
    testWidgets('Home shows VPN lockdown warning when Android lockdown blocks traffic', (tester) async {
      final state = await pumpPhoneApp(tester, connect: false);
      state.vpnLockdownEnabled = true;
      await state.setBypassLan(false);
      await pumpFrames(tester);

      expect(find.byKey(const Key('home-lockdown-banner')), findsOneWidget);
    });

    testWidgets('SplitTunnelingPage switches mode, filters apps, and saves selection', (tester) async {
      final state = AppState(
        client: MockCoreClient(startDelay: Duration.zero),
        pollInterval: null,
      );
      addTearDown(state.dispose);
      await state.bootstrap();

      await tester.pumpWidget(
        AppScope(
          state: state,
          child: MaterialApp(
            home: SplitTunnelingPage(
              appsLoader: () async => const [
                InstalledAppInfo(packageName: 'com.termux', label: 'Termux', isSystem: false),
                InstalledAppInfo(packageName: 'com.android.settings', label: 'Settings', isSystem: true),
              ],
            ),
          ),
        ),
      );
      await pumpFrames(tester);

      expect(find.text('All apps use the tunnel'), findsOneWidget);
      await tester.tap(find.text('Exclude'));
      await pumpFrames(tester);

      expect(find.text('Termux'), findsOneWidget);
      expect(find.text('Settings'), findsNothing);

      await tester.tap(find.text('Termux'));
      await pumpFrames(tester);
      expect(state.splitTunnelMode, SplitTunnelMode.exclude);
      expect(state.splitTunnelPackages, ['com.termux']);
    });

    testWidgets('PeerDetailSheet displays deep metrics and toggles exit node', (tester) async {
      final state = await pumpPhoneApp(tester);
      final nas = state.status.peers.first;

      unawaited(
        showPeerDetailSheet(
          tester.element(find.byType(Scaffold).first),
          nas,
        ),
      );
      await pumpFrames(tester, frames: 12);

      expect(find.text('UDP'), findsOneWidget);
      expect(find.text('Full Cone'), findsOneWidget);
      expect(find.text('Use as exit node'), findsOneWidget);

      await tester.tap(find.byKey(const Key('peer-exit-node-toggle')));
      await pumpFrames(tester, frames: 12);

      expect(state.activeConfig?.exitNodes, ['10.144.0.4']);
    });

    testWidgets('Node diagnostics sheet shows NAT info and dumps route table', (tester) async {
      await pumpPhoneApp(tester);
      final instanceRow = find.descendant(
        of: find.byType(HomeNetworkCard),
        matching: find.text('office-mesh'),
      );
      await tester.ensureVisible(instanceRow);
      await pumpFrames(tester);
      await tester.tap(instanceRow);
      await pumpFrames(tester, frames: 12);

      expect(find.text('Node diagnostics'), findsOneWidget);
      expect(find.text('203.0.113.42'), findsOneWidget);
      expect(find.text('Port Restricted'), findsOneWidget);

      await tester.tap(find.byKey(const Key('diagnostics-dump-route')));
      await pumpFrames(tester, frames: 12);
      expect(find.textContaining('peer=p1 host=nas'), findsOneWidget);
    });

    testWidgets('Settings Android VPN & Automation group toggles bypassLan, boot, and auto-tunnel', (tester) async {
      final state = await pumpPhoneApp(tester);
      state.batteryOptimizationExempt = false;
      await state.setBypassLan(true);
      await openDestination(tester, EtDestination.settings);

      // Force rebuild with Android battery status set.
      await state.setAutoStartOnBoot(false);
      await pumpFrames(tester);

      expect(find.text('Android VPN & Automation'), findsOneWidget);
      final splitRow = find.byKey(const Key('settings-split-tunnel-row'));
      await tester.ensureVisible(splitRow);
      await pumpFrames(tester);
      expect(splitRow, findsOneWidget);

      final lanSwitch = find.byKey(const Key('settings-bypass-lan-switch'));
      await tester.ensureVisible(lanSwitch);
      await pumpFrames(tester);
      await tester.tap(lanSwitch);
      await pumpFrames(tester);
      expect(state.bypassLan, isFalse);

      final bootSwitch = find.byKey(const Key('settings-boot-switch'));
      await tester.ensureVisible(bootSwitch);
      await pumpFrames(tester);
      await tester.tap(bootSwitch);
      await pumpFrames(tester);
      expect(state.autoStartOnBoot, isTrue);

      final autoRow = find.byKey(const Key('settings-auto-tunnel-row'));
      await tester.ensureVisible(autoRow);
      await pumpFrames(tester);
      await tester.tap(autoRow);
      await pumpFrames(tester, frames: 12);
      await tester.tap(find.text('Cellular only').last);
      await pumpFrames(tester, frames: 12);
      expect(state.autoTunnelRule, AutoTunnelRule.cellularOnly);
    });
  });
}
