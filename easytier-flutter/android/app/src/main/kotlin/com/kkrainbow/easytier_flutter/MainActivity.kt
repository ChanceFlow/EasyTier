package com.kkrainbow.easytier_flutter

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/**
 * Standard lightweight Flutter UI activity running in the main UI process.
 *
 * The VPN service and Rust core live inside the dedicated `:vpn` process
 * ([EasyTierVpnService]). Destroying this Activity frees the entire Flutter
 * UI/Dart VM memory without touching the running tunnel.
 */
class MainActivity : FlutterActivity() {

    private var bridge: VpnHostBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val instance = bridge ?: VpnHostBridge(this).also { bridge = it }
        instance.attachEngine(flutterEngine, this)
    }

    override fun onResume() {
        super.onResume()
        bridge?.attachActivity(this)
    }

    override fun onDestroy() {
        bridge?.detach()
        bridge = null
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (bridge?.onActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (bridge?.onRequestPermissionsResult(requestCode, grantResults) == true) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }
}
