package com.rainclash

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import com.rainclash.common.GlobalState
import com.rainclash.common.intent
import com.rainclash.core.CoreBridge
import com.rainclash.service.ManagedService
import com.rainclash.service.NetworkObserver
import com.rainclash.service.ProxyService
import com.rainclash.service.ServiceConfig
import com.rainclash.service.TelegramProxy
import com.rainclash.service.VpnService
import com.rainclash.service.models.VpnOptions
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.resume

object ServiceController {
    private val lock = Mutex()
    private var binding: ManagedServiceBinding? = null

    init {
        CoreBridge.addCoreLostListener {
            GlobalState.launch {
                val token = ServiceState.captureRequestToken()
                val wasRunning = lock.withLock {
                    if (runtime == null) {
                        reapplyTelegramProxy()
                        return@withLock false
                    }
                    GlobalState.log("Core process was lost")
                    tearDownServices()
                    release()
                    reapplyTelegramProxy()
                    true
                }
                if (wasRunning) {
                    ServiceState.handleServiceLost(token)
                }
            }
        }
    }

    @Volatile
    internal var runtime: ServiceRuntime? = null
        private set

    private fun clearBinding() {
        binding?.unbind()
        binding = null
    }

    // The Core listens exactly while a run exists, so every path that ends one closes it.
    private fun release() {
        clearBinding()
        runtime = null
        ServiceConfig.onDemandPaused.value = false
        CoreBridge.stopListener()
    }

    fun invokeMethod(
        data: String,
        callback: (ByteArray) -> Unit,
        onError: (String) -> Unit,
    ): Result<Unit> = runCatching {
        CoreBridge.invokeMethod(data, callback, onError)
    }

    suspend fun quickSetup(
        initParams: String,
        setupParams: String,
    ): Result<String> = runCatching {
        NetworkObserver.start()
        check(connectCore()) { "Core service is not connected" }
        val response = withTimeoutOrNull(CORE_SETUP_TIMEOUT_MILLIS) {
            suspendCancellableCoroutine { continuation ->
                CoreBridge.quickSetup(
                    initParams = initParams,
                    setupParams = setupParams,
                    onResult = { result ->
                        if (continuation.isActive) continuation.resume(result)
                    },
                    onError = { message ->
                        if (continuation.isActive) continuation.resume(message)
                    },
                )
            }
        }
        response ?: "Core setup timed out"
    }

    fun setEventListener(callback: ((ByteArray) -> Unit)?): Result<Unit> = runCatching {
        CoreBridge.setEventListener(callback)
    }

    suspend fun start(options: VpnOptions): Boolean = lock.withLock {
        if (!connectCore()) {
            GlobalState.log("Unable to connect to the core process")
            return@withLock false
        }
        VpnUserStop.clear()
        ServiceConfig.updateVpnOptions(options)
        val nextIntent = if (options.enable) {
            VpnService::class.intent
        } else {
            ProxyService::class.intent
        }

        if (binding?.component != nextIntent.component) {
            if (binding != null) {
                tearDownServices(recordUserStop = false)
            }
            lateinit var nextBinding: ManagedServiceBinding
            nextBinding = ManagedServiceBinding(nextIntent) { message ->
                handleServiceDisconnected(nextBinding, message)
            }
            binding = nextBinding
            nextBinding.bind().onFailure { error ->
                GlobalState.log("Unable to bind background service: $error")
                release()
                return@withLock false
            }
        }

        val currentBinding = binding ?: return@withLock false
        val result = currentBinding.useService { service -> service.start() }
        if (result.isFailure) {
            GlobalState.log("Unable to start background service: ${result.exceptionOrNull()}")
            currentBinding.stopIfConnected()
                .onFailure { error ->
                    GlobalState.log("Unable to clean up failed background service start: $error")
                }
            release()
            return@withLock false
        }

        CoreBridge.startListener()
        runtime = ServiceRuntime(
            vpn = options.enable,
            startedAtMillis = runtime?.startedAtMillis ?: System.currentTimeMillis(),
        )
        reapplyTelegramProxy()
        true
    }

    // TelegramProxyService survives a Core restart; hand its desired state to the new Core.
    private fun reapplyTelegramProxy() {
        TelegramProxy.desiredParams?.let(TelegramProxy::invoke)
    }

    suspend fun setOnDemandPaused(paused: Boolean, fullStop: Boolean): Boolean = lock.withLock {
        if (runtime == null) return@withLock false
        val result = binding?.useService { it.setOnDemandPaused(paused, fullStop) }
        val applied = result?.getOrNull() == true
        if (applied) {
            ServiceConfig.onDemandPaused.value = paused
            if (paused && ServiceConfig.vpnOptions?.onDemandCloseConnections == true) {
                CoreBridge.invokeMethod(
                    "{\"method\":\"closeConnections\",\"arguments\":null}",
                    onResult = {},
                    onError = { error -> GlobalState.log("Unable to close connections: $error") },
                )
            }
        }
        applied
    }

    suspend fun stop() = lock.withLock {
        tearDownServices()
        release()
    }

    private suspend fun tearDownServices(recordUserStop: Boolean = true) {
        binding?.useService { service -> service.stop() }
            ?.onFailure { error ->
                GlobalState.log("Unable to stop background service: $error")
            }
        clearBinding()
        stopServices(recordUserStop)
    }

    // A service the system started itself — always-on VPN, or the sticky restart
    // after the process was killed — outlives every binding this process holds, so
    // unbinding alone leaves the tunnel up while the app reports it stopped.
    private fun stopServices(recordUserStop: Boolean = true) {
        if (recordUserStop) VpnUserStop.record()
        listOf(VpnService::class.intent, ProxyService::class.intent).forEach { intent ->
            runCatching { GlobalState.application.stopService(intent) }
                .onFailure { error ->
                    GlobalState.log("Unable to stop ${intent.component?.className}: $error")
                }
        }
    }

    // The core process normally binds during engine startup; native starts
    // (Always-on VPN, QS tile) can reach the service first.
    private suspend fun connectCore(): Boolean =
        withTimeoutOrNull(CORE_CONNECT_TIMEOUT_MILLIS) {
            suspendCancellableCoroutine { continuation ->
                CoreBridge.connect(GlobalState.application) { connected ->
                    if (continuation.isActive) continuation.resume(connected)
                }
            }
        } ?: false

    private const val CORE_CONNECT_TIMEOUT_MILLIS = 10_000L
    private const val CORE_SETUP_TIMEOUT_MILLIS = 60_000L

    private fun handleServiceDisconnected(
        disconnectedBinding: ManagedServiceBinding,
        message: String,
    ) {
        val token = ServiceState.captureRequestToken()
        GlobalState.launch {
            val wasCurrent = lock.withLock {
                if (binding !== disconnectedBinding) {
                    return@withLock false
                }
                GlobalState.log("Background service disconnected: $message")
                release()
                true
            }
            if (wasCurrent) {
                ServiceState.handleServiceLost(token)
            }
        }
    }
}

private class ManagedServiceBinding(
    private val intent: Intent,
    private val onDisconnected: (String) -> Unit,
) : ServiceConnection {
    val component: ComponentName?
        get() = intent.component

    private val serviceState = MutableStateFlow<Result<ManagedService>?>(null)

    @Volatile
    private var isBound = false

    suspend fun bind(): Result<Unit> = runCatching {
        withContext(Dispatchers.Main.immediate) {
            serviceState.value = null
            isBound = GlobalState.application.bindService(
                intent,
                this@ManagedServiceBinding,
                Context.BIND_AUTO_CREATE,
            )
            check(isBound) { "bindService() failed" }
        }
    }

    suspend fun <R> useService(
        connectionTimeoutMillis: Long = 5_000,
        block: suspend (ManagedService) -> R,
    ): Result<R> = runCatching {
        val service = withTimeout(connectionTimeoutMillis) {
            serviceState.filterNotNull().first().getOrThrow()
        }
        withContext(Dispatchers.Default) {
            block(service)
        }
    }

    suspend fun stopIfConnected(): Result<Unit> = runCatching {
        val service = serviceState.value?.getOrNull() ?: return@runCatching
        withContext(Dispatchers.Default) {
            service.stop()
        }
    }

    fun unbind() {
        serviceState.value = null
        if (!isBound) return
        isBound = false
        Handler(Looper.getMainLooper()).post {
            runCatching {
                GlobalState.application.unbindService(this)
            }.onFailure { error ->
                GlobalState.log("Unable to unbind background service: $error")
            }
        }
    }

    override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
        runCatching {
            when (binder) {
                is VpnService.LocalBinder -> binder.service
                is ProxyService.LocalBinder -> binder.service
                null -> error("Binder is empty")
                else -> error("Unsupported service binder: ${binder.javaClass.name}")
            }
        }.onSuccess { service ->
            serviceState.value = Result.success(service)
        }.onFailure { error ->
            disconnect(error.message.orEmpty())
        }
    }

    override fun onServiceDisconnected(name: ComponentName?) {
        disconnect("Service disconnected")
    }

    override fun onBindingDied(name: ComponentName?) {
        disconnect("Service binding died")
    }

    override fun onNullBinding(name: ComponentName?) {
        disconnect("Service returned an empty binder")
    }

    private fun disconnect(message: String) {
        serviceState.value = Result.failure(IllegalStateException(message))
        onDisconnected(message)
    }
}
