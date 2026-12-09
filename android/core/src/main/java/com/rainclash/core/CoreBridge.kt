package com.rainclash.core

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Build
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.util.Log
import java.io.File
import java.util.Collections
import java.util.IdentityHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

/**
 * UI-process side of [CoreService]. Calls made before the bound core process is
 * ready are queued; lifecycle and VPN ownership stay in the calling process.
 */
object CoreBridge {
    private const val TAG = "RainClashCore"
    private const val INLINE_LIMIT = 200_000
    private val requestSerial = AtomicLong()

    private val lock = Any()
    private val lifecycleLock = Any()
    private var context: Context? = null
    private var service: ICoreService? = null
    private var binding = false
    private var ready = false
    private var hadService = false
    @Volatile
    private var pendingDns: String? = null
    @Volatile
    private var lastDns: String? = null
    @Volatile
    private var lastRcxHints: String? = null
    private val pending = mutableListOf<Pending>()
    private val waiters = mutableListOf<(Boolean) -> Unit>()
    private val executor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "core-bridge")
    }

    @Volatile
    private var eventListener: ((ByteArray) -> Unit)? = null

    private val coreLostListeners =
        java.util.concurrent.CopyOnWriteArrayList<() -> Unit>()
    private val activeSetups = mutableSetOf<LiveSetup>()
    private val heldBy: MutableSet<Any> =
        Collections.newSetFromMap(IdentityHashMap<Any, Boolean>())

    fun addCoreLostListener(listener: () -> Unit) {
        coreLostListeners.addIfAbsent(listener)
    }

    fun removeCoreLostListener(listener: () -> Unit) {
        coreLostListeners.remove(listener)
    }

    private val eventRelay = object : ICoreEventListener.Stub() {
        override fun onEvent(data: ByteArray?) {
            eventListener?.invoke(data ?: ByteArray(0))
        }
    }

    private class Pending(
        val run: (ICoreService) -> Unit,
        val onError: (String) -> Unit,
    )

    private class LiveSetup(val onError: (String) -> Unit) {
        @Volatile
        var settled = false

        fun fail(message: String) {
            if (settled) return
            settled = true
            onError(message)
        }
    }

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            val next = binder?.let(ICoreService.Stub::asInterface)
            if (next == null) {
                failBinding("Core service returned an empty binder")
                return
            }
            val keep = synchronized(lock) {
                if (binding) {
                    service = next
                    ready = false
                    hadService = true
                }
                binding
            }
            if (!keep) {
                runCatching { context?.unbindService(this) }
                return
            }
            val listener = eventListener
            runCatching {
                if (listener == null) {
                    next.clearEventListener()
                } else {
                    next.setEventListener(eventRelay)
                }
            }
            // Core methods block until the Go call answers; never run a queued
            // one on the platform thread that delivers onServiceConnected.
            executor.execute { drain(next) }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            val lost = synchronized(lock) {
                service = null
                ready = false
                val wasBound = binding
                // A disconnected binder is dead; holding the flag would make
                // the next connect() wait forever for a callback that never
                // comes. Drop it so the retry can bind a fresh process.
                binding = false
                wasBound
            }
            Log.w(TAG, "Core service disconnected")
            if (lost) {
                runCatching { context?.unbindService(this) }
            }
            failActiveSetups()
            failPending("Core process was lost")
            if (lost) notifyCoreLost()
        }

        override fun onBindingDied(name: ComponentName?) {
            failBinding("Core service binding died")
        }

        override fun onNullBinding(name: ComponentName?) {
            failBinding("Core service returned a null binding")
        }
    }

    fun attach(context: Context) {
        synchronized(lock) {
            if (this.context == null) {
                this.context = context.applicationContext
            }
        }
    }

    // A bound-only service dies with the UI task; keep it started while a run needs it.
    fun hold(owner: Any, context: Context? = null) {
        context?.let(::attach)
        var appContext: Context? = null
        var first = false
        synchronized(lock) {
            appContext = this.context ?: return
            first = heldBy.isEmpty()
            heldBy.add(owner)
        }
        if (!first) return
        val target = appContext ?: return
        synchronized(lifecycleLock) {
            // releaseHold() may have run between the bookkeeping above and here.
            if (!synchronized(lock) { heldBy.contains(owner) }) return
            try {
                val intent = Intent(target, CoreService::class.java)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    target.startForegroundService(intent)
                } else {
                    target.startService(intent)
                }
            } catch (error: Exception) {
                synchronized(lock) { heldBy.remove(owner) }
                Log.w(TAG, "Unable to keep the core service started: ${error.message}")
            }
        }
    }

    fun releaseHold(owner: Any) {
        var appContext: Context? = null
        var last = false
        synchronized(lock) {
            if (!heldBy.remove(owner)) return
            appContext = context
            last = heldBy.isEmpty()
        }
        if (!last) return
        val target = appContext ?: return
        synchronized(lifecycleLock) {
            // A newer hold may have arrived while this release was waiting.
            if (!synchronized(lock) { heldBy.isEmpty() }) return
            val core = synchronized(lock) { service }
            val stopped = core?.let {
                runCatching { it.stopForegroundNotification() }
                    .onFailure { error ->
                        Log.w(TAG, "Unable to clear the core notification: ${error.message}")
                    }
                    .isSuccess
            } ?: false
            if (!stopped) {
                runCatching {
                    target.startService(
                        Intent(target, CoreService::class.java)
                            .setAction(CoreService.ACTION_STOP_FOREGROUND),
                    )
                }.onFailure { error ->
                    Log.w(TAG, "Unable to clear the core notification: ${error.message}")
                }
            }
            runCatching { target.stopService(Intent(target, CoreService::class.java)) }
                .onFailure { Log.w(TAG, "Unable to release the core service: ${it.message}") }
        }
    }

    /// The process that stages requests also clears files a previous UI run
    /// left behind. The core process must never call this: it can attach after
    /// a request was staged and before the service reads it.
    fun cleanupRequests(context: Context) {
        val cutoff = System.currentTimeMillis() - 5 * 60_000
        requestDir(context.applicationContext).listFiles()?.forEach { file ->
            if (file.lastModified() < cutoff) {
                file.delete()
            }
        }
    }

    fun connect(context: Context? = null, onResult: ((Boolean) -> Unit)? = null) {
        context?.let(::attach)
        var connected = false
        var shouldBind = false
        var appContext: Context? = null
        synchronized(lock) {
            appContext = this.context
            val current = service
            if (current != null && ready) {
                connected = true
            } else if (appContext != null) {
                if (onResult != null) waiters += onResult
                if (!binding) {
                    binding = true
                    shouldBind = true
                }
            }
        }
        if (connected) {
            onResult?.invoke(true)
            return
        }
        if (appContext == null) {
            onResult?.invoke(false)
            return
        }
        if (!shouldBind) return
        try {
            if (!appContext.bindService(
                    Intent(appContext, CoreService::class.java),
                    connection,
                    Context.BIND_AUTO_CREATE or Context.BIND_IMPORTANT,
                )
            ) {
                failBinding("bindService() failed")
            }
        } catch (error: Exception) {
            failBinding("Unable to bind core service: ${error.message}")
        }
    }

    fun invokeMethod(
        data: String,
        onResult: (ByteArray) -> Unit,
        onError: (String) -> Unit,
    ) {
        if (data.length <= INLINE_LIMIT) {
            withService(label = "invokeMethod", onError = onError) { core ->
                core.invokeMethod(data, bytesCallback(onResult, onError))
            }
            return
        }
        val path = requestPath(data)
        if (path == null) {
            onError("Unable to stage the Core request")
            return
        }
        withService(
            label = "invokeMethodFile",
            onError = { message ->
                deleteRequest(path)
                onError(message)
            },
        ) { core ->
            core.invokeMethodFile(path, object : ICoreBytesCallback.Stub() {
                override fun onResult(result: ByteArray?) {
                    deleteRequest(path)
                    onResult(result ?: ByteArray(0))
                }

                override fun onError(message: String?) {
                    deleteRequest(path)
                    onError(message ?: "Core method failed")
                }
            })
        }
    }

    fun quickSetup(
        initParams: String,
        setupParams: String,
        onResult: (String) -> Unit,
        onError: (String) -> Unit,
    ) {
        if (initParams.length + setupParams.length <= INLINE_LIMIT) {
            val live = LiveSetup(onError)
            synchronized(lock) { activeSetups += live }
            withService(
                label = "quickSetup",
                onError = { message -> failSetup(live, message) },
            ) { core ->
                core.quickSetup(initParams, setupParams, object : ICoreTextCallback.Stub() {
                    override fun onResult(text: String?) {
                        succeedSetup(live)
                        onResult(text.orEmpty())
                    }

                    override fun onError(message: String?) {
                        failSetup(live, message ?: "Core setup failed")
                    }
                })
            }
            return
        }
        val initPath = requestPath(initParams)
        val setupPath = requestPath(setupParams)
        if (initPath == null || setupPath == null) {
            initPath?.let(::deleteRequest)
            setupPath?.let(::deleteRequest)
            onError("Unable to stage the Core setup request")
            return
        }
        val live = LiveSetup(onError)
        synchronized(lock) { activeSetups += live }
        withService(
            label = "quickSetupFile",
            onError = { message ->
                deleteRequest(initPath)
                deleteRequest(setupPath)
                failSetup(live, message)
            },
        ) { core ->
            core.quickSetupFile(initPath, setupPath, object : ICoreTextCallback.Stub() {
                override fun onResult(text: String?) {
                    deleteRequest(initPath)
                    deleteRequest(setupPath)
                    succeedSetup(live)
                    onResult(text.orEmpty())
                }

                override fun onError(message: String?) {
                    deleteRequest(initPath)
                    deleteRequest(setupPath)
                    failSetup(live, message ?: "Core setup failed")
                }
            })
        }
    }

    private fun succeedSetup(setup: LiveSetup) {
        setup.settled = true
        synchronized(lock) { activeSetups.remove(setup) }
    }

    private fun failSetup(setup: LiveSetup, message: String) {
        setup.fail(message)
        synchronized(lock) { activeSetups.remove(setup) }
    }

    private fun bytesCallback(
        onResult: (ByteArray) -> Unit,
        onError: (String) -> Unit,
    ) = object : ICoreBytesCallback.Stub() {
        override fun onResult(result: ByteArray?) = onResult(result ?: ByteArray(0))

        override fun onError(message: String?) = onError(message ?: "Core method failed")
    }

    private fun requestPath(content: String?): String? {
        if (content == null) return null
        val context = synchronized(lock) { this.context } ?: return null
        return runCatching {
            val dir = requestDir(context)
            val file = File(
                dir,
                "request-${System.currentTimeMillis()}-${requestSerial.incrementAndGet()}.json",
            )
            file.writeText(content, Charsets.UTF_8)
            file.absolutePath
        }.onFailure { Log.w(TAG, "Unable to stage a Core request: ${it.message}") }
            .getOrNull()
    }

    private fun deleteRequest(path: String) {
        runCatching { File(path).delete() }
    }

    private fun requestDir(context: Context): File =
        File(context.filesDir, "core-requests").apply { mkdirs() }

    fun setEventListener(listener: ((ByteArray) -> Unit)?) {
        eventListener = listener
        val core = synchronized(lock) { service } ?: return
        runCatching {
            if (listener == null) {
                core.clearEventListener()
            } else {
                core.setEventListener(eventRelay)
            }
        }
    }

    fun startTun(
        fd: ParcelFileDescriptor,
        callbacks: ITunCallbacks,
        stack: String,
        address: String,
        dns: String,
        options: String,
    ): Boolean {
        val core = synchronized(lock) { service }
            ?: error("Core service is not connected")
        return core.startTun(fd, callbacks, stack, address, dns, options)
    }

    fun stopTun() {
        val core = synchronized(lock) { service } ?: return
        runCatching { core.stopTun() }
    }

    fun setOnDemandPaused(paused: Boolean, fullStop: Boolean): Boolean {
        val core = synchronized(lock) { service } ?: return false
        return runCatching { core.setOnDemandPaused(paused, fullStop) }.getOrDefault(false)
    }

    fun startListener() = notify("startListener") { it.startListener() }

    fun stopListener() {
        val core = synchronized(lock) { service } ?: return
        runCatching { core.stopListener() }
    }

    fun updateDns(dns: String) {
        var core: ICoreService? = null
        synchronized(lock) {
            lastDns = dns
            val current = service
            if (current != null && ready) {
                core = current
            } else if (binding) {
                pending += Pending(
                    run = { next -> call(next, "updateDns", { Log.w(TAG, it) }) { it.updateDns(dns) } },
                    onError = { Log.w(TAG, it) },
                )
            } else {
                // Keep the latest DNS for the next explicit core connect; the
                // observer outlives an engine and must not respawn the core.
                pendingDns = dns
            }
        }
        core?.let { call(it, "updateDns", { Log.w(TAG, it) }) { next -> next.updateDns(dns) } }
    }

    fun resetNetwork() = notify("resetNetwork") { it.resetNetwork() }

    fun setRcxHints(json: String) {
        synchronized(lock) { lastRcxHints = json }
        if (json.length <= INLINE_LIMIT) {
            notify("setRcxHints") { it.setRcxHints(json) }
            return
        }
        val path = requestPath(json) ?: return
        withService(
            label = "setRcxHintsFile",
            onError = { message ->
                deleteRequest(path)
                Log.w(TAG, message)
            },
        ) { core ->
            try {
                core.setRcxHintsFile(path)
            } finally {
                deleteRequest(path)
            }
        }
    }

    fun getTraffic(onlyStatisticsProxy: Boolean): String {
        val core = synchronized(lock) { service } ?: return ""
        return runCatching { core.getTraffic(onlyStatisticsProxy) }.getOrDefault("")
    }

    fun getTotalTraffic(onlyStatisticsProxy: Boolean): String {
        val core = synchronized(lock) { service } ?: return ""
        return runCatching { core.getTotalTraffic(onlyStatisticsProxy) }.getOrDefault("")
    }

    fun getNotificationServer(group: String): String {
        val core = synchronized(lock) { service } ?: return ""
        return runCatching { core.getNotificationServer(group) }.getOrDefault("")
    }

    private fun notify(label: String, block: (ICoreService) -> Unit) {
        var core: ICoreService? = null
        var queued = false
        synchronized(lock) {
            val current = service
            if (current != null && ready) {
                core = current
            } else if (binding) {
                pending += Pending(
                    run = { next -> call(next, label, { Log.w(TAG, it) }, block) },
                    onError = { Log.w(TAG, it) },
                )
                queued = true
            }
        }
        when {
            core != null -> call(core, label, { Log.w(TAG, it) }, block)
            queued -> Unit
            else -> Log.d(TAG, "$label skipped: the core service is not running")
        }
    }

    private fun withService(
        label: String,
        onError: (String) -> Unit,
        run: (ICoreService) -> Unit,
    ) {
        var core: ICoreService? = null
        var appContext: Context? = null
        var attached = false
        synchronized(lock) {
            appContext = context
            val current = service
            if (current != null && ready) {
                core = current
            } else if (appContext != null) {
                pending += Pending(
                    run = { next -> call(next, label, onError, run) },
                    onError = onError,
                )
                attached = true
            }
        }
        if (core != null) {
            call(core, label, onError, run)
            return
        }
        if (!attached) {
            onError("$label failed: the core service is not attached")
            return
        }
        connect(appContext)
    }

    private fun call(
        core: ICoreService,
        label: String,
        onError: (String) -> Unit,
        run: (ICoreService) -> Unit,
    ) {
        try {
            run(core)
        } catch (error: Exception) {
            onError("$label failed: ${error.message}")
        }
    }

    private fun drain(core: ICoreService) {
        while (true) {
            var batch = emptyList<Pending>()
            var waitersToRun = emptyList<(Boolean) -> Unit>()
            var dns: String? = null
            var empty = false
            synchronized(lock) {
                if (!binding || service !== core) return
                batch = pending.toList()
                pending.clear()
                if (batch.isEmpty()) {
                    empty = true
                    ready = true
                    // A reconnected Core has no DNS state of its own. The
                    // observer only sends on a network change, so a value it
                    // sent before the restart would otherwise be lost.
                    dns = pendingDns ?: lastDns
                    pendingDns = null
                    waitersToRun = waiters.toList()
                    waiters.clear()
                }
            }
            if (empty) {
                dns?.let { value ->
                    runCatching { core.updateDns(value) }
                }
                waitersToRun.forEach { it(true) }
                return
            }
            batch.forEach { it.run(core) }
        }
    }

    private fun reapplyRcxHints(core: ICoreService, json: String) {
        if (json.length <= INLINE_LIMIT) {
            runCatching { core.setRcxHints(json) }
            return
        }
        val path = requestPath(json) ?: return
        try {
            core.setRcxHintsFile(path)
        } catch (error: Exception) {
            Log.w(TAG, "Unable to reapply Core hints: ${error.message}")
        } finally {
            deleteRequest(path)
        }
    }

    private fun failPending(message: String) {
        var failed = emptyList<Pending>()
        var abandoned = emptyList<(Boolean) -> Unit>()
        synchronized(lock) {
            failed = pending.toList()
            pending.clear()
            abandoned = waiters.toList()
            waiters.clear()
        }
        failed.forEach { pending ->
            runCatching { pending.onError(message) }
                .onFailure { Log.w(TAG, "Core failure callback threw: ${it.message}") }
        }
        abandoned.forEach { waiter ->
            runCatching { waiter(false) }
                .onFailure { Log.w(TAG, "Core waiter threw: ${it.message}") }
        }
    }

    private fun failActiveSetups(
        message: String = "Core process was lost before setup answered",
    ) {
        val setups = synchronized(lock) {
            val current = activeSetups.toList()
            activeSetups.clear()
            current
        }
        setups.forEach { setup ->
            runCatching { setup.fail(message) }
                .onFailure { Log.w(TAG, "Core setup callback threw: ${it.message}") }
        }
    }

    private fun notifyCoreLost() {
        for (listener in coreLostListeners) {
            runCatching { listener() }
        }
    }

    private fun failBinding(message: String) {
        var failed = emptyList<Pending>()
        var abandoned = emptyList<(Boolean) -> Unit>()
        var lost = false
        synchronized(lock) {
            lost = hadService
            hadService = false
            binding = false
            ready = false
            service = null
            failed = pending.toList()
            pending.clear()
            abandoned = waiters.toList()
            waiters.clear()
        }
        Log.w(TAG, message)
        runCatching { context?.unbindService(connection) }
        failActiveSetups(message)
        failed.forEach { it.onError(message) }
        abandoned.forEach { it(false) }
        if (lost) notifyCoreLost()
    }
}
