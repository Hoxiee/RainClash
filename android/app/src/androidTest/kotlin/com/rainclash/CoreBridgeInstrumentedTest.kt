package com.rainclash

import android.app.Application
import android.os.ParcelFileDescriptor
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rainclash.core.CoreBridge
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import org.junit.After
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Exercises the real :core process and the AIDL bridge on a device. */
@RunWith(AndroidJUnit4::class)
class CoreBridgeInstrumentedTest {
    private val context = ApplicationProvider.getApplicationContext<Application>()
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val lost = CountDownLatch(1)
    private val coreLost = { lost.countDown() }

    @After
    fun removeCoreLostListener() {
        CoreBridge.removeCoreLostListener(coreLost)
    }

    @Test
    fun reconnectsAfterTheCoreProcessDies() {
        connect().get(15, TimeUnit.SECONDS)
        val firstPid = requireNotNull(waitForCorePid())

        CoreBridge.addCoreLostListener(coreLost)
        shell("am crash --user 0 $firstPid")
        assertTrue("Core loss was not reported", lost.await(15, TimeUnit.SECONDS))
        waitForCorePidGone(firstPid)

        connect().get(15, TimeUnit.SECONDS)
        val secondPid = requireNotNull(waitForCorePid())
        assertNotEquals(firstPid, secondPid)
    }

    @Test
    fun stagesLargeRequestsAndCleansTheSpool() {
        connect().get(15, TimeUnit.SECONDS)
        val data = """{"method":"getCoreInfo","arguments":null}""" + " ".repeat(250_000)
        val result = AtomicReference<ByteArray?>()
        val error = AtomicReference<String?>()
        val done = CountDownLatch(1)
        CoreBridge.invokeMethod(
            data,
            onResult = {
                result.set(it)
                done.countDown()
            },
            onError = {
                error.set(it)
                done.countDown()
            },
        )
        assertTrue("Core did not answer the large request", done.await(20, TimeUnit.SECONDS))
        assertTrue("Large request failed: ${error.get()}", error.get() == null)
        assertTrue(String(result.get()!!).contains("rainCoreVersion"))

        val spool = File(context.filesDir, "core-requests")
        assertTrue(
            "Request files were not cleaned",
            spool.listFiles().isNullOrEmpty(),
        )
    }

    @Test
    fun spoolsLargeRcxHints() {
        connect().get(15, TimeUnit.SECONDS)
        val hints = "{\"screen\":true,\"padding\":\"" + "x".repeat(250_000) + "\"}"
        CoreBridge.setRcxHints(hints)
        Thread.sleep(1_000)
        val spool = File(context.filesDir, "core-requests")
        assertTrue(
            "Large hints were not cleaned",
            spool.listFiles().isNullOrEmpty(),
        )
    }

    private fun connect() = java.util.concurrent.CompletableFuture<Boolean>().also { future ->
        CoreBridge.connect(context) { connected -> future.complete(connected) }
    }

    private fun waitForCorePid(): Int? {
        repeat(30) {
            val pid = shell("pidof ${context.packageName}:core")
                .trim()
                .lineSequence()
                .mapNotNull { it.toIntOrNull() }
                .firstOrNull()
            if (pid != null) return pid
            Thread.sleep(100)
        }
        return null
    }

    private fun waitForCorePidGone(pid: Int) {
        repeat(50) {
            if (shell("pidof ${context.packageName}:core").trim().isEmpty()) return
            if (!shell("test -d /proc/$pid && echo present").trim().contains("present")) {
                return
            }
            Thread.sleep(100)
        }
    }

    private fun shell(command: String): String {
        val descriptor = instrumentation.uiAutomation.executeShellCommand(command)
        return ParcelFileDescriptor.AutoCloseInputStream(descriptor).use {
            it.readBytes().toString(Charsets.UTF_8)
        }
    }
}
