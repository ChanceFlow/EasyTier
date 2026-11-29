import '../models/models.dart';

/// The transport seam between the UI and the EasyTier core.
///
/// Two implementations exist:
///  * [MockCoreClient] — design/development, no Rust needed.
///  * `FfiCoreClient` — `easytier-ffi` over `dart:ffi` (Android, desktop).
///
/// The interface is intentionally small and async; everything the screens need
/// is expressed here so the UI never touches a socket, a file or a TUN fd.
abstract class CoreClient {
  /// One-time initialization: open the native library / connect to the daemon.
  Future<void> init();

  Future<List<NetworkInstance>> listInstances();

  /// Starts a network and returns its instance id.
  Future<String> runInstance(NetworkConfig config);

  Future<void> stopInstance(String id);

  Future<void> deleteInstance(String id);

  /// Persists [config].
  ///
  /// [instanceId] names the record being edited. Pass it whenever the save is
  /// an *edit*: without it a renamed instance would be stored as a brand-new
  /// network and the user would end up with a duplicate.
  Future<void> saveConfig(NetworkConfig config, {String? instanceId});

  Future<NetworkConfig?> getConfig(String id);

  /// Returns `null` when the config is valid, otherwise a human-readable error.
  Future<String?> validateConfig(NetworkConfig config);

  Future<InstanceStatus> collectStatus(String id);

  Future<String> version();

  /// Push channel for state transitions (connected, peer joined, ...).
  Stream<NetworkEvent> get events;

  Future<void> dispose();
}

/// Implemented by transports that can hand a TUN file descriptor to a running
/// instance (Android `VpnService`, desktop TUN fd injection).
///
/// The descriptor is owned by the platform side that created it; core borrows
/// it. Callers must never close the fd from Dart.
abstract interface class TunFdCapable {
  Future<void> setTunFd(String instanceId, int fd);
}

/// Implemented by transports that persist configurations on this device.
///
/// Configuration storage is best-effort: a sandbox without a writable
/// directory must still be able to run a network for the current session. When
/// that happens the client reports it through [storageWarning] instead of
/// failing silently — the UI has no other way to explain why a network
/// disappears after a restart.
abstract interface class StorageAwareCoreClient {
  /// Human-readable explanation of the last storage problem, or `null` when
  /// every configuration reached the disk.
  String? get storageWarning;

  /// Directory holding the persisted configuration file, once resolved.
  String? get configStorePath;
}

/// Implemented by transports that can join a managed EasyTier Web Console
/// (`start_config_server_client` / `stop_config_server_client`).
abstract interface class ConfigServerCapable {
  /// Connects to [url] identifying this node as [machineId] and [hostname].
  Future<void> startConfigServer({
    required String url,
    required String machineId,
    String? hostname,
    bool secureMode = false,
  });

  Future<void> stopConfigServer();

  bool isConfigServerConnected();

  /// Fires whenever the remote config server pushed or removed an instance.
  Stream<void> get configServerUpdates;
}

/// Implemented by transports exposing runtime JSON-RPC diagnostics & logger
/// control (`call_json_rpc`).
abstract interface class DiagnosticsCapable {
  /// Returns the formatted routing table text for [instanceId].
  Future<String> dumpRoute(String instanceId);

  /// Updates the core Rust file/console log level (`trace|debug|info|warn|error`).
  Future<void> setCoreLogLevel(String level);
}

/// Implemented by transports that own the Android `:vpn` tunnel directly and
/// therefore receive split-tunneling / LAN-bypass options instead of raw fds.
abstract interface class VpnOptionsAwareCoreClient {
  Future<void> updateVpnOptions({
    required bool bypassLan,
    required String splitTunnelMode,
    required List<String> splitTunnelPackages,
  });

  Future<void> cancelConnect();

  /// Fires when the `:vpn` process pushes a new state snapshot.
  Stream<void> get stateUpdates;
}

/// Implemented by transports that can parse TOML through the authoritative
/// Rust `TomlConfigLoader` (`parse_config_to_json`).
abstract interface class TomlParserCapable {
  Future<({String? instanceId, NetworkConfig config})> parseTomlToConfig(
    String toml,
  );
}
