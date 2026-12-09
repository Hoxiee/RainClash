package com.rainclash

import android.Manifest
import android.annotation.SuppressLint
import android.content.pm.PackageManager
import android.os.Build
import android.service.quicksettings.Tile
import androidx.core.content.ContextCompat
import com.rainclash.common.GlobalState
import com.rainclash.common.QuickAction
import com.rainclash.common.quickIntent
import com.rainclash.common.toPendingIntent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

class TileService : android.service.quicksettings.TileService() {
    private var scope: CoroutineScope? = null

    override fun onStartListening() {
        super.onStartListening()
        scope?.cancel()
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate).also { scope ->
            scope.launch {
                ServiceState.runState.collect(::updateTile)
            }
        }
    }

    // VPN consent exempts the app from the background foreground-service start ban, so a tap toggles in place.
    override fun onClick() {
        super.onClick()
        if (isLocked) {
            unlockAndRun(::runTap)
        } else {
            runTap()
        }
    }

    private fun runTap() {
        if (!ServiceState.isRunRequested && !canStartInPlace()) {
            openQuickAction()
        } else {
            toggleInPlace()
        }
    }

    private fun toggleInPlace() {
        GlobalState.launch { ServiceState.handleToggleAction() }
    }

    private fun canStartInPlace(): Boolean =
        canStartTileInPlace(
            vpnGranted = AndroidServiceStateHost.isVpnPermissionGranted(),
            localNetworkGranted =
                AndroidServiceStateHost.isLocalNetworkPermissionGranted(),
            notificationsGranted =
                Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
                    ContextCompat.checkSelfPermission(
                        this,
                        Manifest.permission.POST_NOTIFICATIONS,
                    ) == PackageManager.PERMISSION_GRANTED,
            notificationsRefused = NotificationPermissionState.refused(this),
        )

    override fun onStopListening() {
        scope?.cancel()
        scope = null
        super.onStopListening()
    }

    private fun updateTile(runState: RunState) {
        qsTile?.apply {
            state = when (runState) {
                RunState.STARTED -> Tile.STATE_ACTIVE
                RunState.STARTING, RunState.STOPPING -> Tile.STATE_UNAVAILABLE
                RunState.STOPPED -> Tile.STATE_INACTIVE
            }
            updateTile()
        }
    }

    @SuppressLint("StartActivityAndCollapseDeprecated")
    private fun openQuickAction() {
        val intent = QuickAction.TOGGLE.quickIntent
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startActivityAndCollapse(intent.toPendingIntent)
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(intent)
        }
    }
}
