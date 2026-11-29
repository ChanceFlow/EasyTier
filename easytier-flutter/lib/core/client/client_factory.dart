import 'dart:io';

import '../state/app_preferences.dart';
import 'android/android_binder_core_client.dart';
import 'core_client.dart';
import 'daemon/rpc_daemon_core_client.dart';
import 'ffi/ffi_core_client.dart';
import 'mock_core_client.dart';

/// Selects the transport at boot.
///
/// Default is the mock core so the app runs on any machine without a Rust
/// toolchain. When `EASYTIER_USE_FFI=true`:
///  * Android uses [AndroidBinderCoreClient] over AIDL to the dedicated `:vpn`
///    service process (`libeasytier_android_jni.so`);
///  * Desktop uses [RpcDaemonCoreClient] if `executionMode == 'daemon'` in
///    preferences, otherwise in-process [FfiCoreClient] (`dart:ffi` over
///    `libeasytier_ffi`).
Future<CoreClient> createCoreClient({String? configDirectory}) async {
  final requested = const bool.fromEnvironment('EASYTIER_USE_FFI') ||
      _envFlag('EASYTIER_USE_FFI');
  if (!requested) return MockCoreClient();

  if (Platform.isAndroid) {
    final androidClient = AndroidBinderCoreClient();
    try {
      await androidClient.init();
      return androidClient;
    } catch (error) {
      stderr.writeln('EasyTier: :vpn service unavailable, trying FFI.\n$error');
      await androidClient.dispose();
    }
  }

  final prefs = await FileAppPreferencesStore(directory: configDirectory).load();
  if (!Platform.isAndroid && prefs.executionMode == 'daemon') {
    final daemon = RpcDaemonCoreClient(rpcAddress: prefs.daemonRpcAddress);
    try {
      await daemon.init();
      return daemon;
    } catch (error) {
      stderr.writeln(
        'EasyTier: daemon RPC (${prefs.daemonRpcAddress}) unreachable, '
        'falling back to in-process FFI.\n$error',
      );
      await daemon.dispose();
    }
  }

  final client = FfiCoreClient(configDirectory: configDirectory);
  try {
    await client.init();
    return client;
  } catch (error) {
    stderr.writeln('EasyTier: native core unavailable, falling back to mock.\n$error');
    await client.dispose();
    return MockCoreClient();
  }
}

bool _envFlag(String name) {
  final value = Platform.environment[name]?.toLowerCase();
  return value == '1' || value == 'true' || value == 'yes';
}
