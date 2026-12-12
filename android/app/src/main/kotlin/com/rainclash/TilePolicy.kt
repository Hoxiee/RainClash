package com.rainclash

/**
 * A tile cannot ask for permissions, so it toggles in place only when nothing
 * would have to bring the app forward. A recorded notification refusal counts
 * as settled: the switch works without the notification being visible.
 */
internal fun canStartTileInPlace(
    vpnGranted: Boolean,
    localNetworkGranted: Boolean,
    notificationsGranted: Boolean,
    notificationsRefused: Boolean,
): Boolean = vpnGranted &&
    localNetworkGranted &&
    (notificationsGranted || notificationsRefused)
