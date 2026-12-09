package com.rainclash

import android.app.Activity
import android.os.Build

/** One entry of the display's supported modes, reduced to what the choice needs. */
data class RefreshMode(
    val modeId: Int,
    val physicalWidth: Int,
    val physicalHeight: Int,
    val refreshRate: Float,
)

/**
 * The mode id to prefer: the fastest mode of the current resolution, the current
 * one winning a tie. Null when the resolution offers no choice (one refresh rate),
 * so 60 Hz displays are left alone. It is not null when the current mode is already
 * the fastest: the display reports the preferred mode as current, and dropping the
 * preference then would let the system fall back to 60 Hz. Modes of another
 * resolution are never considered, so the resolution cannot change.
 */
fun fastestModeId(modes: List<RefreshMode>, current: RefreshMode): Int? {
    val sameResolution = modes.filter {
        it.physicalWidth == current.physicalWidth && it.physicalHeight == current.physicalHeight
    }
    val best = sameResolution.maxWithOrNull(
        compareBy<RefreshMode> { it.refreshRate }.thenBy { it.modeId == current.modeId },
    ) ?: return null
    if (sameResolution.all { it.refreshRate == best.refreshRate }) return null
    return best.modeId
}

/**
 * Asks the window for the fastest display mode while the activity is in the
 * foreground, since some vendors keep apps at 60 Hz otherwise.
 */
object HighRefreshRate {
    private const val NO_PREFERENCE = 0

    @Volatile
    private var enabled: Boolean = true

    @Volatile
    private var foreground: Boolean = false

    fun onResume(activity: Activity) {
        foreground = true
        pin(activity)
    }

    fun onPause(activity: Activity) {
        foreground = false
        release(activity)
    }

    /** Applies the user's opt-out at once when the activity is in the foreground. */
    fun setEnabled(activity: Activity?, value: Boolean) {
        enabled = value
        if (activity == null || !foreground) return
        if (value) pin(activity) else release(activity)
    }

    fun pin(activity: Activity) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M || !enabled) return
        val display = currentDisplay(activity) ?: return
        val current = display.mode.toRefreshMode()
        val target = fastestModeId(display.supportedModes.map { it.toRefreshMode() }, current)
            ?: return
        val window = activity.window
        if (window.attributes.preferredDisplayModeId == target) return
        window.attributes = window.attributes.apply { preferredDisplayModeId = target }
    }

    fun release(activity: Activity) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val window = activity.window
        if (window.attributes.preferredDisplayModeId == NO_PREFERENCE) return
        window.attributes = window.attributes.apply { preferredDisplayModeId = NO_PREFERENCE }
    }

    @Suppress("DEPRECATION")
    private fun currentDisplay(activity: Activity) =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            activity.display
        } else {
            activity.windowManager.defaultDisplay
        }

    private fun android.view.Display.Mode.toRefreshMode() =
        RefreshMode(modeId, physicalWidth, physicalHeight, refreshRate)
}
