package com.kkrainbow.easytier_flutter

import android.app.Activity
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.os.Bundle

/**
 * Translucent trampoline invoked by Android App Shortcuts (long-press app icon).
 * Starts or stops `:vpn` directly without launching Flutter UI when VPN consent
 * and a saved network exist; otherwise opens [MainActivity].
 */
class ShortcutTrampolineActivity : Activity() {

    companion object {
        const val ACTION_SHORTCUT_CONNECT =
            "com.kkrainbow.easytier_flutter.action.SHORTCUT_CONNECT"
        const val ACTION_SHORTCUT_DISCONNECT =
            "com.kkrainbow.easytier_flutter.action.SHORTCUT_DISCONNECT"
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val action = intent?.action
        when (action) {
            ACTION_SHORTCUT_DISCONNECT -> {
                startService(
                    Intent(this, EasyTierVpnService::class.java).apply {
                        this.action = EasyTierVpnService.ACTION_DISCONNECT
                    },
                )
            }
            ACTION_SHORTCUT_CONNECT -> {
                if (VpnService.prepare(this) != null) {
                    openMainActivity()
                } else {
                    val serviceIntent = Intent(this, EasyTierVpnService::class.java).apply {
                        this.action = EasyTierVpnService.ACTION_AUTO_TUNNEL
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startForegroundService(serviceIntent)
                    } else {
                        startService(serviceIntent)
                    }
                }
            }
            else -> openMainActivity()
        }
        finish()
    }

    private fun openMainActivity() {
        val launch = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        } ?: return
        startActivity(launch)
    }
}
