package com.rainclash

import android.content.Context

/** A declined notification permission is remembered so the service and tile stop asking. */
internal object NotificationPermissionState {
    private const val PREFERENCES = "rainclash_permissions"
    private const val REFUSED = "notifications_refused"

    fun refused(context: Context): Boolean = preferences(context).getBoolean(REFUSED, false)

    fun recordRefusal(context: Context) {
        preferences(context).edit().putBoolean(REFUSED, true).apply()
    }

    private fun preferences(context: Context) =
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
}
