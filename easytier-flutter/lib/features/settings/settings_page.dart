import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/client/android/android_binder_core_client.dart';
import '../../core/client/core_client.dart';
import '../../core/client/daemon/rpc_daemon_core_client.dart';
import '../../core/client/ffi/ffi_core_client.dart';
import '../../core/i18n/i18n.dart';
import '../../core/platform/app_directories.dart';
import '../../core/state/app_preferences.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme.dart';
import '../../core/ui/ui.dart';
import 'logs_page.dart';
import 'settings_widgets.dart';
import 'split_tunneling_page.dart';

const _appVersion = '2.6.4+18';
const _logLevels = ['off', 'warn', 'info', 'debug', 'trace'];

/// Settings — global application preferences, core runtime diagnostics, and
/// version metadata.
///
/// Designed to commercial Material 3 standards (Pixel Settings / Tailscale):
/// quiet section labels without duplicate icon badges, grouped cards with
/// indented dividers, compact inline pill selectors for Theme/Language, and
/// bottom-sheet / menu pickers for Config Server and Log Level. Network-specific
/// actions (like deleting a network profile) live in Config where profiles are
/// managed.
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  Future<String>? _coreVersion;
  Future<String?>? _nativeAppVersion;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _coreVersion ??= AppScope.read(context).client.version();
    _nativeAppVersion ??= AppDirectories.appVersion();
  }

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);

    return EtPage(
      title: I18n.t('Settings'),
      subtitle: I18n.t('Preferences & core runtime'),
      child: EtScrollBody(
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final width =
                  constraints.maxWidth < 720 ? constraints.maxWidth : 720.0;
              return Center(
                child: SizedBox(
                  width: width,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _appearanceGroup(state),
                      const SizedBox(height: EtSpace.x4),
                      _coreGroup(state),
                      if (state.batteryOptimizationExempt != null) ...[
                        const SizedBox(height: EtSpace.x4),
                        _androidVpnGroup(state),
                      ],
                      const SizedBox(height: EtSpace.x4),
                      _aboutGroup(),
                    ],
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _appearanceGroup(AppState state) {
    final reduced = context.etReducedMotion;
    return SettingsGroup(
      title: I18n.t('Appearance'),
      children: [
        SettingsSegmentedRow<ThemeMode>(
          icon: Symbols.palette,
          tone: EtTone.accent,
          title: I18n.t('Theme'),
          value: state.themeMode,
          options: [
            (ThemeMode.dark, I18n.t('Dark')),
            (ThemeMode.light, I18n.t('Light')),
            (ThemeMode.system, I18n.t('System')),
          ],
          onChanged: state.setThemeMode,
        ),
        const SettingsDivider(),
        SettingsSegmentedRow<Locale>(
          icon: Symbols.language,
          tone: EtTone.info,
          title: I18n.t('Language'),
          value: state.locale,
          options: [
            (Locale('en'), I18n.t('English')),
            (Locale('zh'), I18n.t('中文')),
          ],
          onChanged: state.setLocale,
        ),
        const SettingsDivider(),
        SettingsRow(
          icon: Symbols.animation,
          tone: EtTone.tertiary,
          title: I18n.t('Reduced motion'),
          subtitle: I18n.t('System accessibility'),
          trailing: EtBadge(
            label: reduced ? I18n.t('Reduced') : I18n.t('Standard'),
            tone: reduced ? EtTone.info : EtTone.neutral,
          ),
        ),
      ],
    );
  }

  /// Where this build persists network configurations.
  ///
  /// Support needs this without digging through logs: a sandbox that refuses
  /// the file is the difference between "the app lost my network" and "the app
  /// never saved it".
  Widget _storageRow(AppState state) {
    final store = state.client is StorageAwareCoreClient
        ? state.client as StorageAwareCoreClient
        : null;
    final path = store?.configStorePath;
    final warning = state.storageWarning;
    final healthy = warning == null && path != null;
    // A transport that does not use the file store at all (the design-preview
    // mock) is neither healthy nor broken: say so instead of crying "read only".
    final inMemory = store == null;
    final subtitle = healthy
        ? path
        : warning ?? 'Not persisted by this transport';
    return SettingsRow(
      key: const Key('settings-storage-row'),
      icon: Symbols.folder,
      tone: healthy
          ? EtTone.success
          : inMemory
          ? EtTone.neutral
          : EtTone.warn,
      title: I18n.t('Config storage'),
      subtitle: subtitle,
      trailing: healthy
          ? EtBadge(label: I18n.t('Writable'), tone: EtTone.success)
          : inMemory
          ? EtBadge(label: I18n.t('In memory'), tone: EtTone.neutral)
          : EtBadge(label: I18n.t('Read only'), tone: EtTone.warn),
      onTap: () {
        if (path != null) {
          _copyLink(path);
        } else if (warning != null) {
          _copyLink(warning);
        }
      },
    );
  }

  Widget _batteryRow(AppState state) {
    final exempt = state.batteryOptimizationExempt == true;
    return SettingsRow(
      key: const Key('settings-battery-row'),
      icon: Symbols.battery_saver,
      tone: exempt ? EtTone.success : EtTone.warn,
      title: I18n.t('Background keepalive'),
      subtitle: exempt
          ? I18n.t('Battery optimization disabled')
          : I18n.t('Tap to allow unrestricted background activity'),
      trailing: EtBadge(
        label: exempt ? I18n.t('Unrestricted') : I18n.t('Restricted'),
        tone: exempt ? EtTone.success : EtTone.warn,
      ),
      onTap: () {
        if (exempt) {
          AppDirectories.openAppSettings();
        } else {
          state.requestBatteryOptimizationExemption();
        }
      },
    );
  }

  Widget _coreGroup(AppState state) {
    final p = context.et;
    final hasServer = state.configServerUrl.isNotEmpty;
    final isBinder = state.client is AndroidBinderCoreClient;
    final isDaemon = state.client is RpcDaemonCoreClient;
    final canSwitchDesktopMode =
        !kIsWeb &&
        !Platform.isAndroid &&
        (state.client is FfiCoreClient || isDaemon);
    final execSubtitle = isBinder
        ? I18n.t('Isolated :vpn service process (JNI)')
        : isDaemon
        ? '${I18n.t('Daemon RPC')} · ${state.daemonRpcAddress}'
        : I18n.t('In-process FFI tunnel');
    final execBadge = isBinder
        ? I18n.t('Isolated (:vpn)')
        : isDaemon
        ? I18n.t('Daemon RPC')
        : I18n.t('Normal (in-process)');

    return SettingsGroup(
      title: I18n.t('Core & Networking'),
      children: [
        SettingsRow(
          key: const Key('settings-exec-mode-row'),
          icon: Symbols.memory,
          tone: EtTone.success,
          title: I18n.t('Execution mode'),
          subtitle: execSubtitle,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              EtBadge(label: execBadge, tone: EtTone.success),
              if (canSwitchDesktopMode) ...[
                const SizedBox(width: EtSpace.x1),
                Icon(Symbols.chevron_right, size: 18, color: p.text2),
              ],
            ],
          ),
          onTap: canSwitchDesktopMode ? () => _openDaemonSheet(state) : null,
        ),
        const SettingsDivider(),
        SettingsRow(
          key: const Key('settings-config-server-row'),
          icon: Symbols.cloud_sync,
          tone: state.configServerError != null
              ? EtTone.warn
              : state.configServerConnected
              ? EtTone.success
              : EtTone.info,
          title: I18n.t('Config server'),
          subtitle: state.configServerError ??
              (hasServer
                  ? state.configServerUrl
                  : I18n.t('Remote profile sync')),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedSwitcher(
                duration: context.etReducedMotion
                    ? Duration.zero
                    : EtDuration.fast,
                switchInCurve: EtCurves.enter,
                switchOutCurve: EtCurves.exit,
                child: EtBadge(
                  key: ValueKey<bool>(hasServer),
                  label: hasServer ? I18n.t('Configured') : I18n.t('Off'),
                  tone: state.configServerError != null
                      ? EtTone.warn
                      : state.configServerConnected
                      ? EtTone.success
                      : hasServer
                      ? EtTone.accent
                      : EtTone.neutral,
                ),
              ),
              const SizedBox(width: EtSpace.x1),
              Icon(Symbols.chevron_right, size: 18, color: p.text2),
            ],
          ),
          onTap: () => _openConfigServerSheet(state),
        ),
        const SettingsDivider(),
        _storageRow(state),
        const SettingsDivider(),
        MenuAnchor(
          builder: (context, controller, _) => SettingsRow(
            key: const Key('settings-log-level-row'),
            icon: Symbols.terminal,
            tone: EtTone.warn,
            title: I18n.t('Log level'),
            subtitle: I18n.t('Core event verbosity'),
            trailing: SettingsMonoChip(
              text: state.logLevel,
              icon: Symbols.expand_more,
            ),
            onTap: () =>
                controller.isOpen ? controller.close() : controller.open(),
          ),
          menuChildren: [
            for (final level in _logLevels)
              MenuItemButton(
                onPressed: () => state.setLogLevel(level),
                leadingIcon: Icon(
                  state.logLevel == level
                      ? Symbols.check_circle
                      : Symbols.radio_button_unchecked,
                  size: 16,
                  color: state.logLevel == level ? p.accent : p.text2,
                ),
                child: Text(
                  level,
                  style: EtText.mono(size: EtType.bodySm, color: p.text),
                ),
              ),
          ],
        ),
        const SettingsDivider(),
        SettingsRow(
          key: const Key('settings-logs-row'),
          icon: Symbols.receipt_long,
          tone: EtTone.neutral,
          title: I18n.t('Client logs'),
          subtitle: I18n.t('Lifecycle, RPC and config lines'),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListenableBuilder(
                listenable: state.logs,
                builder: (context, _) => EtBadge(
                  label: '${state.logs.entries.length}',
                  tone: EtTone.neutral,
                ),
              ),
              const SizedBox(width: EtSpace.x1),
              Icon(Symbols.chevron_right, size: 18, color: p.text2),
            ],
          ),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const LogsPage()),
          ),
        ),
      ],
    );
  }

  Widget _androidVpnGroup(AppState state) {
    final p = context.et;
    final splitCount = state.splitTunnelPackages.length;
    final splitBadge = switch (state.splitTunnelMode) {
      SplitTunnelMode.all => I18n.t('All'),
      SplitTunnelMode.exclude => '${I18n.t('Exclude')} ($splitCount)',
      SplitTunnelMode.include => '${I18n.t('Only selected')} ($splitCount)',
    };
    final autoTunnelLabel = switch (state.autoTunnelRule) {
      AutoTunnelRule.off => I18n.t('Off'),
      AutoTunnelRule.cellularOnly => I18n.t('Cellular only'),
      AutoTunnelRule.alwaysOn => I18n.t('Always on'),
    };
    return SettingsGroup(
      title: I18n.t('Android VPN & Automation'),
      children: [
        _batteryRow(state),
        const SettingsDivider(),
        SettingsRow(
          key: const Key('settings-split-tunnel-row'),
          icon: Symbols.apps,
          tone: EtTone.info,
          title: I18n.t('Split tunneling'),
          subtitle: I18n.t('Choose which apps use or bypass EasyTier'),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              EtBadge(
                label: splitBadge,
                tone: state.splitTunnelMode == SplitTunnelMode.all
                    ? EtTone.neutral
                    : EtTone.accent,
              ),
              const SizedBox(width: EtSpace.x1),
              Icon(Symbols.chevron_right, size: 18, color: p.text2),
            ],
          ),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => const SplitTunnelingPage(),
            ),
          ),
        ),
        const SettingsDivider(),
        SwitchListTile.adaptive(
          key: const Key('settings-bypass-lan-switch'),
          secondary: const EtIconBadge(icon: Symbols.lan, tone: EtTone.accent),
          title: Text(I18n.t('Bypass local LAN')),
          subtitle: Text(
            I18n.t('Keep local subnets direct when using an exit node'),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: p.text2),
          ),
          value: state.bypassLan,
          onChanged: state.setBypassLan,
        ),
        const SettingsDivider(),
        SwitchListTile.adaptive(
          key: const Key('settings-boot-switch'),
          secondary: const EtIconBadge(
            icon: Symbols.power_settings_new,
            tone: EtTone.success,
          ),
          title: Text(I18n.t('Auto-start on boot')),
          subtitle: Text(
            I18n.t('Restore tunnel after phone reboot or APK update'),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: p.text2),
          ),
          value: state.autoStartOnBoot,
          onChanged: state.setAutoStartOnBoot,
        ),
        const SettingsDivider(),
        MenuAnchor(
          builder: (context, controller, _) => SettingsRow(
            key: const Key('settings-auto-tunnel-row'),
            icon: Symbols.cell_wifi,
            tone: EtTone.tertiary,
            title: I18n.t('Auto-tunnel'),
            subtitle: I18n.t('Automatically connect or pause by network type'),
            trailing: SettingsMonoChip(
              text: autoTunnelLabel,
              icon: Symbols.expand_more,
            ),
            onTap: () =>
                controller.isOpen ? controller.close() : controller.open(),
          ),
          menuChildren: [
            for (final rule in AutoTunnelRule.values)
              MenuItemButton(
                onPressed: () => state.setAutoTunnelRule(rule),
                leadingIcon: Icon(
                  state.autoTunnelRule == rule
                      ? Symbols.check_circle
                      : Symbols.radio_button_unchecked,
                  size: 16,
                  color: state.autoTunnelRule == rule ? p.accent : p.text2,
                ),
                child: Text(
                  switch (rule) {
                    AutoTunnelRule.off => I18n.t('Off'),
                    AutoTunnelRule.cellularOnly => I18n.t('Cellular only'),
                    AutoTunnelRule.alwaysOn => I18n.t('Always on'),
                  },
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _aboutGroup() {
    final p = context.et;
    return SettingsGroup(
      title: I18n.t('About'),
      children: [
        FutureBuilder<String?>(
          future: _nativeAppVersion,
          builder: (context, snapshot) => SettingsRow(
            icon: Symbols.verified_user,
            tone: EtTone.accent,
            title: I18n.t('App version'),
            subtitle: I18n.t('Flutter client'),
            trailing: SettingsMonoChip(text: snapshot.data ?? _appVersion),
          ),
        ),
        const SettingsDivider(),
        FutureBuilder<String>(
          future: _coreVersion,
          builder: (context, snapshot) {
            final version = snapshot.hasError ? 'Unavailable' : snapshot.data;
            return SettingsRow(
              icon: Symbols.build,
              tone: EtTone.tertiary,
              title: I18n.t('Core version'),
              subtitle: I18n.t('Embedded Rust FFI'),
              trailing: SettingsMonoChip(text: version ?? 'Loading…'),
            );
          },
        ),
        const SettingsDivider(),
        SettingsRow(
          icon: Symbols.menu_book,
          tone: EtTone.info,
          title: I18n.t('Documentation'),
          subtitle: 'easytier.cn',
          trailing: Icon(Symbols.content_copy, size: 18, color: p.text2),
          onTap: () => _copyLink('https://easytier.cn'),
        ),
        const SettingsDivider(),
        SettingsRow(
          icon: Symbols.code,
          tone: EtTone.neutral,
          title: I18n.t('Source repository'),
          subtitle: 'github.com/EasyTier/EasyTier',
          trailing: Icon(Symbols.content_copy, size: 18, color: p.text2),
          onTap: () => _copyLink('https://github.com/EasyTier/EasyTier'),
        ),
      ],
    );
  }

  Future<void> _copyLink(String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Copied $url')),
    );
  }

  Future<void> _openConfigServerSheet(AppState state) async {
    final controller = TextEditingController(text: state.configServerUrl);
    final saved = await showEtSheet<String>(
      context: context,
      builder: (sheetContext) {
        final p = sheetContext.et;
        final text = Theme.of(sheetContext).textTheme;
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            EtSpace.x5,
            EtSpace.x2,
            EtSpace.x5,
            EtSpace.x5,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const EtIconBadge(
                    icon: Symbols.cloud_sync,
                    tone: EtTone.info,
                    size: 40,
                  ),
                  const SizedBox(width: EtSpace.x3),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          I18n.t('Config server'),
                          style: text.titleLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: p.text,
                          ),
                        ),
                        Text(
                          I18n.t('Pull managed network profiles from a self-hosted server'),
                          style: text.bodySmall?.copyWith(color: p.text2),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (state.machineId.isNotEmpty) ...[
                const SizedBox(height: EtSpace.x3),
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    I18n.t('Machine ID'),
                    style: text.labelMedium?.copyWith(color: p.text2),
                  ),
                  subtitle: Text(
                    state.machineId,
                    style: EtText.mono(size: EtType.caption, color: p.text),
                  ),
                  trailing: IconButton(
                    icon: const Icon(Symbols.content_copy, size: 18),
                    tooltip: I18n.t('Copy'),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: state.machineId));
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(I18n.t('Machine ID copied'))),
                      );
                    },
                  ),
                ),
              ],
              const SizedBox(height: EtSpace.x3),
              EtTextField(
                key: const Key('settings-config-server-input'),
                label: 'Server URL',
                controller: controller,
                hint: 'https://config.example.com',
                mono: true,
                keyboardType: TextInputType.url,
              ),
              const SizedBox(height: EtSpace.x4),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (state.configServerUrl.isNotEmpty)
                    TextButton(
                      onPressed: () => Navigator.of(sheetContext).pop(''),
                      child: Text(I18n.t('Clear')),
                    ),
                  const SizedBox(width: EtSpace.x2),
                  TextButton(
                    onPressed: () => Navigator.of(sheetContext).pop(),
                    child: Text(I18n.t('Cancel')),
                  ),
                  const SizedBox(width: EtSpace.x2),
                  FilledButton(
                    onPressed: () =>
                        Navigator.of(sheetContext).pop(controller.text.trim()),
                    child: Text(I18n.t('Save')),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
    if (saved != null && mounted) {
      await state.setConfigServerUrl(saved);
    }
  }

  Future<void> _openDaemonSheet(AppState state) async {
    var mode = state.executionMode;
    final controller = TextEditingController(text: state.daemonRpcAddress);
    final result = await showEtSheet<({String mode, String address})>(
      context: context,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) {
          final p = sheetCtx.et;
          final text = Theme.of(sheetCtx).textTheme;
          return Padding(
            padding: const EdgeInsets.fromLTRB(
              EtSpace.x5,
              EtSpace.x2,
              EtSpace.x5,
              EtSpace.x5,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  I18n.t('Execution mode'),
                  style: text.titleLarge?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: EtSpace.x1),
                Text(
                  I18n.t(
                    'Desktop clients can run in-process or connect to an elevated easytier-core --rpc-portal daemon.',
                  ),
                  style: text.bodySmall?.copyWith(color: p.text2),
                ),
                const SizedBox(height: EtSpace.x3),
                SegmentedButton<String>(
                  segments: [
                    ButtonSegment(
                      value: 'in_process',
                      label: Text(I18n.t('In-process')),
                    ),
                    ButtonSegment(
                      value: 'daemon',
                      label: Text(I18n.t('Daemon RPC')),
                    ),
                  ],
                  selected: {mode},
                  onSelectionChanged: (next) =>
                      setSheetState(() => mode = next.first),
                ),
                if (mode == 'daemon') ...[
                  const SizedBox(height: EtSpace.x3),
                  EtTextField(
                    label: I18n.t('Daemon RPC address'),
                    controller: controller,
                    hint: '127.0.0.1:15888',
                    mono: true,
                  ),
                ],
                const SizedBox(height: EtSpace.x4),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.of(sheetCtx).pop(),
                      child: Text(I18n.t('Cancel')),
                    ),
                    const SizedBox(width: EtSpace.x2),
                    FilledButton(
                      onPressed: () => Navigator.of(sheetCtx).pop((
                        mode: mode,
                        address: controller.text.trim(),
                      )),
                      child: Text(I18n.t('Save')),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
    if (result != null && mounted) {
      state.setDesktopExecutionMode(
        result.mode,
        daemonAddress: result.address,
      );
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(I18n.t('Saved. Restart app to apply execution mode.'))),
      );
    }
  }
}
