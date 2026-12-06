package com.rainclash.core

import android.app.Service
import android.content.ComponentCallbacks2
import android.content.Intent
import android.os.IBinder
import android.os.ParcelFileDescriptor
import java.io.File

/**
 * Hosts the Go core in the private `:core` process. The UI process reaches it
 * through [CoreBridge]; nothing here touches Flutter or the VPN service.
 */
class CoreService : Service() {
    @Volatile
    private var eventListener: ICoreEventListener? = null

    private val binder = object : ICoreService.Stub() {
        override fun invokeMethod(data: String?, callback: ICoreBytesCallback?) {
            if (data == null || callback == null) return
            Core.invokeMethod(data) { result ->
                deliver(callback, result ?: ByteArray(0))
            }
        }

        override fun invokeMethodFile(path: String?, callback: ICoreBytesCallback?) {
            if (path == null || callback == null) return
            val data = readRequest(path)
            if (data == null) {
                deliverError(callback, "The Core request file is not readable")
                return
            }
            Core.invokeMethod(data) { result ->
                deliver(callback, result ?: ByteArray(0))
            }
        }

        override fun quickSetup(
            initParams: String?,
            setupParams: String?,
            callback: ICoreTextCallback?,
        ) {
            if (initParams == null || setupParams == null || callback == null) return
            Core.quickSetup(initParams, setupParams) { result ->
                deliverText(callback, result.orEmpty())
            }
        }

        override fun quickSetupFile(
            initPath: String?,
            setupPath: String?,
            callback: ICoreTextCallback?,
        ) {
            if (initPath == null || setupPath == null || callback == null) return
            val initParams = readRequest(initPath)
            val setupParams = readRequest(setupPath)
            if (initParams == null || setupParams == null) {
                deliverTextError(callback, "The Core setup files are not readable")
                return
            }
            Core.quickSetup(initParams, setupParams) { result ->
                deliverText(callback, result.orEmpty())
            }
        }

        override fun setEventListener(listener: ICoreEventListener?) {
            eventListener = listener
            if (listener == null) {
                Core.updateEventListener(null)
                return
            }
            Core.updateEventListener { data ->
                runCatching { listener.onEvent(data) }
            }
        }

        override fun clearEventListener() {
            eventListener = null
            Core.updateEventListener(null)
        }

        override fun startTun(
            fd: ParcelFileDescriptor?,
            callbacks: ITunCallbacks?,
            stack: String?,
            address: String?,
            dns: String?,
            options: String?,
        ): Boolean {
            if (fd == null || callbacks == null) return false
            val raw = fd.detachFd()
            return Core.startTun(
                fd = raw,
                protect = { socket ->
                    val fd = runCatching { ParcelFileDescriptor.fromFd(socket) }.getOrNull()
                    if (fd == null) {
                        false
                    } else {
                        try {
                            callbacks.protect(fd)
                        } finally {
                            runCatching { fd.close() }
                        }
                    }
                },
                resolveUid = { protocol, source, target ->
                    runCatching {
                        callbacks.resolveUid(
                            protocol,
                            source.hostString,
                            source.port,
                            target.hostString,
                            target.port,
                        )
                    }.getOrDefault(-1)
                },
                resolvePackage = { uid ->
                    runCatching { callbacks.resolvePackage(uid) }.getOrDefault("")
                },
                stack = stack.orEmpty(),
                address = address.orEmpty(),
                dns = dns.orEmpty(),
                options = options.orEmpty(),
            )
        }

        override fun stopTun() = Core.stopTun()

        override fun setOnDemandPaused(paused: Boolean, fullStop: Boolean): Boolean =
            Core.setOnDemandPaused(paused, fullStop)

        override fun startListener() = Core.startListener()

        override fun stopListener() = Core.stopListener()

        override fun updateDns(dns: String?) = Core.updateDNS(dns.orEmpty())

        override fun resetNetwork() = Core.resetNetwork()

        override fun setRcxHints(json: String?) = Core.setRcxHints(json.orEmpty())

        override fun setRcxHintsFile(path: String?) {
            val json = readRequest(path ?: return) ?: return
            Core.setRcxHints(json)
        }

        override fun getTraffic(onlyStatisticsProxy: Boolean): String =
            Core.getTraffic(onlyStatisticsProxy)

        override fun getTotalTraffic(onlyStatisticsProxy: Boolean): String =
            Core.getTotalTraffic(onlyStatisticsProxy)

        override fun getNotificationServer(group: String?): String =
            group?.let(Core::getNotificationServer).orEmpty()
    }

    private fun readRequest(path: String): String? {
        val file = File(path)
        val allowed = runCatching {
            file.canonicalPath.startsWith(filesDir.canonicalPath + File.separator)
        }.getOrDefault(false)
        if (!allowed) return null
        return try {
            file.readText()
        } catch (_: Exception) {
            null
        } finally {
            runCatching { file.delete() }
        }
    }

    private fun deliver(callback: ICoreBytesCallback, data: ByteArray) {
        try {
            callback.onResult(data)
        } catch (error: Exception) {
            runCatching { callback.onError(error.message ?: "Core result delivery failed") }
        }
    }

    private fun deliverError(callback: ICoreBytesCallback, message: String) {
        runCatching { callback.onError(message) }
    }

    private fun deliverText(callback: ICoreTextCallback, text: String) {
        try {
            callback.onResult(text)
        } catch (error: Exception) {
            runCatching { callback.onError(error.message ?: "Core result delivery failed") }
        }
    }

    private fun deliverTextError(callback: ICoreTextCallback, message: String) {
        runCatching { callback.onError(message) }
    }

    override fun onBind(intent: Intent): IBinder = binder

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int =
        START_NOT_STICKY

    override fun onUnbind(intent: Intent?): Boolean {
        // No client means the UI process is gone; an orphan started Core must
        // not outlive the foreground service that asked to keep it.
        stopSelf()
        return super.onUnbind(intent)
    }

    override fun onLowMemory() {
        Core.forceGC()
        super.onLowMemory()
    }

    @Suppress("DEPRECATION")
    override fun onTrimMemory(level: Int) {
        if (level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW ||
            level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL
        ) {
            Core.forceGC()
        }
        super.onTrimMemory(level)
    }

    override fun onDestroy() {
        eventListener = null
        Core.updateEventListener(null)
        Core.stopListener()
        Core.stopTun()
        super.onDestroy()
    }
}
