package com.kkrainbow.easytier_flutter

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.util.Log

/**
 * Restores the EasyTier VPN tunnel after device reboot (`BOOT_COMPLETED`) or
 * an in-place APK update (`MY_PACKAGE_REPLACED`), matching WireGuard's
 * `RestoreOnBootReceiver` and v2rayNG's boot receiver pattern.
 */
class BootAndUpdateReceiver : BroadcastReceiver() {

    companion object {
        private const val TAG = "BootAndUpdateReceiver"
    }

    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != Intent.ACTION_MY_PACKAGE_REPLACED &&
            action != "android.intent.action.QUICKBOOT_POWERON"
        ) {
            return
        }

        val isUpgrade = action == Intent.ACTION_MY_PACKAGE_REPLACED
        val spec = if (isUpgrade) {
            VpnStateStore.loadDesiredSpec(context)
        } else {
            VpnStateStore.loadAutoBootSpec(context)
        }
        if (spec == null) {
            Log.d(TAG, "skipping restore on $action (no active/auto-boot spec)")
            return
        }
        if (VpnService.prepare(context) != null) {
            Log.w(TAG, "skipping restore on $action (VPN consent missing)")
            return
        }

        val serviceIntent = Intent(context, EasyTierVpnService::class.java).apply {
            this.action = EasyTierVpnService.ACTION_BOOT_RESTORE
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(serviceIntent)
            } else {
                context.startService(serviceIntent)
            }
            Log.i(TAG, "triggered background tunnel restore from $action")
        } catch (t: Throwable) {
            Log.w(TAG, "system blocked FGS restore on $action: ${t.message}")
        }
    }
}
