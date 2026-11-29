import 'dart:async';

import 'package:flutter/material.dart';

import '../client/core_client.dart';
import '../i18n/i18n.dart';
import '../models/models.dart';
import '../platform/app_directories.dart';
import '../ui/et_shell.dart';
import '../vpn/vpn_controller.dart';
import '../vpn/vpn_service.dart';
import 'app_preferences.dart';
import 'log_bus.dart';

/// App-wide state. One notifier owns the selected instance, the live status and
/// the event feed; screens read it through [AppScope] and call its methods.
///
/// Built on `ChangeNotifier` (Flutter SDK only): the app has exactly one global
/// store, and a state-management dependency would not pay for itself.
///
/// When a [VpnController] is supplied (Android), connect() orchestrates the two
/// halves of a tunnel in the only order that works:
///   core instance starts → address known → `VpnService.establish()` → fd is
///   borrowed by the core.
/// Losing the system VPN slot (`onRevoke`) tears down the core instance too, so
/// the UI can never keep claiming "connected" while nothing carries traffic.
class AppState extends ChangeNotifier {
  AppState({
    required this.client,
    this.pollInterval = const Duration(seconds: 1),
    this.backgroundPollInterval = const Duration(seconds: 5),
    this.virtualIpPollInterval = const Duration(milliseconds: 250),
    this.staticVirtualIpTimeout = const Duration(seconds: 8),
    this.dhcpVirtualIpTimeout = const Duration(seconds: 25),
    VpnController? vpn,
    AppPreferencesStore? preferencesStore,
  }) : vpnController = vpn,
       _prefsStore = preferencesStore ?? MemoryAppPreferencesStore() {
    final controller = vpnController;
    if (controller != null) _wireVpn(controller);
  }

  final CoreClient client;

  /// Status polling cadence in foreground; `null` disables polling (tests).
  final Duration? pollInterval;

  /// Throttled polling cadence while the Flutter UI is in background.
  final Duration backgroundPollInterval;

  /// Cadence while waiting for the core to report its virtual IP after start.
  final Duration virtualIpPollInterval;

  /// Maximum wait for static IP startup before failing Android VPN attach.
  final Duration staticVirtualIpTimeout;

  /// Maximum wait for DHCP lease assignment before failing Android VPN attach.
  final Duration dhcpVirtualIpTimeout;

  /// Android data plane, or `null` on platforms without a VpnService.
  final VpnController? vpnController;
  final AppPreferencesStore _prefsStore;

  final List<NetworkEvent> events = [];

  List<NetworkInstance> instances = const [];
  String? activeId;
  InstanceStatus status = InstanceStatus.stopped;
  EtDestination destination = EtDestination.home;
  ThemeMode themeMode = ThemeMode.system;
  Locale locale = const Locale('en');
  String configServerUrl = '';
  String machineId = '';
  String logLevel = 'info';
  bool autoStartOnBoot = false;
  AutoTunnelRule autoTunnelRule = AutoTunnelRule.off;
  bool bypassLan = true;
  SplitTunnelMode splitTunnelMode = SplitTunnelMode.all;
  List<String> splitTunnelPackages = const <String>[];

  bool configServerConnected = false;
  String? configServerError;
  bool vpnAlwaysOn = false;
  bool vpnLockdownEnabled = false;
  NetworkTransportKind networkTransport = NetworkTransportKind.none;

  bool initialized = false;
  bool busy = false;
  String? lastError;
  int _unseenEvents = 0;

  /// Client-side lifecycle log shown in Settings → Client logs.
  final LogBus logs = LogBus();
  bool _polling = false;
  bool _bootstrapping = false;
  bool _resuming = false;
  bool _inForeground = true;
  bool _autoTunnelPausedByUser = false;
  int _expectedSelfStops = 0;
  bool _reconcilingVpn = false;
  bool _disposed = false;
  int _connectGeneration = 0;
  String? _vpnInstanceId;
  String? _pendingVpnInstanceId;
  VpnRequest? _activeVpnRequest;
  Completer<void>? _virtualIpSignal;
  Timer? _pollTimer;
  StreamSubscription<NetworkEvent>? _eventSub;
  StreamSubscription<VpnTileAction>? _vpnTileSub;
  StreamSubscription<String?>? _vpnRestoreSub;
  StreamSubscription<String?>? _vpnNetworkSub;
  StreamSubscription<void>? _configServerSub;
  StreamSubscription<void>? _vpnStateSub;

  NetworkInstance? get active {
    for (final instance in instances) {
      if (instance.id == activeId) return instance;
    }
    return null;
  }

  NetworkConfig? get activeConfig => active?.config;

  bool get connected => status.phase.isUp;

  /// Events arrived since the Activity tab was last visited; drives the shell
  /// badge and is cleared when the user opens Activity (commercial behaviour).
  int get unseenEvents => _unseenEvents;

  Future<void> bootstrap() async {
    if (initialized || _bootstrapping || _disposed) return;
    _bootstrapping = true;
    try {
      _log(LogLevel.info, 'app', 'Client starting');
      await _loadPreferences();
      await client.init();
      if (_disposed) return;
      _log(LogLevel.info, 'app', 'Transport: ${client.runtimeType}');
      _eventSub = client.events.listen(_onEvent);
      final cfgCapable = client is ConfigServerCapable
          ? client as ConfigServerCapable
          : null;
      if (cfgCapable != null) {
        _configServerSub = cfgCapable.configServerUpdates.listen((_) {
          unawaited(_onConfigServerUpdated());
        });
      }
      if (client is VpnOptionsAwareCoreClient) {
        final vpnAware = client as VpnOptionsAwareCoreClient;
        await vpnAware.updateVpnOptions(
          bypassLan: bypassLan,
          splitTunnelMode: splitTunnelMode.wireName,
          splitTunnelPackages: splitTunnelPackages,
        );
        _vpnStateSub = vpnAware.stateUpdates.listen((_) {
          unawaited(refresh());
        });
      }
      _syncStorageWarning();
      instances = await client.listInstances();
      await refreshBatteryOptimization(notify: false);
      await _reconcileNativeVpn();
      _reconcileActiveId();
      if (instances.isNotEmpty) {
        await refresh();
      }
      if (client is DiagnosticsCapable) {
        unawaited(
          (client as DiagnosticsCapable)
              .setCoreLogLevel(logLevel)
              .catchError((_) {}),
        );
      }
      if (configServerUrl.isNotEmpty) {
        unawaited(_applyConfigServer(configServerUrl));
      }
      if (_disposed) return;
      initialized = true;
      _log(
        LogLevel.info,
        'app',
        'Ready · ${instances.length} network${instances.length == 1 ? '' : 's'} configured',
      );
      final store = _storageAware;
      if (store != null) {
        final path = store.configStorePath;
        final warning = store.storageWarning;
        _log(
          warning == null ? LogLevel.info : LogLevel.warn,
          'config',
          warning == null
              ? 'Config store: ${path ?? 'unknown'}'
              : 'Config store problem: $warning',
        );
      }
      _notify();
      _restartPollTimer();
      final vpn = vpnController;
      if (vpn != null) {
        final pendingRestore = await vpn.consumePendingRestore();
        if (pendingRestore != null) {
          unawaited(_handleRestoreRequest(pendingRestore));
        }
        unawaited(vpn.consumeTileAction());
      }
    } finally {
      _bootstrapping = false;
    }
  }

  Future<void> _loadPreferences() async {
    var prefs = await _prefsStore.load();
    var mutated = false;
    if (prefs.machineId.isEmpty) {
      prefs = prefs.copyWith(machineId: AppPreferences.generateMachineId());
      mutated = true;
    }
    themeMode = prefs.themeMode;
    locale = Locale(prefs.localeCode);
    I18n.locale = locale;
    logLevel = prefs.logLevel;
    configServerUrl = prefs.configServerUrl;
    machineId = prefs.machineId;
    autoStartOnBoot = prefs.autoStartOnBoot;
    autoTunnelRule = prefs.autoTunnelRule;
    bypassLan = prefs.bypassLan;
    splitTunnelMode = prefs.splitTunnelMode;
    splitTunnelPackages = prefs.splitTunnelPackages;
    if (prefs.activeInstanceId != null && prefs.activeInstanceId!.isNotEmpty) {
      activeId = prefs.activeInstanceId;
    }
    if (mutated) {
      await _prefsStore.save(prefs);
    }
    unawaited(AppDirectories.setAutoStartOnBoot(autoStartOnBoot));
  }

  void _savePreferences() {
    unawaited(
      _prefsStore.save(
        AppPreferences(
          themeMode: themeMode,
          localeCode: locale.languageCode == 'zh' ? 'zh' : 'en',
          logLevel: logLevel,
          configServerUrl: configServerUrl,
          machineId: machineId,
          activeInstanceId: activeId,
          autoStartOnBoot: autoStartOnBoot,
          autoTunnelRule: autoTunnelRule,
          bypassLan: bypassLan,
          splitTunnelMode: splitTunnelMode,
          splitTunnelPackages: splitTunnelPackages,
        ),
      ),
    );
  }

  void _restartPollTimer() {
    _pollTimer?.cancel();
    _pollTimer = null;
    final foregroundInterval = pollInterval;
    if (foregroundInterval == null) return;
    final effective = _inForeground ? foregroundInterval : backgroundPollInterval;
    _pollTimer = Timer.periodic(effective, (_) => refresh());
  }

  /// Throttles status polling when the UI moves to background to save battery.
  void setAppForeground(bool foreground) {
    if (_disposed || _inForeground == foreground) return;
    _inForeground = foreground;
    _restartPollTimer();
    if (foreground) {
      unawaited(onAppResumed());
    }
  }

  /// Storage capability of the current transport, or `null` when it does not
  /// persist configurations at all (mock transport).
  StorageAwareCoreClient? get _storageAware {
    final Object transport = client;
    return transport is StorageAwareCoreClient ? transport : null;
  }

  /// Human-readable storage problem (not writable, last save failed), or
  /// `null`. The Home empty state and Config surface it instead of leaving the
  /// user with an unexplained "no networks".
  String? storageWarning;

  /// Why the last *tunnel start* failed, or `null`.
  ///
  /// Deliberately separate from [lastError]: [lastError] also carries save and
  /// status-polling problems, and Home must not claim "Connection failed"
  /// because a configuration write or a single poll hiccup went wrong.
  String? connectError;

  /// True while a tunnel start is in flight (Home shows "Connecting…").
  bool get isConnecting => _connecting || status.phase == ConnectionPhase.connecting;
  bool _connecting = false;

  /// True only while a teardown is in flight (Home shows "Disconnecting…").
  bool get isDisconnecting => _disconnecting;
  bool _disconnecting = false;

  /// Whether Android exempts this app from battery optimization (Doze/OEM
  /// background restrictions), or `null` on platforms without that concept.
  bool? batteryOptimizationExempt;

  /// Whether the user dismissed the in-app battery-restriction tip for this
  /// session.
  bool batteryBannerDismissed = false;

  Future<void> refreshBatteryOptimization({bool notify = true}) async {
    final exempt = await AppDirectories.isIgnoringBatteryOptimizations();
    if (_disposed || exempt == batteryOptimizationExempt) return;
    batteryOptimizationExempt = exempt;
    if (exempt == true) batteryBannerDismissed = false;
    if (notify) _notify();
  }

  Future<void> requestBatteryOptimizationExemption() async {
    await AppDirectories.requestIgnoreBatteryOptimizations();
    await refreshBatteryOptimization();
  }

  void dismissBatteryBanner() {
    if (batteryBannerDismissed) return;
    batteryBannerDismissed = true;
    _notify();
  }

  void _syncStorageWarning() {
    final warning = _storageAware?.storageWarning;
    if (warning == null) {
      if (storageWarning != null) {
        storageWarning = null;
        _log(LogLevel.info, 'config', 'Configuration storage recovered');
      }
      return;
    }
    if (storageWarning != warning) {
      storageWarning = warning;
      _log(LogLevel.warn, 'config', 'Configuration storage: $warning');
    }
  }

  /// Reloads the instance list from the transport and repairs [activeId].
  ///
  /// Screens call this after any operation that can create or remove an
  /// instance, so Home can never keep claiming "no networks" while the core
  /// already has a saved one.
  Future<void> reloadInstances() async {
    try {
      instances = await client.listInstances();
    } catch (error) {
      lastError = _describeError(error);
      _log(LogLevel.error, 'config', 'Loading networks failed: $error');
    }
    _reconcileActiveId();
    _syncStorageWarning();
    _notify();
  }

  void _reconcileActiveId({String? preferredId}) {
    if (instances.isEmpty) {
      activeId = null;
      return;
    }
    if (preferredId != null &&
        instances.any((instance) => instance.id == preferredId)) {
      activeId = preferredId;
      return;
    }
    final current = activeId;
    if (current == null || !instances.any((instance) => instance.id == current)) {
      final running = instances.where((instance) => instance.enabled);
      activeId = running.isNotEmpty ? running.first.id : instances.first.id;
    }
  }

  /// Synchronizes the native VPN service with the Rust core instances.
  ///
  /// Handles all three mismatches that otherwise cause "VPN icon stuck on" or
  /// "UI shows disconnected while tunnel is running":
  ///  1. Both native VPN and core instance are running → selects that running
  ///     instance, hydrates [VpnController.tunnel], and records `_vpnInstanceId`.
  ///  2. Native VPN is running without a core instance → stops the orphaned VPN.
  ///  3. Core instance (requiring TUN) is running without native VPN → stops
  ///     the orphaned core instance so it cannot stay alive behind a dead TUN.
  Future<void> _reconcileNativeVpn() async {
    final controller = vpnController;
    if (controller == null || busy) return;
    if (client is VpnOptionsAwareCoreClient) {
      // Dedicated `:vpn` process owns TUN & core together; just read status
      // for Always-on / Lockdown banners and select any running instance.
      try {
        final native = await controller.status();
        vpnAlwaysOn = native.isAlwaysOn;
        vpnLockdownEnabled = native.isLockdownEnabled;
        final running = instances.where((instance) => instance.enabled);
        if (running.isNotEmpty) {
          _reconcileActiveId(preferredId: running.first.id);
        }
      } catch (_) {}
      return;
    }
    try {
      final native = await controller.refresh();
      vpnAlwaysOn = native.isAlwaysOn;
      vpnLockdownEnabled = native.isLockdownEnabled;
      final runningInstances =
          instances.where((instance) => instance.enabled).toList();

      if (native.running && runningInstances.isNotEmpty) {
        final matched = runningInstances.firstWhere(
          (instance) =>
              native.instanceId != null && instance.id == native.instanceId,
          orElse: () => runningInstances.first,
        );
        _reconcileActiveId(preferredId: matched.id);
        _vpnInstanceId = matched.id;
        _activeVpnRequest ??= VpnRequest(
          ipv4Cidr: native.ipv4Cidr ?? '',
          ipv6Cidr: native.ipv6Cidr,
          routes: native.routes,
          dns: native.dns,
          mtu: native.mtu > 0 ? native.mtu : (matched.config.mtu ?? 1300),
          session: matched.config.networkName,
          instanceId: matched.id,
          bypassLan: bypassLan,
          splitMode: splitTunnelMode.wireName,
          disallowedApplications: splitTunnelMode == SplitTunnelMode.exclude
              ? splitTunnelPackages
              : const <String>[],
          allowedApplications: splitTunnelMode == SplitTunnelMode.include
              ? splitTunnelPackages
              : const <String>[],
        );
        _log(
          LogLevel.info,
          'tunnel',
          'System VPN tunnel synced · '
              '${native.ipv4Cidr ?? matched.config.instanceName}',
        );
        return;
      }

      if (native.running && runningInstances.isEmpty) {
        _log(
          LogLevel.warn,
          'tunnel',
          'Stopping an orphaned system VPN tunnel '
          '(${native.ipv4Cidr ?? 'unknown address'})',
        );
        _vpnInstanceId = null;
        _pendingVpnInstanceId = null;
        _activeVpnRequest = null;
        await _disconnectVpnQuietly(controller);
        return;
      }

      if (!native.running && runningInstances.isNotEmpty && client is TunFdCapable) {
        var stoppedAny = false;
        for (final instance in runningInstances) {
          if (instance.config.noTun) continue;
          _log(
            LogLevel.warn,
            'tunnel',
            'Stopping core instance "${instance.config.instanceName}" without an active Android VPN',
          );
          try {
            await client.stopInstance(instance.id);
            stoppedAny = true;
          } catch (_) {}
        }
        if (stoppedAny) {
          _vpnInstanceId = null;
          _pendingVpnInstanceId = null;
          _activeVpnRequest = null;
          instances = await client.listInstances();
          _reconcileActiveId();
          if (activeId != null) {
            status = InstanceStatus(
              instanceId: activeId!,
              phase: ConnectionPhase.stopped,
            );
          }
        }
      }
    } catch (error) {
      _log(LogLevel.warn, 'tunnel', 'VPN reconciliation failed: $error');
    }
  }

  /// Re-syncs native VPN, core instances, and battery status when the user
  /// returns to the app after locking the screen or switching apps.
  Future<void> onAppResumed() async {
    if (!initialized || _disposed || _resuming) return;
    _resuming = true;
    try {
      await refreshBatteryOptimization();
      final transportRaw = await AppDirectories.getNetworkTransport();
      if (transportRaw != null) {
        networkTransport = NetworkTransportKind.fromWire(transportRaw);
      }
      await reloadInstances();
      await _reconcileNativeVpn();
      if (activeId != null && !busy) {
        await refresh();
      }
      final vpn = vpnController;
      if (vpn != null) {
        final pendingRestore = await vpn.consumePendingRestore();
        if (pendingRestore != null) {
          await _handleRestoreRequest(pendingRestore);
        }
        await vpn.consumeTileAction();
      }
    } finally {
      _resuming = false;
    }
  }

  Future<void> refresh() async {
    final id = activeId;
    if (_disposed || id == null || _polling) return;
    _polling = true;
    try {
      final collected = await client.collectStatus(id);
      if (_disposed || activeId != id) return;
      status = collected;
      if (client is VpnOptionsAwareCoreClient) {
        connectError = collected.phase == ConnectionPhase.error
            ? collected.error
            : null;
      }
      if (client is ConfigServerCapable) {
        configServerConnected =
            (client as ConfigServerCapable).isConfigServerConnected();
      }
      _notify();

      final vpn = vpnController;
      if (vpn != null && !busy) {
        if (client is VpnOptionsAwareCoreClient) {
          final native = await vpn.status();
          if (_disposed || activeId != id || busy) return;
          vpnAlwaysOn = native.isAlwaysOn;
          vpnLockdownEnabled = native.isLockdownEnabled;
          return;
        }
        final native = await vpn.refresh();
        if (_disposed || activeId != id || busy) return;
        vpnAlwaysOn = native.isAlwaysOn;
        vpnLockdownEnabled = native.isLockdownEnabled;
        final config = activeConfig;
        final expectsTun =
            config != null && !config.noTun && client is TunFdCapable;

        if (native.running &&
            !status.phase.isUp &&
            status.phase != ConnectionPhase.connecting &&
            (native.instanceId == null || native.instanceId == id)) {
          _log(
            LogLevel.warn,
            'tunnel',
            'Core stopped while Android VPN was active; closing orphaned tunnel',
          );
          _vpnInstanceId = null;
          _pendingVpnInstanceId = null;
          _activeVpnRequest = null;
          await _disconnectVpnQuietly(vpn);
          return;
        }

        if (status.phase.isUp && expectsTun && !native.running) {
          _log(
            LogLevel.warn,
            'tunnel',
            'Android VPN disappeared while core was up; tearing down core',
          );
          if (_vpnInstanceId != null || status.phase.isUp) {
            await _onVpnStopped(vpn.lastStopReason ?? VpnStopReason.destroy);
          }
          return;
        }

        if (status.phase.isUp && native.running) {
          _vpnInstanceId ??= id;
          unawaited(
            vpn.updateNotification(
              rxBps: status.rxBps,
              txBps: status.txBps,
              connected: true,
            ),
          );
          await _reconcileVpnIfNeeded(id);
        }
      }
    } catch (error) {
      // A failed poll is a transport hiccup, not a tunnel failure: record it
      // for diagnostics only, and never override the phase the core reported.
      final message = error.toString();
      if (message != _lastRefreshError) {
        _lastRefreshError = message;
        _log(LogLevel.warn, 'status', 'Status refresh failed: $error');
      }
    } finally {
      _polling = false;
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  String? _lastRefreshError;

  /// Writes a client log line, gated by the Settings → Log level preference.
  void _log(LogLevel level, String source, String message) {
    final enabled = switch (logLevel) {
      'off' => false,
      'error' => level.index >= LogLevel.error.index,
      'warn' => level.index >= LogLevel.warn.index,
      'info' => level.index >= LogLevel.info.index,
      _ => true, // debug, trace
    };
    if (!enabled) return;
    logs.add(level, source, message);
  }

  Future<void> toggleConnection() async {
    if (busy) return;
    if (status.phase.isUp) return disconnect();
    return connect();
  }

  Future<void> connect({bool userInitiated = true}) async {
    if (busy) return;
    if (userInitiated) _autoTunnelPausedByUser = false;
    var instance = active;
    if (instance == null) {
      // Self-heal: a network saved while the list was stale (or added by a
      // previous engine) must not dead-end on "Connect does nothing".
      await reloadInstances();
      instance = active;
    }
    if (instance == null) {
      final message = storageWarning == null
          ? 'No network is configured yet.'
          : '$storageWarning';
      connectError = message;
      _log(LogLevel.warn, 'tunnel', message);
      _notify();
      return;
    }
    final generation = ++_connectGeneration;
    final config = instance.config;
    busy = true;
    _connecting = true;
    lastError = null;
    connectError = null;
    _log(
      LogLevel.info,
      'tunnel',
      'Connecting to ${config.networkName} (${config.instanceName})',
    );
    notifyListeners();
    String? startedId;
    try {
      if (_needsVpnConsent(config)) {
        final granted = await vpnController!.prepare();
        if (!granted) {
          throw StateError(
            vpnController!.lastError ?? 'VPN permission was declined.',
          );
        }
        if (generation != _connectGeneration) return;
      }

      if (client is VpnOptionsAwareCoreClient) {
        await (client as VpnOptionsAwareCoreClient).updateVpnOptions(
          bypassLan: bypassLan,
          splitTunnelMode: splitTunnelMode.wireName,
          splitTunnelPackages: splitTunnelPackages,
        );
      }

      final previousVpnId = _vpnInstanceId;
      if (previousVpnId != null && previousVpnId != instance.id) {
        final vpn = vpnController;
        if (vpn != null && vpn.isConnected) {
          await _disconnectVpnQuietly(vpn);
        }
        try {
          await client.stopInstance(previousVpnId);
        } catch (_) {}
        _vpnInstanceId = null;
        _activeVpnRequest = null;
      }
      _expectedSelfStops = 0;

      startedId = await client.runInstance(config);
      if (generation != _connectGeneration) {
        try {
          await client.stopInstance(startedId);
        } catch (_) {}
        return;
      }
      activeId = startedId;
      await refresh();
      await _attachVpnIfNeeded(startedId, config, generation: generation);
      if (generation != _connectGeneration) return;
      await refresh();
      if (status.phase.isUp) {
        _log(LogLevel.info, 'tunnel', 'Connected · ${status.peers.length} peers');
      } else if (client is VpnOptionsAwareCoreClient) {
        _log(LogLevel.info, 'tunnel', 'Tunnel starting in :vpn service');
      }
    } catch (error) {
      final message = _describeError(error);
      lastError = message;
      connectError = message;
      _log(LogLevel.error, 'tunnel', 'Connect failed: $message');
      await _cleanupFailedConnect(startedId);
      if (generation == _connectGeneration) {
        status = InstanceStatus(
          instanceId: startedId ?? activeId ?? '',
          phase: ConnectionPhase.error,
          error: message,
        );
      }
    } finally {
      busy = false;
      _connecting = false;
      _notify();
    }
  }

  /// Trims the `Bad state: ` / `CoreClientException: ` prefix the Dart
  /// exception wrappers add, so the banner shows the sentence that matters.
  static String _describeError(Object error) {
    final raw = error is StateError
        ? error.message
        : error is Exception
        ? error.toString()
        : error.toString();
    return raw
        .replaceFirst('Bad state: ', '')
        .replaceFirst('CoreClientException: ', '')
        .trim();
  }

  /// Aborts an in-flight tunnel start.
  ///
  /// The start sequence can legitimately take tens of seconds (a DHCP lease is
  /// only handed out once peers answer), so "Connecting…" must not be a dead
  /// end: cancelling bumps the generation, which makes every pending await
  /// bail out and the half-started instance get stopped.
  Future<void> cancelConnect() async {
    if (!_connecting && status.phase != ConnectionPhase.connecting) return;
    _log(LogLevel.info, 'tunnel', 'Connection attempt cancelled');
    _connectGeneration++;
    _completeVirtualIpSignal();
    final id = activeId;
    _connecting = false;
    _disconnecting = true;
    _notify();
    try {
      if (client is VpnOptionsAwareCoreClient) {
        await (client as VpnOptionsAwareCoreClient).cancelConnect();
      } else {
        final vpn = vpnController;
        if (vpn != null && vpn.isConnected) {
          await _disconnectVpnQuietly(vpn);
        }
        _vpnInstanceId = null;
        _pendingVpnInstanceId = null;
        _activeVpnRequest = null;
        if (id != null) await client.stopInstance(id);
      }
      status = InstanceStatus(instanceId: id ?? '', phase: ConnectionPhase.stopped);
      connectError = null;
    } catch (error) {
      lastError = _describeError(error);
      _log(LogLevel.warn, 'tunnel', 'Cancel failed: $error');
    } finally {
      busy = false;
      _disconnecting = false;
      _notify();
    }
  }

  /// Acknowledges the current tunnel failure.
  ///
  /// The error can live on either the status snapshot (`status.error`, reported
  /// by the core) or on [connectError] (the client-side start sequence), so a
  /// dismissal has to clear both — otherwise the banner would come straight
  /// back from the snapshot it was rendered from. A core instance that is still
  /// running while errored is stopped as well, so the very next poll cannot
  /// resurrect the same banner a second later.
  Future<void> dismissConnectError() async {
    final hadError = connectError != null ||
        status.phase == ConnectionPhase.error ||
        status.error != null;
    if (!hadError) return;
    final id = activeId;
    final stopInstance =
        id != null && (status.phase == ConnectionPhase.error || status.error != null);
    connectError = null;
    lastError = null;
    status = InstanceStatus(
      instanceId: status.instanceId,
      phase: ConnectionPhase.stopped,
    );
    _notify();
    if (!stopInstance) return;
    try {
      await client.stopInstance(id);
    } catch (error) {
      _log(LogLevel.warn, 'tunnel', 'Stopping the failed instance: $error');
      return;
    }
    await refresh();
  }

  Future<void> disconnect({bool userInitiated = true}) async {
    final id = activeId;
    if (id == null || busy) return;
    if (userInitiated) _autoTunnelPausedByUser = true;
    _connectGeneration++;
    _completeVirtualIpSignal();
    busy = true;
    _disconnecting = true;
    lastError = null;
    _log(LogLevel.info, 'tunnel', 'Disconnecting');
    _notify();
    try {
      final vpn = vpnController;
      if (vpn != null && vpn.isConnected) {
        await _disconnectVpnQuietly(vpn);
      }
      // The tunnel belongs to the instance that opened it, which is not
      // necessarily the active profile (the user can switch profiles while a
      // tunnel is up). Stop both so no orphan instance keeps running.
      final tunnelInstance = _vpnInstanceId;
      _vpnInstanceId = null;
      _pendingVpnInstanceId = null;
      _activeVpnRequest = null;
      await client.stopInstance(id);
      if (tunnelInstance != null && tunnelInstance != id) {
        await client.stopInstance(tunnelInstance);
      }
      connectError = null;
      await refresh();
      _log(LogLevel.info, 'tunnel', 'Disconnected');
    } catch (error) {
      lastError = _describeError(error);
      _log(LogLevel.error, 'tunnel', 'Disconnect failed: $error');
    } finally {
      busy = false;
      _disconnecting = false;
      _notify();
    }
  }

  Future<void> selectInstance(String id) async {
    if (activeId == id) return;
    final previousId = activeId;
    final wasLive = status.phase.isUp ||
        (vpnController?.isConnected ?? false) ||
        _connecting;
    _connectGeneration++;
    _completeVirtualIpSignal();
    // Switching profiles while a tunnel is up would leave the old instance
    // running in the core with the system VPN still attached to it, while the
    // UI claims the new profile is simply "not connected". Tear it down first.
    if (wasLive && previousId != null) {
      _log(LogLevel.info, 'profiles', 'Stopping $previousId before switching');
      busy = true;
      _connecting = false;
      try {
        final vpn = vpnController;
        if (vpn != null && vpn.isConnected) {
          await _disconnectVpnQuietly(vpn);
        }
        _vpnInstanceId = null;
        _pendingVpnInstanceId = null;
        _activeVpnRequest = null;
        await client.stopInstance(previousId);
      } catch (error) {
        lastError = _describeError(error);
        _log(LogLevel.warn, 'profiles', 'Stopping the previous network failed: $error');
      } finally {
        busy = false;
      }
    }
    activeId = id;
    _savePreferences();
    lastError = null;
    connectError = null;
    status = InstanceStatus.stopped;
    _log(LogLevel.debug, 'profiles', 'Switched active profile to $id');
    _notify();
    await refresh();
  }

  Future<String?> validateConfig(NetworkConfig config) => client.validateConfig(config);

  Future<bool> saveConfig(NetworkConfig config) async {
    busy = true;
    lastError = null;
    notifyListeners();
    final editingId = activeId;
    try {
      // `activeId` is the record Config is editing; passing it keeps a renamed
      // instance as one network instead of creating a duplicate.
      await client.saveConfig(config, instanceId: editingId);
      _syncStorageWarning();
      // The transport is the authority on ids. Reloading here is what makes a
      // network saved from the Config screen (or the TOML editor) appear on
      // Home even when the list started out empty.
      await reloadInstances();
      final saved = editingId != null
          ? instances.where((instance) => instance.id == editingId)
          : instances.where(
              (instance) => instance.config.instanceName == config.instanceName,
            );
      if (saved.isNotEmpty) {
        activeId = saved.first.id;
      }
      _log(
        LogLevel.info,
        'config',
        'Saved "${config.networkName}" · ${config.instanceName}',
      );
      return true;
    } catch (error) {
      lastError = _describeError(error);
      _log(LogLevel.error, 'config', 'Save failed: $error');
      // Even a failed write can leave an in-memory instance; surface whatever
      // the transport actually has so the UI does not lie about it.
      await reloadInstances();
      return false;
    } finally {
      busy = false;
      _notify();
    }
  }

  Future<void> addInstance() async {
    final index = instances.length + 1;
    final config = NetworkConfig(
      instanceName: _uniqueInstanceName('net-$index'),
      hostname: 'device-$index',
      networkName: 'EasyTier Net $index',
    );
    lastError = null;
    try {
      await client.saveConfig(config);
      _syncStorageWarning();
      await reloadInstances();
      final created = instances.where(
        (instance) => instance.config.instanceName == config.instanceName,
      );
      if (created.isNotEmpty) {
        activeId = created.first.id;
      }
      _log(
        LogLevel.info,
        'config',
        'Created network "${config.networkName}"'
        '${storageWarning == null ? '' : ' (memory only)'}',
      );
    } catch (error) {
      lastError = _describeError(error);
      _log(LogLevel.error, 'config', 'Creating a network failed: $error');
      await reloadInstances();
    }
    _notify();
    await refresh();
  }

  /// Instance names are unique keys in the core; reusing `net-N` after a
  /// delete would silently overwrite an unrelated network.
  String _uniqueInstanceName(String base) {
    final used = instances.map((instance) => instance.config.instanceName).toSet();
    if (!used.contains(base)) return base;
    var suffix = 2;
    while (used.contains('$base-$suffix')) {
      suffix++;
    }
    return '$base-$suffix';
  }

  Future<void> removeInstance(String id) async {
    _log(LogLevel.info, 'config', 'Deleting network $id');
    _connectGeneration++;
    _completeVirtualIpSignal();
    _connecting = false;
    final ownedTunnel = _vpnInstanceId == id ||
        (vpnController?.isConnected ?? false);
    try {
      if (ownedTunnel) {
        final vpn = vpnController;
        if (vpn != null && vpn.isConnected) {
          await _disconnectVpnQuietly(vpn);
        }
        _vpnInstanceId = null;
        _pendingVpnInstanceId = null;
        _activeVpnRequest = null;
      }
      await client.deleteInstance(id);
    } catch (error) {
      lastError = _describeError(error);
      _log(LogLevel.error, 'config', 'Delete failed: $error');
    }
    await reloadInstances();
    if (activeId == id || !instances.any((instance) => instance.id == activeId)) {
      status = InstanceStatus.stopped;
    }
    _notify();
    await refresh();
  }

  void setDestination(EtDestination value) {
    if (destination == value) return;
    destination = value;
    if (value == EtDestination.activity && _unseenEvents != 0) {
      _unseenEvents = 0;
    }
    _log(LogLevel.debug, 'ui', 'Destination → ${value.name}');
    notifyListeners();
  }

  void setThemeMode(ThemeMode mode) {
    themeMode = mode;
    _log(LogLevel.debug, 'ui', 'Theme → ${mode.name}');
    _savePreferences();
    notifyListeners();
  }

  void toggleTheme() {
    setThemeMode(themeMode == ThemeMode.dark ? ThemeMode.light : ThemeMode.dark);
  }

  void setLocale(Locale value) {
    locale = value;
    I18n.locale = value;
    _savePreferences();
    notifyListeners();
  }

  void toggleLocale() {
    setLocale(locale.languageCode == 'zh' ? const Locale('en') : const Locale('zh'));
  }

  Future<void> setConfigServerUrl(String url) async {
    final normalized = url.trim();
    configServerUrl = normalized;
    configServerError = null;
    _savePreferences();
    notifyListeners();
    await _applyConfigServer(normalized);
  }

  Future<void> _applyConfigServer(String url) async {
    final capable = client is ConfigServerCapable
        ? client as ConfigServerCapable
        : null;
    if (capable == null) return;
    try {
      if (url.isEmpty) {
        await capable.stopConfigServer();
        configServerConnected = false;
      } else {
        await capable.startConfigServer(
          url: url,
          machineId: machineId.isEmpty
              ? AppPreferences.generateMachineId()
              : machineId,
          hostname: activeConfig?.hostname,
        );
        configServerConnected = capable.isConfigServerConnected();
      }
      configServerError = null;
    } catch (error) {
      configServerConnected = false;
      configServerError = _describeError(error);
      _log(LogLevel.warn, 'config', 'Config server error: $configServerError');
    }
    _notify();
  }

  Future<void> _onConfigServerUpdated() async {
    if (_disposed) return;
    await reloadInstances();
    await _reconcileNativeVpn();
    final vpn = vpnController;
    if (vpn != null && !busy && !vpn.isConnected) {
      final remoteRunning = instances.where(
        (instance) =>
            instance.enabled &&
            !instance.config.noTun &&
            client is TunFdCapable,
      );
      if (remoteRunning.isNotEmpty) {
        final target = remoteRunning.first;
        activeId = target.id;
        _savePreferences();
        await refresh();
        if (status.virtualIp != null && status.virtualIp!.isNotEmpty) {
          final request = _buildRequestForState(target.config, status);
          _pendingVpnInstanceId = target.id;
          try {
            final tunnel = await vpn.connect(request);
            if (tunnel != null) {
              _vpnInstanceId = target.id;
              _activeVpnRequest = request;
            }
          } catch (_) {
          } finally {
            if (_pendingVpnInstanceId == target.id) _pendingVpnInstanceId = null;
          }
        }
      }
    }
    _notify();
  }

  void setLogLevel(String level) {
    logLevel = level;
    _savePreferences();
    if (client is DiagnosticsCapable) {
      unawaited(
        (client as DiagnosticsCapable).setCoreLogLevel(level).catchError((_) {}),
      );
    }
    notifyListeners();
  }

  Future<void> setAutoStartOnBoot(bool enabled) async {
    autoStartOnBoot = enabled;
    _savePreferences();
    await AppDirectories.setAutoStartOnBoot(enabled);
    notifyListeners();
  }

  Future<void> setAutoTunnelRule(AutoTunnelRule rule) async {
    autoTunnelRule = rule;
    _autoTunnelPausedByUser = false;
    _savePreferences();
    notifyListeners();
    final transportRaw = await AppDirectories.getNetworkTransport();
    if (transportRaw != null) {
      await _evaluateAutoTunnel(transportRaw);
    }
  }

  Future<void> setBypassLan(bool enabled) async {
    if (bypassLan == enabled) return;
    bypassLan = enabled;
    _savePreferences();
    notifyListeners();
    if (client is VpnOptionsAwareCoreClient) {
      await (client as VpnOptionsAwareCoreClient).updateVpnOptions(
        bypassLan: bypassLan,
        splitTunnelMode: splitTunnelMode.wireName,
        splitTunnelPackages: splitTunnelPackages,
      );
    } else if (activeId != null && connected) {
      await _reconcileVpnIfNeeded(activeId!);
    }
  }

  Future<void> setSplitTunnel({
    required SplitTunnelMode mode,
    required List<String> packages,
  }) async {
    splitTunnelMode = mode;
    splitTunnelPackages = List<String>.unmodifiable(packages);
    _savePreferences();
    notifyListeners();
    if (client is VpnOptionsAwareCoreClient) {
      await (client as VpnOptionsAwareCoreClient).updateVpnOptions(
        bypassLan: bypassLan,
        splitTunnelMode: splitTunnelMode.wireName,
        splitTunnelPackages: splitTunnelPackages,
      );
    } else if (activeId != null && connected) {
      await _reconcileVpnIfNeeded(activeId!);
    }
  }

  Future<bool> toggleExitNode(String peerIpv4) async {
    final inst = active;
    if (inst == null || peerIpv4.trim().isEmpty) return false;
    final cleanIp = peerIpv4.split('/').first.trim();
    final current = List<String>.from(inst.config.exitNodes);
    if (current.contains(cleanIp)) {
      current.remove(cleanIp);
    } else {
      current
        ..clear()
        ..add(cleanIp);
    }
    final wasUp = connected;
    final updated = inst.config.copyWith(exitNodes: current);
    final saved = await saveConfig(updated);
    if (!saved) return false;
    if (wasUp) {
      await disconnect(userInitiated: false);
      await connect(userInitiated: false);
    }
    return true;
  }

  Future<String> dumpRoute() async {
    final id = activeId;
    if (id == null || client is! DiagnosticsCapable) return '';
    return (client as DiagnosticsCapable).dumpRoute(id);
  }

  void clearError() {
    lastError = null;
    notifyListeners();
  }

  // ---- VPN data plane ------------------------------------------------------

  bool _needsVpnConsent(NetworkConfig config) {
    final controller = vpnController;
    if (controller == null || controller.service is UnsupportedVpnService) {
      return false;
    }
    return !config.noTun;
  }

  bool _needsAndroidVpn(NetworkConfig config) =>
      _needsVpnConsent(config) && client is TunFdCapable;

  void _wireVpn(VpnController controller) {
    controller.sink = CallbackTunFdSink((fd) async {
      final id = _pendingVpnInstanceId ?? _vpnInstanceId ?? activeId;
      if (id == null) return;
      final transport = client;
      if (transport is TunFdCapable) {
        await (transport as TunFdCapable).setTunFd(id, fd);
      }
    });
    controller.onVpnStopped = _onVpnStopped;
    _vpnTileSub = controller.tileActions.listen((action) {
      if (action == VpnTileAction.start) {
        unawaited(connect());
      } else {
        unawaited(disconnect());
      }
    });
    _vpnRestoreSub = controller.restoreRequests.listen((instanceId) {
      unawaited(_handleRestoreRequest(instanceId));
    });
    _vpnNetworkSub = controller.networkChanges.listen((transport) {
      _log(
        LogLevel.info,
        'tunnel',
        'Underlying network changed'
            '${transport == null ? '' : ' ($transport)'}; syncing status',
      );
      unawaited(_handleNetworkChanged(transport));
    });
  }

  Future<void> _handleNetworkChanged(String? transportRaw) async {
    if (transportRaw != null) {
      networkTransport = NetworkTransportKind.fromWire(transportRaw);
    }
    await _evaluateAutoTunnel(transportRaw);
    if (activeId != null) {
      await refresh();
    }
  }

  Future<void> _evaluateAutoTunnel(String? transportRaw) async {
    if (_disposed || !initialized || busy || active == null) return;
    final kind = transportRaw != null
        ? NetworkTransportKind.fromWire(transportRaw)
        : networkTransport;
    networkTransport = kind;

    switch (autoTunnelRule) {
      case AutoTunnelRule.off:
        return;
      case AutoTunnelRule.cellularOnly:
        if (kind == NetworkTransportKind.cellular) {
          if (!connected && !_connecting && !_autoTunnelPausedByUser) {
            _log(LogLevel.info, 'tunnel', 'Auto-tunnel: cellular active, connecting');
            await connect(userInitiated: false);
          }
        } else if (kind == NetworkTransportKind.wifi ||
            kind == NetworkTransportKind.ethernet) {
          _autoTunnelPausedByUser = false;
          if (connected && !_disconnecting) {
            _log(LogLevel.info, 'tunnel', 'Auto-tunnel: on ${kind.wireName}, disconnecting');
            await disconnect(userInitiated: false);
          }
        }
      case AutoTunnelRule.alwaysOn:
        if (kind != NetworkTransportKind.none &&
            !connected &&
            !_connecting &&
            !_autoTunnelPausedByUser) {
          _log(LogLevel.info, 'tunnel', 'Auto-tunnel: network available, connecting');
          await connect(userInitiated: false);
        }
    }
  }

  Future<void> _handleRestoreRequest(String? requestedId) async {
    if (_disposed || busy || connected || _connecting) return;
    if (instances.isEmpty) {
      await reloadInstances();
    }
    if (instances.isEmpty) return;

    if (requestedId != null &&
        requestedId.isNotEmpty &&
        requestedId != '__last__') {
      final matched = instances.where(
        (instance) =>
            instance.id == requestedId ||
            instance.config.instanceName == requestedId,
      );
      if (matched.isNotEmpty) {
        activeId = matched.first.id;
      }
    }
    _reconcileActiveId();
    if (active == null) return;
    _log(
      LogLevel.info,
      'tunnel',
      'Restoring tunnel after background service restart',
    );
    await connect();
  }

  /// Starts the Android tunnel after the core instance is up. Static configs
  /// report a virtual IP as soon as the core is ready; DHCP configs wait for a
  /// peer lease before the Android TUN can be established.
  Future<void> _attachVpnIfNeeded(
    String instanceId,
    NetworkConfig config, {
    required int generation,
  }) async {
    final controller = vpnController;
    if (controller == null || !_needsAndroidVpn(config)) return;

    final readyStatus = await _waitForVirtualIp(
      instanceId: instanceId,
      config: config,
      generation: generation,
    );
    if (generation != _connectGeneration) return;
    if (readyStatus == null) {
      throw StateError(
        status.error ??
            (config.dhcp
                ? 'Timed out waiting for a DHCP virtual IP from peers.'
                : 'The core did not report a virtual IP; cannot start the Android tunnel.'),
      );
    }

    final request = _buildRequestForState(config, readyStatus);
    _pendingVpnInstanceId = instanceId;
    try {
      final tunnel = await controller.connect(request);
      if (tunnel == null) {
        throw StateError(controller.lastError ?? 'VPN start was declined.');
      }
      if (controller.lastError != null) {
        throw StateError(controller.lastError!);
      }
      _vpnInstanceId = instanceId;
      _activeVpnRequest = request;
    } finally {
      if (_pendingVpnInstanceId == instanceId) {
        _pendingVpnInstanceId = null;
      }
    }
  }

  Future<InstanceStatus?> _waitForVirtualIp({
    required String instanceId,
    required NetworkConfig config,
    required int generation,
  }) async {
    final timeout = config.dhcp
        ? dhcpVirtualIpTimeout
        : staticVirtualIpTimeout;
    final deadline = DateTime.now().add(timeout);
    final startupGraceDeadline = DateTime.now().add(const Duration(seconds: 3));

    while (true) {
      if (generation != _connectGeneration || activeId != instanceId) {
        return null;
      }
      final current = status;
      final ip = current.virtualIp;
      if (ip != null && ip.isNotEmpty) {
        return current;
      }
      if (current.error != null && current.error!.isNotEmpty) {
        return null;
      }
      if (current.phase == ConnectionPhase.error) {
        return null;
      }
      final now = DateTime.now();
      if (current.phase == ConnectionPhase.stopped &&
          now.isAfter(startupGraceDeadline)) {
        return null;
      }
      if (!now.isBefore(deadline)) {
        return null;
      }

      final signal = _virtualIpSignal ??= Completer<void>();
      final remaining = deadline.difference(now);
      final wait = remaining < virtualIpPollInterval
          ? remaining
          : virtualIpPollInterval;
      await Future.any<void>(<Future<void>>[
        Future<void>.delayed(wait),
        signal.future,
      ]);
      if (generation != _connectGeneration || activeId != instanceId) {
        return null;
      }
      await refresh();
    }
  }

  Future<void> _cleanupFailedConnect(String? startedId) async {
    final controller = vpnController;
    if (controller != null && controller.isConnected) {
      await _disconnectVpnQuietly(controller);
    }
    _vpnInstanceId = null;
    _pendingVpnInstanceId = null;
    _activeVpnRequest = null;
    if (startedId != null) {
      try {
        await client.stopInstance(startedId);
      } catch (_) {}
    }
  }

  Future<void> _disconnectVpnQuietly(VpnController controller) async {
    if (controller.isConnected) {
      _expectedSelfStops++;
    }
    try {
      await controller.disconnect();
    } catch (_) {
      if (_expectedSelfStops > 0) _expectedSelfStops--;
    }
  }

  Future<void> _reconcileVpnIfNeeded(String instanceId) async {
    final controller = vpnController;
    final config = activeConfig;
    if (controller == null ||
        config == null ||
        config.noTun ||
        busy ||
        _reconcilingVpn ||
        !controller.isConnected ||
        _vpnInstanceId != instanceId ||
        status.virtualIp == null ||
        status.virtualIp!.isEmpty) {
      return;
    }

    final desired = _buildRequestForState(config, status);
    final current = _activeVpnRequest;
    if (current != null && _vpnRequestEquals(current, desired)) {
      return;
    }

    _reconcilingVpn = true;
    _pendingVpnInstanceId = instanceId;
    try {
      final tunnel = await controller.connect(desired);
      if (tunnel != null && controller.lastError == null) {
        _activeVpnRequest = desired;
      }
    } catch (error) {
      _log(LogLevel.warn, 'tunnel', 'Failed to update VPN routes: $error');
    } finally {
      if (_pendingVpnInstanceId == instanceId) {
        _pendingVpnInstanceId = null;
      }
      _reconcilingVpn = false;
    }
  }

  VpnRequest _buildRequestForState(
    NetworkConfig config,
    InstanceStatus status,
  ) => buildVpnRequest(
    config,
    status,
    bypassLan: bypassLan,
    splitMode: splitTunnelMode.wireName,
    splitPackages: splitTunnelPackages,
  );

  static VpnRequest buildVpnRequest(
    NetworkConfig config,
    InstanceStatus status, {
    bool bypassLan = true,
    String splitMode = 'all',
    List<String> splitPackages = const <String>[],
  }) {
    final rawIp = status.virtualIp?.trim() ?? '';
    final slash = rawIp.indexOf('/');
    final ip = slash < 0 ? rawIp : rawIp.substring(0, slash).trim();
    final embeddedPrefix = slash < 0
        ? null
        : int.tryParse(rawIp.substring(slash + 1).trim());
    final prefix =
        embeddedPrefix ??
        status.virtualIpPrefixLength ??
        (config.dhcp ? 24 : config.networkLength);
    final ipv4Cidr = '$ip/$prefix';

    final routes = <String>{};
    if (prefix > 0 && prefix < 32) {
      final subnet = _maskedIpv4Cidr(ip, prefix);
      if (subnet != null) routes.add(subnet);
    }
    for (final cidr in status.remoteProxyCidrs) {
      final normalized = _normalizeIpv4Cidr(cidr);
      if (normalized != null) routes.add(normalized);
    }
    for (final cidr in config.manualRoutes) {
      final normalized = _normalizeIpv4Cidr(cidr);
      if (normalized != null) routes.add(normalized);
    }
    if (config.exitNodes.isNotEmpty) {
      routes.add('0.0.0.0/0');
    }
    if (config.enableMagicDns) {
      routes.add('100.100.100.101/32');
    }
    final sortedRoutes = routes.toList()..sort();

    return VpnRequest(
      ipv4Cidr: ipv4Cidr,
      ipv6Cidr: config.disableIpv6 ? null : 'fd00::1/128',
      routes: sortedRoutes,
      dns: config.enableMagicDns
          ? const <String>['100.100.100.101']
          : const <String>[],
      mtu: config.mtu ?? 1300,
      session: config.networkName,
      instanceId: status.instanceId.isNotEmpty ? status.instanceId : null,
      bypassLan: bypassLan,
      splitMode: splitMode,
      disallowedApplications: splitMode == 'exclude'
          ? List<String>.unmodifiable(splitPackages)
          : const <String>[],
      allowedApplications: splitMode == 'include'
          ? List<String>.unmodifiable(splitPackages)
          : const <String>[],
    );
  }

  static bool _vpnRequestEquals(VpnRequest a, VpnRequest b) {
    if (a.ipv4Cidr != b.ipv4Cidr ||
        a.ipv6Cidr != b.ipv6Cidr ||
        a.mtu != b.mtu ||
        a.session != b.session ||
        a.bypassLan != b.bypassLan ||
        a.splitMode != b.splitMode ||
        a.routes.length != b.routes.length ||
        a.dns.length != b.dns.length ||
        a.disallowedApplications.length != b.disallowedApplications.length ||
        a.allowedApplications.length != b.allowedApplications.length) {
      return false;
    }
    for (var i = 0; i < a.routes.length; i++) {
      if (a.routes[i] != b.routes[i]) return false;
    }
    for (var i = 0; i < a.dns.length; i++) {
      if (a.dns[i] != b.dns[i]) return false;
    }
    for (var i = 0; i < a.disallowedApplications.length; i++) {
      if (a.disallowedApplications[i] != b.disallowedApplications[i]) return false;
    }
    for (var i = 0; i < a.allowedApplications.length; i++) {
      if (a.allowedApplications[i] != b.allowedApplications[i]) return false;
    }
    return true;
  }

  static String? _maskedIpv4Cidr(String ip, int prefix) =>
      _normalizeIpv4Cidr('$ip/$prefix');

  static String? _normalizeIpv4Cidr(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.contains(':')) return null;
    final slash = trimmed.indexOf('/');
    final address = (slash < 0 ? trimmed : trimmed.substring(0, slash)).trim();
    final prefix = slash < 0
        ? 32
        : int.tryParse(trimmed.substring(slash + 1).trim());
    if (prefix == null || prefix < 0 || prefix > 32) return null;
    final parts = address.split('.');
    if (parts.length != 4) return null;
    var ipInt = 0;
    for (final part in parts) {
      final octet = int.tryParse(part);
      if (octet == null || octet < 0 || octet > 255) return null;
      ipInt = (ipInt << 8) | octet;
    }
    final mask = prefix == 0 ? 0 : (0xffffffff << (32 - prefix)) & 0xffffffff;
    final network = ipInt & mask;
    final maskedIp =
        '${(network >> 24) & 0xff}.${(network >> 16) & 0xff}.'
        '${(network >> 8) & 0xff}.${network & 0xff}';
    return '$maskedIp/$prefix';
  }

  void _completeVirtualIpSignal() {
    final signal = _virtualIpSignal;
    _virtualIpSignal = null;
    if (signal != null && !signal.isCompleted) {
      signal.complete();
    }
  }

  Future<void> _onVpnStopped(VpnStopReason reason) async {
    if (reason == VpnStopReason.superseded) return;
    if (_expectedSelfStops > 0 &&
        (reason == VpnStopReason.user || reason == VpnStopReason.destroy)) {
      _expectedSelfStops--;
      return;
    }
    final id = _vpnInstanceId ?? activeId;
    _vpnInstanceId = null;
    _pendingVpnInstanceId = null;
    _activeVpnRequest = null;
    _reconcilingVpn = false;
    final message = switch (reason) {
      VpnStopReason.revoked =>
        'The system VPN slot was taken by another app. Reconnect to restore it.',
      VpnStopReason.destroy =>
        'The background VPN service was stopped by the system.',
      VpnStopReason.error => 'The system VPN tunnel failed.',
      _ => null,
    };
    if (message != null) {
      lastError = message;
      connectError = message;
    }
    if (id != null) {
      try {
        await client.stopInstance(id);
      } catch (_) {
        // The instance may already be gone; the UI must still leave "connected".
      }
    }
    if (activeId == id || id == null) {
      status = InstanceStatus(
        instanceId: id ?? status.instanceId,
        phase: message == null ? ConnectionPhase.stopped : ConnectionPhase.error,
        error: message,
      );
    }
    events.insert(
      0,
      NetworkEvent(
        at: DateTime.now(),
        kind: reason == VpnStopReason.revoked ? EventKind.warning : EventKind.disconnected,
        title: switch (reason) {
          VpnStopReason.user => 'Tunnel stopped',
          VpnStopReason.revoked => 'Tunnel revoked by the system',
          VpnStopReason.destroy => 'Tunnel service destroyed',
          VpnStopReason.superseded => 'Tunnel replaced',
          VpnStopReason.error => 'Tunnel failed',
        },
      ),
    );
    _notify();
  }

  void _onEvent(NetworkEvent event) {
    events.insert(0, event);
    if (events.length > 200) events.removeLast();
    _log(
      event.kind == EventKind.error || event.kind == EventKind.warning
          ? LogLevel.warn
          : LogLevel.info,
      'event',
      '${event.title}${event.detail == null ? '' : ' · ${event.detail}'}',
    );
    if (event.kind == EventKind.connected) {
      _completeVirtualIpSignal();
    }
    if (destination != EtDestination.activity) _unseenEvents++;
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    _connectGeneration++;
    _connecting = false;
    _disconnecting = false;
    _completeVirtualIpSignal();
    _pollTimer?.cancel();
    _eventSub?.cancel();
    _configServerSub?.cancel();
    _vpnStateSub?.cancel();
    _vpnTileSub?.cancel();
    _vpnRestoreSub?.cancel();
    _vpnNetworkSub?.cancel();
    vpnController?.dispose();
    client.dispose();
    super.dispose();
  }
}

/// Provides [AppState] to the widget tree and rebuilds dependents on change.
class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child})
      : super(notifier: state);

  static AppState of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'AppScope is missing above this widget.');
    return scope!.notifier!;
  }

  /// Read without subscribing to rebuilds (use inside callbacks).
  static AppState read(BuildContext context) {
    final scope = context.getInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'AppScope is missing above this widget.');
    return scope!.notifier!;
  }
}
