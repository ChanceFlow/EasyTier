import 'dart:convert';

import 'package:easytier_flutter/core/client/android/android_binder_core_client.dart';
import 'package:easytier_flutter/core/state/app_preferences.dart';
import 'package:easytier_flutter/core/state/app_state.dart';
import 'package:easytier_flutter/core/vpn/vpn_controller.dart';
import 'package:easytier_flutter/core/vpn/vpn_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AndroidBinderCoreClient over AIDL bridge MethodChannel', () {
    const channel = MethodChannel('com.kkrainbow.easytier/vpn_service');
    late List<MethodCall> calls;
    late String nextStatusJson;
    late List<Map<String, Object?>> storedInstances;
    late bool configServerConnected;

    setUp(() {
      calls = <MethodCall>[];
      configServerConnected = false;
      storedInstances = <Map<String, Object?>>[
        <String, Object?>{
          'id': 'inst-1',
          'config': <String, Object?>{
            'instanceName': 'redmi',
            'hostname': 'redmi',
            'networkName': 'mynet',
            'dhcp': false,
            'virtualIpv4': '10.144.0.10',
            'networkLength': 24,
          },
          'enabled': false,
          'source': 'user',
        },
      ];
      nextStatusJson = jsonEncode(<String, Object?>{
        'phase': 'stopped',
        'rxBps': 0,
        'txBps': 0,
        'uptimeMs': 0,
        'history': <Object?>[],
      });

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'init':
            return jsonEncode(<String, Object?>{
              'path': '/data/user/0/app/files/easytier/easytier_flutter.json',
              'warning': null,
            });
          case 'listInstances':
            return jsonEncode(storedInstances);
          case 'saveConfig':
            final args = call.arguments as Map;
            final id = (args['instanceId'] as String?) ?? 'inst-new';
            final cfg = jsonDecode(args['configJson'] as String) as Map<String, Object?>;
            storedInstances = [
              <String, Object?>{'id': id, 'config': cfg, 'enabled': false, 'source': 'user'},
            ];
            return jsonEncode(<String, Object?>{'id': id, 'warning': null});
          case 'connectInstance':
            nextStatusJson = jsonEncode(<String, Object?>{
              'phase': 'connecting',
              'isConnecting': true,
              'rxBps': 0,
              'txBps': 0,
              'uptimeMs': 0,
              'history': <Object?>[],
            });
            return null;
          case 'cancelConnect':
          case 'disconnect':
            nextStatusJson = jsonEncode(<String, Object?>{
              'phase': 'stopped',
              'rxBps': 0,
              'txBps': 0,
              'uptimeMs': 0,
              'history': <Object?>[],
            });
            return null;
          case 'collectStatus':
            return nextStatusJson;
          case 'getCoreVersion':
            return '2.6.4-jni';
          case 'startConfigServer':
            configServerConnected = true;
            return null;
          case 'stopConfigServer':
            configServerConnected = false;
            return null;
          case 'isConfigServerConnected':
            return configServerConnected;
          case 'dumpRoute':
            return 'route-table-line';
          case 'setCoreLogLevel':
          case 'updateVpnOptions':
            return null;
        }
        return null;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('AppState connects, cancels, and decodes :vpn snapshots without TunFdCapable', () async {
      final client = AndroidBinderCoreClient();
      final vpnService = FakeVpnService();
      final state = AppState(
        client: client,
        vpn: VpnController(service: vpnService),
        pollInterval: null,
      );
      addTearDown(state.dispose);

      await state.bootstrap();
      expect(client.configStorePath, contains('easytier_flutter.json'));
      expect(state.instances, hasLength(1));
      expect(await client.version(), '2.6.4-jni');

      await state.setBypassLan(true);
      await state.setSplitTunnel(
        mode: SplitTunnelMode.exclude,
        packages: const ['com.bank.app'],
      );
      await state.connect();

      // Consent was requested, but Dart never called VpnService.start (`:vpn` owns TUN).
      expect(vpnService.prepareCalls, 1);
      expect(vpnService.startCalls, 0);
      expect(state.isConnecting, isTrue);

      final connectCall = calls.lastWhere((c) => c.method == 'connectInstance');
      final opts = jsonDecode((connectCall.arguments as Map)['vpnOptionsJson'] as String)
          as Map<String, dynamic>;
      expect(opts['splitTunnelMode'], 'exclude');
      expect(opts['splitTunnelPackages'], ['com.bank.app']);

      // Simulate `:vpn` finishing DHCP + TUN attach and pushing live traffic.
      nextStatusJson = jsonEncode(<String, Object?>{
        'phase': 'connected',
        'rxBps': 4096,
        'txBps': 2048,
        'uptimeMs': 12000,
        'history': <Object?>[
          <String, Object?>{'atMs': 1700000000000, 'rxBps': 4096, 'txBps': 2048},
        ],
        'rawRunningInfo': <String, Object?>{
          'running': true,
          'my_node_info': <String, Object?>{
            'peer_id': 7,
            'virtual_ipv4': <String, Object?>{
              'address': <String, Object?>{'addr': (10 << 24) | (144 << 16) | 10},
              'network_length': 24,
            },
            'stun_info': <String, Object?>{'udp_nat_type': 3},
          },
          'peer_route_pairs': <Object?>[],
        },
      });
      await state.refresh();
      expect(state.connected, isTrue);
      expect(state.status.virtualIp, '10.144.0.10');
      expect(state.status.rxBps, 4096);
      expect(state.status.uptime, const Duration(seconds: 12));
      expect(state.status.udpNatType, 'Full Cone');

      expect(await state.dumpRoute(), 'route-table-line');

      await state.setConfigServerUrl('https://config.easytier.cn');
      expect(state.configServerConnected, isTrue);

      await state.disconnect();
      expect(state.connected, isFalse);
      expect(calls.any((c) => c.method == 'disconnect'), isTrue);
    });
  });
}
