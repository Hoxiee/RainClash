package com.rainclash.service

import android.app.Service
import com.rainclash.common.BroadcastAction
import com.rainclash.common.GlobalState
import com.rainclash.common.sendBroadcast
import com.rainclash.core.CoreBridge

interface ManagedService {
    fun start()

    fun stop()

    fun setOnDemandPaused(paused: Boolean, fullStop: Boolean): Boolean =
        CoreBridge.setOnDemandPaused(paused, fullStop)
}

internal fun Service.notifyVpnStartRequested() {
    GlobalState.log("VPN start requested")
    BroadcastAction.VPN_START_REQUESTED.sendBroadcast()
}

internal fun Service.notifyVpnRevoked() {
    GlobalState.log("VPN permission revoked")
    BroadcastAction.VPN_REVOKED.sendBroadcast()
}
