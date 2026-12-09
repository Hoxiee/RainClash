package com.rainclash

import android.app.Activity
import android.content.Intent
import android.net.VpnService
import android.os.Bundle
import androidx.core.content.pm.ShortcutManagerCompat
import com.rainclash.common.GlobalState
import com.rainclash.common.QuickAction
import com.rainclash.common.action
import com.rainclash.common.shortcutId
import kotlinx.coroutines.launch

class QuickActionActivity : Activity() {
    private var pendingAction: QuickAction? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) {
            handle(intent)
            return
        }
        pendingAction = savedInstanceState.getString(PENDING_ACTION)?.let { name ->
            QuickAction.entries.firstOrNull { it.name == name }
        }
        if (pendingAction == null) finish()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        pendingAction?.let { outState.putString(PENDING_ACTION, it.name) }
    }

    // A caller that repeats an action before this instance is gone reaches it here, not onCreate.
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (pendingAction == null) handle(intent)
    }

    private fun handle(intent: Intent) {
        val action = QuickAction.entries.firstOrNull { it.action == intent.action }
        if (action == null) {
            finish()
            return
        }
        ShortcutManagerCompat.reportShortcutUsed(this, action.shortcutId)
        val starts = action == QuickAction.START ||
            (action == QuickAction.TOGGLE && !ServiceState.isRunRequested)
        if (starts) {
            val consent = VpnService.prepare(this)
            if (consent != null) {
                pendingAction = action
                @Suppress("DEPRECATION")
                startActivityForResult(consent, VPN_CONSENT_REQUEST)
                return
            }
        }
        dispatch(action)
    }

    // The consent dialog is the only UI here. Once it closes, the request goes
    // through ServiceState like any other; a refusal leaves no run intent.
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != VPN_CONSENT_REQUEST) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val action = pendingAction
        pendingAction = null
        if (resultCode == RESULT_OK && action != null) {
            dispatch(action)
        } else {
            finish()
        }
    }

    private fun dispatch(action: QuickAction) {
        GlobalState.launch {
            when (action) {
                QuickAction.START -> ServiceState.handleStartAction()
                QuickAction.STOP -> ServiceState.handleStopAction()
                QuickAction.TOGGLE -> ServiceState.handleToggleAction()
            }
        }
        finish()
    }

    private companion object {
        const val VPN_CONSENT_REQUEST = 1
        const val PENDING_ACTION = "pendingAction"
    }
}
