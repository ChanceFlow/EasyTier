import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/i18n/i18n.dart';
import 'package:flutter/services.dart';

import '../../core/models/models.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme.dart';
import '../../core/ui/ui.dart';
import 'home_widgets.dart';

/// Which story Home is telling right now. Derived once per build so the hero,
/// the banner and the single action can never disagree with each other.
enum _HomeView { stopped, connecting, connected, degraded, error }

/// Home — the one screen that answers "is my network up?".
///
/// Google Material 3: an AppBar page with tonal cards, a status block
/// (signal → state line → large latency metric → supporting text), one M3
/// primary action, then network / traffic / peer summaries. A banner is the
/// only extra block, and only while the network is degraded or failed.
class HomePage extends StatelessWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final active = state.active;
    if (active == null) return _NoNetworkHome(state: state);

    final status = state.status;
    // `isConnecting` is tunnel-scoped. Using the generic `busy` flag here made
    // Home claim "Connecting…" while Config was merely saving or deleting.
    final connecting = state.isConnecting ||
        status.phase == ConnectionPhase.connecting;
    // Only a real tunnel failure earns the error view. `lastError` also carries
    // save/poll problems, so it must not drive this decision (a stale one used
    // to pin Home on "Connection failed" forever).
    final failureMessage = status.error ?? state.connectError;
    final failed = !connecting &&
        (status.phase == ConnectionPhase.error ||
            (!status.phase.isUp && failureMessage != null));
    final view = connecting
        ? _HomeView.connecting
        : failed
            ? _HomeView.error
            : switch (status.phase) {
                ConnectionPhase.connected => _HomeView.connected,
                ConnectionPhase.degraded => _HomeView.degraded,
                _ => _HomeView.stopped,
              };

    final networkName = active.config.networkName;
    final up = status.phase.isUp;
    final latencyMs = up ? status.latencyMs : null;
    final virtualIp =
        (status.virtualIp?.isNotEmpty ?? false) ? status.virtualIp : null;

    final (EtSignalState signalState, String? signalLabel) = switch (view) {
      _HomeView.stopped => (EtSignalState.off, null),
      _HomeView.connecting => (EtSignalState.connecting, null),
      _HomeView.connected => (EtSignalState.connected, null),
      _HomeView.degraded => (EtSignalState.degraded, I18n.t('Degraded — relay only')),
      _HomeView.error => (EtSignalState.disconnected, null),
    };

    final stateLine = switch (view) {
      _HomeView.stopped => I18n.t('Not connected'),
      _HomeView.connecting => I18n.tv(
        'Connecting to {name}…',
        {'name': networkName},
      ),
      _HomeView.connected => I18n.tv(
        'Connected to {name}',
        {'name': networkName},
      ),
      _HomeView.degraded => I18n.tv(
        'Connected to {name} · relay path',
        {'name': networkName},
      ),
      _HomeView.error => I18n.t('Connection failed'),
    };

    final Widget? banner = switch (view) {
      _HomeView.degraded => _degradedBanner(status),
      _HomeView.error => EtBanner(
          tone: EtTone.danger,
          title: I18n.t('Connection failed'),
          message: failureMessage ??
              I18n.t('The core could not start this network.'),
          actions: [
            IconButton(
              key: const Key('home-dismiss-error'),
              icon: const Icon(Symbols.close),
              tooltip: I18n.t('Dismiss'),
              onPressed: () {
                EtHaptics.selection();
                unawaited(state.dismissConnectError());
              },
            ),
          ],
        ),
      _ => null,
    };

    // Exactly one M3 primary action for the whole screen. Filled for "bring it
    // up", tonal for "take it down" — never a second filled button.
    final Widget action = switch (view) {
      // `busy` covers saves/deletes too: a tap would be silently ignored, so
      // the control has to say "not now" instead of looking live.
      _HomeView.stopped => EtPrimaryButton(
          label: I18n.t('Connect'),
          icon: Symbols.cable,
          loading: state.busy,
          onPressed: state.busy
              ? null
              : () {
                  EtHaptics.impact();
                  unawaited(state.connect());
                },
        ),
      // A DHCP start can legitimately wait tens of seconds for a peer to hand
      // out a lease; "Connecting…" must stay abortable. The cancel affordance
      // is a compact text button below the primary action: side by side it
      // overflowed the hero at 320 dp.
      _HomeView.connecting => state.isDisconnecting
          ? EtPrimaryButton(
              label: I18n.t('Disconnecting…'),
              tonal: true,
              loading: true,
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                EtPrimaryButton(label: I18n.t('Connecting…'), loading: true),
                const SizedBox(height: EtSpace.x1),
                TextButton(
                  key: const Key('home-cancel-connect'),
                  onPressed: () {
                    EtHaptics.impact();
                    unawaited(state.cancelConnect());
                  },
                  child: Text(I18n.t('Cancel')),
                ),
              ],
            ),
      _HomeView.error => EtPrimaryButton(
          label: I18n.t('Reconnect'),
          icon: Symbols.refresh,
          loading: state.busy,
          onPressed: state.busy ? null : () => unawaited(state.connect()),
        ),
      _HomeView.connected || _HomeView.degraded => state.isDisconnecting
          ? EtPrimaryButton(
              label: I18n.t('Disconnecting…'),
              tonal: true,
              loading: true,
            )
          : SizedBox(
              height: 48,
              child: OutlinedButton.icon(
                onPressed: () {
                  EtHaptics.impact();
                  unawaited(state.disconnect());
                },
                style: OutlinedButton.styleFrom(
                  shape: const StadiumBorder(),
                  side: BorderSide(
                    color: Theme.of(context)
                        .colorScheme
                        .onSurface
                        .withValues(alpha: 0.22),
                  ),
                  foregroundColor: context.et.text,
                  backgroundColor: Theme.of(
                    context,
                  ).colorScheme.surface.withValues(alpha: 0.16),
                  textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                    fontSize: 15,
                  ),
                ),
                icon: const Icon(Symbols.power_settings_new, size: 18),
                label: Text(I18n.t('Disconnect')),
              ),
            ),
    };

    final trafficEmptyMessage = switch (view) {
      _HomeView.stopped => I18n.t('Traffic starts when you connect.'),
      _HomeView.connecting => I18n.t('Waiting for the tunnel…'),
      _HomeView.error => I18n.t('Traffic stopped.'),
      _ => null,
    };

    final hero = HomeHero(
      signalState: signalState,
      signalLabel: signalLabel,
      latencyMs: latencyMs,
      stateLine: stateLine,
      uptimeLabel:
          up ? '${I18n.t('up')} ${formatUptime(status.uptime)}' : '—',
      action: action,
    );

    final stats = HomeStatsRow(
      up: up,
      onlinePeers: status.onlinePeers,
      peerCount: status.peers.isEmpty ? status.peerCount : status.peers.length,
      routeCount: status.routeCount,
      rxBps: status.rxBps,
      onOpenDevices: () => state.setDestination(EtDestination.devices),
    );

    final networkCard = HomeNetworkCard(
      instanceName: active.config.instanceName,
      networkName: networkName,
      virtualIp: virtualIp,
      up: up,
      onConfigure: () => state.setDestination(EtDestination.config),
      onInspect: () => _showDiagnosticsSheet(context, state),
      onCopyIp: virtualIp == null
          ? null
          : () async {
              EtHaptics.selection();
              await Clipboard.setData(ClipboardData(text: virtualIp));
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('Copied $virtualIp')),
              );
            },
    );

    final peersCard = HomePeersCard(
      peers: up ? status.peers : const [],
      up: up,
      onOpenDevices: () => state.setDestination(EtDestination.devices),
    );

    final Widget? lockdownBanner =
        (state.vpnLockdownEnabled && !up)
            ? EtBanner(
                key: const Key('home-lockdown-banner'),
                tone: EtTone.warn,
                title: I18n.t('VPN lockdown active'),
                message: I18n.t(
                  'Android is blocking traffic without an active VPN. Connect EasyTier or disable "Block connections without VPN" in system VPN settings.',
                ),
              )
            : null;

    final showBatteryTip =
        up &&
        state.batteryOptimizationExempt == false &&
        !state.batteryBannerDismissed;
    final Widget? batteryBanner = showBatteryTip
        ? EtBanner(
            key: const Key('home-battery-banner'),
            tone: EtTone.warn,
            title: I18n.t('Background restriction active'),
            message: I18n.t(
              'Allow unrestricted battery use so the system does not kill the tunnel in the background.',
            ),
            actions: [
              TextButton(
                onPressed: () {
                  EtHaptics.selection();
                  unawaited(state.requestBatteryOptimizationExemption());
                },
                child: Text(I18n.t('Allow background')),
              ),
              IconButton(
                icon: const Icon(Symbols.close),
                tooltip: I18n.t('Dismiss'),
                onPressed: () {
                  EtHaptics.selection();
                  state.dismissBatteryBanner();
                },
              ),
            ],
          )
        : null;

    return EtPage(
      title: I18n.t('Home'),
      subtitle: networkName,
      actions: [
        _NetworkSwitcherAction(
          instanceName: active.config.instanceName,
          onTap: () => _showNetworkSwitcherSheet(context, state),
        ),
      ],
      child: EtScrollBody(
        children: [
          ?banner,
          ?lockdownBanner,
          ?batteryBanner,
          LayoutBuilder(
            builder: (context, constraints) {
              final wide = constraints.maxWidth >= 900;
              final trafficCard = HomeTrafficCard(
                history: status.history,
                rxBps: status.rxBps,
                txBps: status.txBps,
                emptyMessage: trafficEmptyMessage,
                graphHeight: wide ? 180 : 140,
              );

              if (!wide) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    hero,
                    const SizedBox(height: EtSpace.x3),
                    stats,
                    const SizedBox(height: EtSpace.x4),
                    trafficCard,
                    const SizedBox(height: EtSpace.x4),
                    peersCard,
                    const SizedBox(height: EtSpace.x4),
                    networkCard,
                  ],
                );
              }

              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 5,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        hero,
                        const SizedBox(height: EtSpace.x3),
                        stats,
                        const SizedBox(height: EtSpace.x4),
                        networkCard,
                      ],
                    ),
                  ),
                  const SizedBox(width: EtSpace.x6),
                  Expanded(
                    flex: 5,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        trafficCard,
                        const SizedBox(height: EtSpace.x4),
                        peersCard,
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  EtBanner _degradedBanner(InstanceStatus status) {
    final online = status.peers.where((peer) => peer.online).toList();
    final relayOnly =
        online.isNotEmpty && online.every((peer) => peer.path == 'relay');
    return EtBanner(
      tone: EtTone.warn,
      title: relayOnly ? I18n.t('Relay-only path') : I18n.t('Network degraded'),
      message: relayOnly
          ? I18n.t('All online peers are reached through a relay. Direct paths are unavailable right now.')
          : I18n.t('Some peers are unreachable or relayed. Open Devices for the per-peer paths.'),
    );
  }

  Future<void> _showNetworkSwitcherSheet(
    BuildContext context,
    AppState state,
  ) async {
    await showEtSheet<void>(
      context: context,
      builder: (sheetContext) {
        final p = sheetContext.et;
        final text = Theme.of(sheetContext).textTheme;
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            EtSpace.x4,
            EtSpace.x1,
            EtSpace.x4,
            EtSpace.x5,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: EtSpace.x2),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        I18n.t('Network profiles'),
                        style: text.titleLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: p.text,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () {
                        final messenger = ScaffoldMessenger.maybeOf(context);
                        Navigator.of(sheetContext).pop();
                        unawaited(() async {
                          await state.addInstance();
                          final error = state.lastError;
                          if (error == null || state.instances.isNotEmpty) {
                            return;
                          }
                          messenger?.showSnackBar(
                            SnackBar(content: Text(error)),
                          );
                        }());
                      },
                      icon: const Icon(Symbols.add, size: 18),
                      label: Text(I18n.t('New')),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: EtSpace.x2),
              for (final instance in state.instances)
                ListTile(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(EtRadius.lg),
                  ),
                  leading: EtAvatar(
                    name: instance.config.instanceName,
                    size: 38,
                  ),
                  title: Text(
                    instance.config.networkName,
                    style: text.bodyLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: p.text,
                    ),
                  ),
                  subtitle: Text(
                    instance.config.instanceName,
                    style: EtText.mono(size: EtType.caption, color: p.text2),
                  ),
                  trailing: instance.id == state.activeId
                      ? EtBadge(
                          label: I18n.t('Active'),
                          tone: EtTone.success,
                          icon: Symbols.check_circle,
                        )
                      : Icon(Symbols.chevron_right, color: p.text2),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    unawaited(state.selectInstance(instance.id));
                  },
                ),
              const SizedBox(height: EtSpace.x2),
              OutlinedButton.icon(
                onPressed: () {
                  Navigator.of(sheetContext).pop();
                  state.setDestination(EtDestination.config);
                },
                icon: const Icon(Symbols.tune, size: 18),
                label: Text(I18n.t('Edit active configuration')),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _NetworkSwitcherAction extends StatelessWidget {
  const _NetworkSwitcherAction({
    required this.instanceName,
    required this.onTap,
  });

  final String instanceName;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.et;
    return Tooltip(
      message: 'Switch network',
      child: Material(
        color: p.scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(EtRadius.pill),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: EtSpace.x3,
              vertical: 6,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Symbols.lan, size: 15, color: p.accent),
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 112),
                  child: Text(
                    instanceName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: EtText.mono(
                      size: EtType.caption,
                      weight: FontWeight.w500,
                      color: p.text,
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                Icon(Symbols.expand_more, size: 16, color: p.text2),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// No instance at all: the only honest thing to show is the way to create one.
///
/// When the core reports a storage problem (or the last add attempt failed),
/// the reason is shown here instead of a reassuring empty state: an unexplained
/// "No networks yet" while the user just added one is the worst possible copy.
class _NoNetworkHome extends StatelessWidget {
  const _NoNetworkHome({required this.state});

  final AppState state;

  Future<void> _addNetwork(BuildContext context) async {
    await state.addInstance();
    if (!context.mounted) return;
    final error = state.lastError;
    if (state.instances.isNotEmpty) {
      EtHaptics.selection();
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            state.storageWarning == null
                ? 'Network created.'
                : 'Network created for this session only.',
          ),
        ),
      );
      return;
    }
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          error ?? 'Could not create a network on this device.',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final problem = state.storageWarning ?? state.connectError ?? state.lastError;
    return EtPage(
      title: I18n.t('Home'),
      subtitle: 'No network',
      child: EtScrollBody(
        top: EtSpace.x6,
        children: [
          if (problem != null) ...[
            EtBanner(
              tone: EtTone.warn,
              icon: Symbols.warning,
              title: state.storageWarning != null
                  ? 'Configurations are not being saved'
                  : 'Networks could not be loaded',
              message: problem,
            ),
            const SizedBox(height: EtSpace.x4),
          ],
          EtEmptyState(
            icon: Symbols.gpp_bad,
            title: I18n.t('No networks yet'),
            message: problem == null
                ? I18n.t('Add a network to start routing peers.')
                : I18n.t(
                    'Add a network anyway — it will work for this session, '
                    'and the reason above explains what to fix.',
                  ),
            action: EtPrimaryButton(
              label: I18n.t('Add network'),
              icon: Symbols.add,
              expanded: false,
              onPressed: () => unawaited(_addNetwork(context)),
            ),
          ),
        ],
      ),
    );
  }
}

void _showDiagnosticsSheet(BuildContext context, AppState state) {
  showEtSheet<void>(
    context: context,
    builder: (sheetCtx) => _NodeDiagnosticsSheet(state: state),
  );
}

class _NodeDiagnosticsSheet extends StatefulWidget {
  const _NodeDiagnosticsSheet({required this.state});

  final AppState state;

  @override
  State<_NodeDiagnosticsSheet> createState() => _NodeDiagnosticsSheetState();
}

class _NodeDiagnosticsSheetState extends State<_NodeDiagnosticsSheet> {
  String? _routeDump;
  bool _loadingRoute = false;

  Future<void> _loadRouteDump() async {
    setState(() => _loadingRoute = true);
    try {
      final result = await widget.state.dumpRoute();
      if (!mounted) return;
      setState(() {
        _routeDump = result.isEmpty ? '(empty)' : result;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _routeDump = '$error');
    } finally {
      if (mounted) setState(() => _loadingRoute = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final status = state.status;
    final cfg = state.activeConfig;
    final p = context.et;
    final theme = Theme.of(context);

    Widget row(IconData icon, String title, String value, {bool mono = true}) =>
        ListTile(
          dense: true,
          leading: Icon(icon, size: 20),
          title: Text(title),
          trailing: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 196),
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
              style: mono
                  ? EtText.mono(size: EtType.bodySm, color: p.text2)
                  : EtText.ui(size: EtType.bodySm, color: p.text2),
            ),
          ),
        );

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: EtSpace.x6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: EtSpace.x6),
              leading: const EtIconBadge(
                icon: Symbols.monitoring,
                tone: EtTone.info,
                size: 40,
              ),
              title: Text(
                I18n.t('Node diagnostics'),
                style: theme.textTheme.titleLarge,
              ),
              subtitle: Text(
                cfg?.instanceName ?? '—',
                style: EtText.mono(size: EtType.caption, color: p.text2),
              ),
            ),
            const Divider(height: 1),
            row(
              Symbols.fingerprint,
              I18n.t('Peer ID'),
              status.myPeerId.isEmpty ? '—' : status.myPeerId,
            ),
            row(
              Symbols.lan,
              I18n.t('Virtual IP'),
              status.virtualIpCidr ?? '—',
            ),
            row(
              Symbols.public,
              I18n.t('Public IPv4'),
              status.publicIpv4 ?? '—',
            ),
            row(
              Symbols.shield,
              'UDP NAT',
              status.udpNatType ?? '—',
              mono: false,
            ),
            row(
              Symbols.shield,
              'TCP NAT',
              status.tcpNatType ?? '—',
              mono: false,
            ),
            row(
              Symbols.alt_route,
              I18n.t('Exit nodes'),
              (cfg == null || cfg.exitNodes.isEmpty)
                  ? '—'
                  : cfg.exitNodes.join(', '),
            ),
            if (status.listeners.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  EtSpace.x4,
                  EtSpace.x2,
                  EtSpace.x4,
                  EtSpace.x1,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      I18n.t('Listeners'),
                      style: theme.textTheme.labelMedium?.copyWith(color: p.text2),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      status.listeners.join('\n'),
                      style: EtText.mono(size: EtType.caption, color: p.text),
                    ),
                  ],
                ),
              ),
            if (status.coreEvents.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  EtSpace.x4,
                  EtSpace.x2,
                  EtSpace.x4,
                  EtSpace.x1,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      I18n.t('Core events'),
                      style: theme.textTheme.labelMedium?.copyWith(color: p.text2),
                    ),
                    const SizedBox(height: 4),
                    Container(
                      constraints: const BoxConstraints(maxHeight: 120),
                      padding: const EdgeInsets.all(EtSpace.x2),
                      decoration: BoxDecoration(
                        color: p.bg,
                        borderRadius: BorderRadius.circular(EtRadius.sm),
                      ),
                      child: SingleChildScrollView(
                        child: Text(
                          status.coreEvents.reversed.take(10).join('\n'),
                          style: EtText.mono(size: EtType.caption, color: p.text2),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (_routeDump != null)
              Padding(
                padding: const EdgeInsets.all(EtSpace.x4),
                child: Container(
                  padding: const EdgeInsets.all(EtSpace.x3),
                  decoration: BoxDecoration(
                    color: p.bg,
                    borderRadius: BorderRadius.circular(EtRadius.sm),
                  ),
                  child: SelectableText(
                    _routeDump!,
                    style: EtText.mono(size: EtType.caption, color: p.text),
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                EtSpace.x4,
                EtSpace.x3,
                EtSpace.x4,
                0,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const Key('diagnostics-dump-route'),
                      icon: _loadingRoute
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Symbols.route, size: 18),
                      label: Text(I18n.t('Dump route table')),
                      onPressed: (!state.connected || _loadingRoute)
                          ? null
                          : _loadRouteDump,
                    ),
                  ),
                  if (_routeDump != null) ...[
                    const SizedBox(width: EtSpace.x2),
                    IconButton(
                      tooltip: I18n.t('Copy'),
                      icon: const Icon(Symbols.content_copy),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: _routeDump!));
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text(I18n.t('Route table copied'))),
                        );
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
