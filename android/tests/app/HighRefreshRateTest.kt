package com.rainclash

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class HighRefreshRateTest {
    private val m60 = RefreshMode(1, 1080, 2400, 60f)
    private val m90 = RefreshMode(2, 1080, 2400, 90f)
    private val m120 = RefreshMode(3, 1080, 2400, 120f)
    private val big120 = RefreshMode(4, 1440, 3200, 120f)

    @Test
    fun `picks the fastest mode of the current resolution`() {
        assertEquals(3, fastestModeId(listOf(m60, m90, m120), m60))
        assertEquals(3, fastestModeId(listOf(m60, m90, m120), m90))
    }

    @Test
    fun `never crosses to another resolution`() {
        assertEquals(3, fastestModeId(listOf(m60, m120, big120), m60))
        assertNull(fastestModeId(listOf(m60, big120), m60))
    }

    @Test
    fun `keeps the preference when the current mode is already the fastest`() {
        assertEquals(3, fastestModeId(listOf(m60, m90, m120), m120))
    }

    @Test
    fun `no choice on a display with one refresh rate`() {
        assertNull(fastestModeId(listOf(m60), m60))
        assertNull(fastestModeId(emptyList(), m60))
        val alias = RefreshMode(9, 1080, 2400, 60f)
        assertNull(fastestModeId(listOf(m60, alias), m60))
    }

    @Test
    fun `a tie keeps the current mode`() {
        val alias = RefreshMode(9, 1080, 2400, 120f)
        assertEquals(9, fastestModeId(listOf(m60, m120, alias), alias))
        assertEquals(3, fastestModeId(listOf(m60, m120, alias), m120))
    }
}
