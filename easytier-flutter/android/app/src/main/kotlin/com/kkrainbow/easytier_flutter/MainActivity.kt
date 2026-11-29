package com.kkrainbow.easytier_flutter

import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache

/**
 * Thin UI host attached to the Application-owned cached [FlutterEngine].
 *
 * The engine and platform channels live in [EasyTierApplication] / [VpnHostBridge]
 * so destroying this Activity never tears down the Dart isolate or drops VPN
 * service events. This Activity only provides a foreground Window for system
 * dialogs (VPN consent, notifications permission, battery optimization).
 */
class MainActivity : FlutterActivity() {

    companion object {
        @Volatile
        var isInForeground: Boolean = false
    }

    private fun bridge(): VpnHostBridge? =
        (application as? EasyTierApplication)?.vpnBridge

    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        FlutterEngineCache.getInstance().get(EasyTierApplication.ENGINE_ID)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        bridge()?.attachEngine(flutterEngine)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        bridge()?.attachActivity(this)
    }

    override fun onResume() {
        super.onResume()
        isInForeground = true
        bridge()?.attachActivity(this)
    }

    override fun onPause() {
        isInForeground = false
        super.onPause()
    }

    override fun onDestroy() {
        isInForeground = false
        bridge()?.detachActivity(this)
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (bridge()?.onActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (bridge()?.onRequestPermissionsResult(requestCode, grantResults) == true) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }
}
