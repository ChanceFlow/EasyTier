package com.kkrainbow.easytier_flutter

import android.app.Application
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugins.GeneratedPluginRegistrant

/**
 * Owns the process-wide [FlutterEngine] and [VpnHostBridge].
 *
 * Keeping the Dart isolate + Rust FFI host on the [Application] rather than on
 * [MainActivity] prevents Back navigation, Recents swipes, or background
 * activity reclamation from killing the Dart state store and dropping VPN
 * teardown / notification events while [EasyTierVpnService] stays alive.
 */
class EasyTierApplication : Application() {

    companion object {
        const val ENGINE_ID = "easytier_main"
    }

    internal lateinit var vpnBridge: VpnHostBridge
        private set

    override fun onCreate() {
        super.onCreate()
        vpnBridge = VpnHostBridge(this)

        val cache = FlutterEngineCache.getInstance()
        val existing = cache.get(ENGINE_ID)
        if (existing != null) {
            vpnBridge.attachEngine(existing)
            return
        }

        val engine = FlutterEngine(this)
        GeneratedPluginRegistrant.registerWith(engine)
        vpnBridge.attachEngine(engine)
        engine.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint.createDefault(),
        )
        cache.put(ENGINE_ID, engine)
    }
}
