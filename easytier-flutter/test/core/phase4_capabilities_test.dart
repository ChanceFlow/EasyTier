import 'dart:io';

import 'package:easytier_flutter/core/client/core_client.dart';
import 'package:easytier_flutter/core/client/daemon/rpc_daemon_core_client.dart';
import 'package:easytier_flutter/core/client/mock_core_client.dart';
import 'package:easytier_flutter/core/models/models.dart';
import 'package:easytier_flutter/core/state/app_preferences.dart';
import 'package:easytier_flutter/core/state/app_state.dart';
import 'package:easytier_flutter/core/vpn/vpn_request_builder.dart';
import 'package:easytier_flutter/features/config/source_editor_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_app.dart';

class _CoreParserMockClient extends MockCoreClient implements TomlParserCapable {
  _CoreParserMockClient() : super(startDelay: Duration.zero);

  int parseCalls = 0;

  @override
  Future<({String? instanceId, NetworkConfig config})> parseTomlToConfig(
    String toml,
  ) async {
    parseCalls++;
    return (
      instanceId: 'core-parsed-id',
      config: const NetworkConfig(
        instanceName: 'core-parsed',
        hostname: 'linux-host',
        networkName: 'core-net',
        dhcp: false,
        virtualIpv4: '10.144.0.42',
        networkLength: 24,
        exitNodes: ['10.144.0.1'],
      ),
    );
  }
}

void main() {
  setUpAll(loadEtFonts);

  group('RpcDaemonCoreClient', () {
    test('converts UUIDs to/from protobuf {part1..part4} faithfully', () {
      const uuid = '12345678-9abc-4def-8012-3456789abcde';
      final pb = RpcDaemonCoreClient.pbUuidFromString(uuid);
      expect(pb['part1'], 0x12345678);
      expect(pb['part2'], 0x9abc4def);
      expect(pb['part3'], 0x80123456);
      expect(pb['part4'], 0x789abcde);
      expect(RpcDaemonCoreClient.uuidFromPb(pb), uuid);
    });

    test('lists, starts, polls, dumps routes, and stops via daemon RPC invoker', () async {
      final rpcCalls = <String>[];
      const uuid = '00000001-0002-0003-0004-000000000005';
      final pbUuid = RpcDaemonCoreClient.pbUuidFromString(uuid);

      final client = RpcDaemonCoreClient(
        rpcAddress: '127.0.0.1:15888',
        rpcInvoker: (addr, service, method, payload) async {
          rpcCalls.add('$service.$method');
          if (service == 'api.manage.WebClientService') {
            switch (method) {
              case 'list_network_instance':
                return {
                  'inst_ids': [pbUuid],
                };
              case 'list_network_instance_meta':
                return {
                  'metas': [
                    {
                      'inst_id': pbUuid,
                      'instance_name': 'daemon-net',
                      'network_name': 'office',
                    },
                  ],
                };
              case 'get_network_instance_config':
                return {
                  'config': {
                    'hostname': 'arch-pc',
                    'network_name': 'office',
                    'dhcp': false,
                    'virtual_ipv4': '10.144.0.9',
                    'network_length': 24,
                  },
                };
              case 'run_network_instance':
                return {'inst_id': pbUuid};
              case 'collect_network_info':
                return {
                  'info': {
                    'map': {
                      uuid: {
                        'running': true,
                        'my_node_info': {
                          'peer_id': 11,
                          'virtual_ipv4': {
                            'address': {'addr': (10 << 24) | (144 << 16) | 9},
                            'network_length': 24,
                          },
                        },
                        'peer_route_pairs': <Object?>[],
                      },
                    },
                  },
                };
              case 'validate_config':
              case 'delete_network_instance':
                return <String, dynamic>{};
            }
          }
          if (service == 'api.instance.PeerManageRpcService' &&
              method == 'dump_route') {
            return {'result': '10.144.0.0/24 via direct'};
          }
          return <String, dynamic>{};
        },
      );

      await client.init();
      final list = await client.listInstances();
      expect(list, hasLength(1));
      expect(list.first.id, uuid);
      expect(list.first.source, 'daemon');
      expect(list.first.config.virtualIpv4, '10.144.0.9');

      final status = await client.collectStatus(uuid);
      expect(status.phase, ConnectionPhase.connected);
      expect(status.virtualIp, '10.144.0.9');

      expect(await client.dumpRoute(uuid), '10.144.0.0/24 via direct');
      await client.setCoreLogLevel('debug');
      await client.stopInstance(uuid);
      expect(rpcCalls, contains('api.logger.LoggerRpcService.set_logger_config'));
      expect(rpcCalls, contains('api.manage.WebClientService.delete_network_instance'));
    });
  });

  group('Desktop executionMode persistence & VpnRequestBuilder', () {
    test('persists executionMode and daemonRpcAddress across restarts', () async {
      final dir = await Directory.systemTemp.createTemp('et_daemon_pref_');
      addTearDown(() => dir.delete(recursive: true));

      final state1 = AppState(
        client: MockCoreClient(startDelay: Duration.zero),
        pollInterval: null,
        preferencesStore: FileAppPreferencesStore(directory: dir.path),
      );
      await state1.bootstrap();
      state1.setDesktopExecutionMode('daemon', daemonAddress: '127.0.0.1:19999');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      state1.dispose();

      final state2 = AppState(
        client: MockCoreClient(startDelay: Duration.zero),
        pollInterval: null,
        preferencesStore: FileAppPreferencesStore(directory: dir.path),
      );
      addTearDown(state2.dispose);
      await state2.bootstrap();
      expect(state2.executionMode, 'daemon');
      expect(state2.daemonRpcAddress, '127.0.0.1:19999');
    });

    test('VpnRequestBuilder normalizes CIDRs and compares requests', () {
      expect(VpnRequestBuilder.normalizeIpv4Cidr('10.144.0.19/24'), '10.144.0.0/24');
      final a = VpnRequestBuilder.build(
        const NetworkConfig(
          instanceName: 'n1',
          hostname: 'h',
          networkName: 'net',
          dhcp: false,
          virtualIpv4: '10.144.0.5',
        ),
        const InstanceStatus(
          instanceId: 'i1',
          phase: ConnectionPhase.connected,
          virtualIp: '10.144.0.5',
          virtualIpPrefixLength: 24,
        ),
      );
      expect(VpnRequestBuilder.equals(a, a), isTrue);
    });
  });

  group('Core TOML parser fallback & Deep Link import flow', () {
    testWidgets('SourceEditorPage uses TomlParserCapable when local parser rejects syntax', (tester) async {
      final client = _CoreParserMockClient();
      final state = AppState(client: client, pollInterval: null);
      addTearDown(state.dispose);
      await state.bootstrap();

      await tester.pumpWidget(
        AppScope(
          state: state,
          child: const MaterialApp(
            home: SourceEditorPage(
              initial: NetworkConfig(
                instanceName: 'old',
                hostname: 'old',
                networkName: 'old',
              ),
              instanceId: 'id-1',
              initialSource: 'rpc_portal = "0.0.0.0:15888"\ninstance_name = "core-parsed"\n',
            ),
          ),
        ),
      );
      await pumpFrames(tester);

      expect(find.text('Use core parser'), findsOneWidget);
      await tester.tap(find.text('Use core parser'));
      await pumpFrames(tester, frames: 12);

      expect(client.parseCalls, 1);
      expect(find.text('Valid TOML'), findsOneWidget);
    });
  });
}
