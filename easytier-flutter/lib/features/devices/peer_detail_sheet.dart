import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n/i18n.dart';
import '../../core/models/models.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme.dart';
import '../../core/ui/ui.dart';
import 'peer_format.dart';
import 'peer_pills.dart';

/// Peer detail: identity, address, path, protocols, traffic counters, NAT,
/// core version, and one-tap Exit Node selection.
Future<void> showPeerDetailSheet(BuildContext context, Peer peer) {
  return showEtSheet<void>(
    context: context,
    builder: (_) => _PeerDetailSheet(peer: peer),
  );
}

Future<void> _copyIp(BuildContext context, Peer peer) async {
  final messenger = ScaffoldMessenger.of(context);
  final navigator = Navigator.of(context);
  EtHaptics.selection();
  await Clipboard.setData(ClipboardData(text: peer.ipv4));
  if (!context.mounted) return;
  navigator.maybePop();
  messenger.showSnackBar(
    SnackBar(content: Text('Copied ${peer.ipv4}')),
  );
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
  final mb = kb / 1024;
  if (mb < 1024) return '${mb.toStringAsFixed(1)} MB';
  final gb = mb / 1024;
  return '${gb.toStringAsFixed(2)} GB';
}

class _PeerDetailSheet extends StatelessWidget {
  const _PeerDetailSheet({required this.peer});

  final Peer peer;

  @override
  Widget build(BuildContext context) {
    final p = context.et;
    final theme = Theme.of(context);
    final state = AppScope.of(context);
    final pathValue = peer.online ? peer.pathLabel : '—';
    final lastSeen = peerLastSeenLabel(peer);
    final cleanIp = peer.ipv4.split('/').first.trim();
    final isSelectedExit =
        cleanIp.isNotEmpty &&
        (state.activeConfig?.exitNodes.contains(cleanIp) ?? false);

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: EtSpace.x6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: EtSpace.x6),
              leading: ExcludeSemantics(
                child: EtAvatar(name: peer.hostname, size: 48),
              ),
              title: Row(
                children: [
                  Flexible(
                    child: Text(
                      peer.hostname,
                      style: theme.textTheme.titleLarge,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (peer.canBeExitNode) ...[
                    const SizedBox(width: EtSpace.x2),
                    EtBadge(label: I18n.t('Exit'), tone: EtTone.info),
                  ],
                ],
              ),
              subtitle: Text(
                peer.ipv4,
                style: EtText.mono(size: EtType.bodySm, color: p.text2),
              ),
              trailing: EtBadge(
                label: peerStatusLabel(peer),
                tone: peer.online ? EtTone.success : EtTone.neutral,
                icon: peer.online
                    ? Symbols.check_circle
                    : Symbols.radio_button_unchecked,
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Symbols.alt_route),
              title: Text(I18n.t('Path')),
              trailing: peer.online && peer.path == 'relay'
                  ? EtBadge(label: peer.pathLabel, tone: EtTone.warn)
                  : Text(
                      pathValue,
                      style: EtText.ui(size: EtType.bodySm, color: p.text),
                    ),
            ),
            if (peer.protocols.isNotEmpty)
              ListTile(
                leading: const Icon(Symbols.cable),
                title: Text(I18n.t('Protocols')),
                trailing: Text(
                  peer.protocols.map((e) => e.toUpperCase()).join(' · '),
                  style: EtText.mono(size: EtType.bodySm, color: p.text),
                ),
              ),
            ListTile(
              leading: const Icon(Symbols.speed),
              title: Text(I18n.t('Latency')),
              trailing: LatencyPill(peer: peer),
            ),
            if (peer.rxBytes > 0 || peer.txBytes > 0)
              ListTile(
                leading: const Icon(Symbols.swap_vert),
                title: Text(I18n.t('Traffic')),
                trailing: Text(
                  '↓ ${_formatBytes(peer.rxBytes)} · ↑ ${_formatBytes(peer.txBytes)}',
                  style: EtText.mono(size: EtType.bodySm, color: p.text2),
                ),
              ),
            if (peer.lossRate > 0)
              ListTile(
                leading: const Icon(Symbols.signal_cellular_alt),
                title: Text(I18n.t('Packet loss')),
                trailing: Text(
                  '${(peer.lossRate * 100).toStringAsFixed(1)}%',
                  style: EtText.mono(size: EtType.bodySm, color: p.warn),
                ),
              ),
            if (peer.natType != null)
              ListTile(
                leading: const Icon(Symbols.shield),
                title: Text(I18n.t('NAT type')),
                trailing: Text(
                  peer.natType!,
                  style: EtText.ui(size: EtType.bodySm, color: p.text2),
                ),
              ),
            if (peer.version.isNotEmpty)
              ListTile(
                leading: const Icon(Symbols.info),
                title: Text(I18n.t('Version')),
                trailing: Text(
                  peer.version,
                  style: EtText.mono(size: EtType.bodySm, color: p.text2),
                ),
              ),
            ListTile(
              leading: const Icon(Symbols.schedule),
              title: Text(I18n.t('Last seen')),
              trailing: Text(
                lastSeen,
                style: EtText.mono(size: EtType.bodySm, color: p.text2),
              ),
            ),
            ListTile(
              leading: const Icon(Symbols.fingerprint),
              title: Text(I18n.t('Peer ID')),
              trailing: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 200),
                child: Text(
                  peer.id,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: EtText.mono(size: EtType.caption, color: p.text2),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                EtSpace.x6,
                EtSpace.x4,
                EtSpace.x6,
                0,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  EtPrimaryButton(
                    label: I18n.t('Copy IP'),
                    icon: Symbols.content_copy,
                    onPressed: () => _copyIp(context, peer),
                  ),
                  if (peer.online && cleanIp.isNotEmpty) ...[
                    const SizedBox(height: EtSpace.x2),
                    OutlinedButton.icon(
                      key: const Key('peer-exit-node-toggle'),
                      icon: Icon(
                        isSelectedExit
                            ? Symbols.remove_circle_outline
                            : Symbols.public,
                        size: 18,
                      ),
                      label: Text(
                        isSelectedExit
                            ? I18n.t('Stop using as exit node')
                            : I18n.t('Use as exit node'),
                      ),
                      onPressed: state.busy
                          ? null
                          : () async {
                              final navigator = Navigator.of(context);
                              final messenger = ScaffoldMessenger.of(context);
                              EtHaptics.selection();
                              final ok = await state.toggleExitNode(cleanIp);
                              if (!context.mounted) return;
                              navigator.maybePop();
                              if (ok) {
                                messenger.showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      isSelectedExit
                                          ? I18n.t('Exit node cleared')
                                          : '${I18n.t('Exit node set to')} $cleanIp',
                                    ),
                                  ),
                                );
                              }
                            },
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
