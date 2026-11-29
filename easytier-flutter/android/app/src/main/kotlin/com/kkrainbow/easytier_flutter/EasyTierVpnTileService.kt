package com.kkrainbow.easytier_flutter

import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.util.Log

/**
 * Quick-settings tile running inside `:vpn`.
 *
 * Because `:vpn` owns the Rust core, store, and TUN fd, tapping the tile can
 * BOTH start (when VPN consent & a saved profile exist) AND stop the tunnel
 * directly without launching [MainActivity]. It only opens the app when VPN
 * consent is missing or no network has been configured yet.
 */
class EasyTierVpnTileService : TileService() {

    companion object {
        private const val TAG = "EasyTierVpnTile"

        fun requestStateUpdate(context: Context) {
            try {
                requestListeningState(
                    context,
                    ComponentName(context, EasyTierVpnTileService::class.java),
                )
            } catch (t: Throwable) {
                Log.w(TAG, "could not request tile listening state", t)
            }
        }
    }

    override fun onStartListening() {
        super.onStartListening()
        updateTileState()
    }

    override fun onClick() {
        super.onClick()
        if (isLocked) {
            unlockAndRun(::handleClick)
        } else {
            handleClick()
        }
    }

    private fun handleClick() {
        val active = EasyTierVpnService.isTunnelOrCoreRunning()
        if (active) {
            val stopIntent = Intent(this, EasyTierVpnService::class.java).apply {
                action = EasyTierVpnService.ACTION_DISCONNECT
            }
            startService(stopIntent)
            updateTileState(false)
            return
        }

        if (VpnService.prepare(this) != null) {
            openApp()
            return
        }
        val store = VpnCoreConfigStore(applicationContext)
        val entries = store.load()
        val targetId = VpnStateStore.loadLastInstanceId(this)
            ?.takeIf { id -> entries.any { it.id == id } }
            ?: entries.firstOrNull()?.id
        if (targetId == null) {
            openApp()
            return
        }

        val startIntent = Intent(this, EasyTierVpnService::class.java).apply {
            action = EasyTierVpnService.ACTION_START
            putExtra(EasyTierVpnService.EXTRA_INSTANCE_ID, targetId)
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(startIntent)
            } else {
                startService(startIntent)
            }
            updateTileState(true)
        } catch (t: Throwable) {
            Log.w(TAG, "could not start :vpn from QS tile; opening app", t)
            openApp()
        }
    }

    private fun updateTileState(overrideActive: Boolean? = null) {
        val tile = qsTile ?: return
        val active = overrideActive ?: EasyTierVpnService.isTunnelOrCoreRunning()
        tile.state = if (active) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            tile.stateDescription = getString(
                if (active) R.string.vpn_tile_state_on else R.string.vpn_tile_state_off,
            )
        }
        tile.updateTile()
    }

    private fun openApp() {
        val intent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        } ?: return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                val pendingIntent = PendingIntent.getActivity(
                    this,
                    0,
                    intent,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
                startActivityAndCollapse(pendingIntent)
            } else {
                @Suppress("DEPRECATION")
                startActivityAndCollapse(intent)
            }
        } catch (t: Throwable) {
            Log.w(TAG, "could not open app from tile", t)
        }
    }
}
