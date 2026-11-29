import 'package:flutter/material.dart';

import '../../core/i18n/i18n.dart';
import '../../core/models/models.dart';
import '../../core/ui/ui.dart';
import 'config_form.dart';
import 'config_validation.dart';
import 'config_widgets.dart';

/// Advanced: datapath, routing, exit-node client, SOCKS5, and privacy controls.
class AdvancedConfigSection extends StatelessWidget {
  const AdvancedConfigSection({
    super.key,
    required this.form,
    required this.errors,
    required this.enabled,
    required this.onTextChanged,
    required this.onValuesChanged,
  });

  final ConfigForm form;
  final Map<String, String> errors;
  final bool enabled;
  final ValueChanged<String> onTextChanged;
  final ValueChanged<NetworkConfig> onValuesChanged;

  static const _algorithms = <String>[
    '',
    'aes-gcm',
    'aes-256-gcm',
    'chacha20',
    'xor',
  ];

  @override
  Widget build(BuildContext context) {
    final values = form.values;

    Widget toggle({
      required String id,
      required String title,
      required String subtitle,
      required bool value,
      required NetworkConfig Function(bool) apply,
    }) {
      return EtSwitchRow(
        key: Key('config-switch-$id'),
        title: title,
        subtitle: subtitle,
        value: value,
        enabled: enabled,
        onChanged: (next) => onValuesChanged(apply(next)),
      );
    }

    return ConfigStack(
      children: [
        ConfigSubhead(label: I18n.t('Transport')),
        ConfigTwoColumn(
          children: [
            toggle(
              id: 'multi-thread',
              title: I18n.t('Multi-thread'),
              subtitle: I18n.t('Run the data plane on a thread pool.'),
              value: values.multiThread,
              apply: (next) => values.copyWith(multiThread: next),
            ),
            toggle(
              id: 'disable-encryption',
              title: I18n.t('Disable encryption'),
              subtitle: I18n.t('Plaintext transport. Only for closed test labs.'),
              value: values.disableEncryption,
              apply: (next) => values.copyWith(disableEncryption: next),
            ),
            toggle(
              id: 'disable-ipv6',
              title: I18n.t('Disable IPv6'),
              subtitle: I18n.t('Do not assign or route IPv6 addresses.'),
              value: values.disableIpv6,
              apply: (next) => values.copyWith(disableIpv6: next),
            ),
            toggle(
              id: 'use-smoltcp',
              title: I18n.t('Use smoltcp'),
              subtitle: I18n.t('Userspace TCP stack; no kernel driver needed.'),
              value: values.useSmoltcp,
              apply: (next) => values.copyWith(useSmoltcp: next),
            ),
            toggle(
              id: 'no-tun',
              title: I18n.t('No TUN'),
              subtitle: I18n.t('Run without creating a TUN device.'),
              value: values.noTun,
              apply: (next) => values.copyWith(noTun: next),
            ),
            toggle(
              id: 'bind-device',
              title: I18n.t('Bind to device'),
              subtitle: I18n.t('Pin the tunnel to the physical interface.'),
              value: values.bindDevice,
              apply: (next) => values.copyWith(bindDevice: next),
            ),
            toggle(
              id: 'enable-kcp-proxy',
              title: I18n.t('KCP proxy'),
              subtitle: I18n.t('Tunnel TCP flows over KCP for lossy links.'),
              value: values.enableKcpProxy,
              apply: (next) => values.copyWith(enableKcpProxy: next),
            ),
            toggle(
              id: 'enable-quic-proxy',
              title: I18n.t('QUIC proxy'),
              subtitle: I18n.t('Tunnel TCP flows over QUIC streams.'),
              value: values.enableQuicProxy,
              apply: (next) => values.copyWith(enableQuicProxy: next),
            ),
          ],
        ),
        ConfigTwoColumn(
          children: [
            EtTextField(
              key: const Key('config-field-mtu'),
              label: I18n.t('MTU'),
              controller: form.mtu,
              mono: true,
              enabled: enabled,
              keyboardType: TextInputType.number,
              hint: I18n.t('Leave empty for the core default'),
              helper: I18n.t('576–9000. Empty keeps the default.'),
              error: errors[ConfigField.mtu],
              onChanged: (_) => onTextChanged(ConfigField.mtu),
            ),
            EtTextField(
              key: const Key('config-field-dev-name'),
              label: I18n.t('TUN device name'),
              controller: form.devName,
              mono: true,
              enabled: enabled,
              hint: I18n.t('Auto'),
              helper: I18n.t('Optional. Linux allows up to 15 characters.'),
              error: errors[ConfigField.devName],
              onChanged: (_) => onTextChanged(ConfigField.devName),
            ),
          ],
        ),
        ConfigTwoColumn(
          children: [
            EtTextField(
              key: const Key('config-field-socks5-proxy'),
              label: I18n.t('SOCKS5 proxy'),
              controller: form.socks5Proxy,
              mono: true,
              enabled: enabled,
              hint: 'socks5://127.0.0.1:1080',
              helper: I18n.t('Optional. Useful with No TUN when another VPN is active.'),
              error: errors[ConfigField.socks5Proxy],
              onChanged: (_) => onTextChanged(ConfigField.socks5Proxy),
            ),
            DropdownButtonFormField<String>(
              key: const Key('config-field-encryption-algo'),
              initialValue: _algorithms.contains(values.encryptionAlgorithm)
                  ? values.encryptionAlgorithm
                  : '',
              decoration: InputDecoration(
                labelText: I18n.t('Encryption algorithm'),
                border: const OutlineInputBorder(),
                isDense: true,
              ),
              items: [
                for (final algo in _algorithms)
                  DropdownMenuItem<String>(
                    value: algo,
                    child: Text(algo.isEmpty ? I18n.t('Default (aes-gcm)') : algo),
                  ),
              ],
              onChanged: !enabled
                  ? null
                  : (next) => onValuesChanged(
                      values.copyWith(encryptionAlgorithm: next ?? ''),
                    ),
            ),
          ],
        ),
        ConfigSubhead(label: I18n.t('Routing')),
        ConfigTwoColumn(
          children: [
            toggle(
              id: 'latency-first',
              title: I18n.t('Latency first'),
              subtitle: I18n.t('Prefer the fastest path over the highest throughput.'),
              value: values.latencyFirst,
              apply: (next) => values.copyWith(latencyFirst: next),
            ),
            toggle(
              id: 'disable-p2p',
              title: I18n.t('Disable P2P'),
              subtitle: I18n.t('Relay everything through the selected peer.'),
              value: values.disableP2p,
              apply: (next) => values.copyWith(disableP2p: next),
            ),
            toggle(
              id: 'p2p-only',
              title: I18n.t('P2P only'),
              subtitle: I18n.t('Never relay through another peer.'),
              value: values.p2pOnly,
              apply: (next) => values.copyWith(p2pOnly: next),
            ),
            toggle(
              id: 'relay-all-peer-rpc',
              title: I18n.t('Relay all peer RPC'),
              subtitle: I18n.t('Forward peer RPC through this node.'),
              value: values.relayAllPeerRpc,
              apply: (next) => values.copyWith(relayAllPeerRpc: next),
            ),
            toggle(
              id: 'enable-exit-node',
              title: I18n.t('Exit node'),
              subtitle: I18n.t('Offer this node as a default route for peers.'),
              value: values.enableExitNode,
              apply: (next) => values.copyWith(enableExitNode: next),
            ),
          ],
        ),
        ConfigTwoColumn(
          children: [
            EtTextField(
              key: const Key('config-field-exit-nodes'),
              label: I18n.t('Exit nodes'),
              controller: form.exitNodes,
              mono: true,
              enabled: enabled,
              maxLines: 3,
              hint: '10.144.0.4',
              helper: I18n.t('Virtual IPv4 of peers to route 0.0.0.0/0 through.'),
              error: errors[ConfigField.exitNodes],
              onChanged: (_) => onTextChanged(ConfigField.exitNodes),
            ),
            EtTextField(
              key: const Key('config-field-manual-routes'),
              label: I18n.t('Manual routes'),
              controller: form.manualRoutes,
              mono: true,
              enabled: enabled,
              maxLines: 3,
              hint: '192.168.10.0/24',
              helper: I18n.t('Extra CIDRs routed into this mesh, one per line.'),
              error: errors[ConfigField.manualRoutes],
              onChanged: (_) => onTextChanged(ConfigField.manualRoutes),
            ),
          ],
        ),
        ConfigTwoColumn(
          children: [
            EtTextField(
              key: const Key('config-field-mapped-listeners'),
              label: I18n.t('Mapped listeners'),
              controller: form.mappedListeners,
              mono: true,
              enabled: enabled,
              maxLines: 3,
              hint: 'udp://203.0.113.10:11010',
              helper: I18n.t('Public endpoint override for port-mapped peers.'),
              error: errors[ConfigField.mappedListeners],
              onChanged: (_) => onTextChanged(ConfigField.mappedListeners),
            ),
            EtTextField(
              key: const Key('config-field-stun-servers'),
              label: I18n.t('STUN servers'),
              controller: form.stunServers,
              mono: true,
              enabled: enabled,
              maxLines: 3,
              hint: 'stun.easytier.cn:3478',
              helper: I18n.t('Optional custom STUN endpoints, one per line.'),
              onChanged: (_) {},
            ),
          ],
        ),
        ConfigSubhead(label: I18n.t('Privacy & DNS')),
        ConfigTwoColumn(
          children: [
            toggle(
              id: 'enable-private-mode',
              title: I18n.t('Private mode'),
              subtitle: I18n.t('Restrict the instance to peers of this network.'),
              value: values.enablePrivateMode,
              apply: (next) => values.copyWith(enablePrivateMode: next),
            ),
            toggle(
              id: 'enable-magic-dns',
              title: I18n.t('Magic DNS'),
              subtitle: I18n.t('Resolve peer hostnames through the mesh DNS.'),
              value: values.enableMagicDns,
              apply: (next) => values.copyWith(enableMagicDns: next),
            ),
          ],
        ),
      ],
    );
  }
}
