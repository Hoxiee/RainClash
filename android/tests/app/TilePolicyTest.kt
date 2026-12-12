package com.rainclash

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TilePolicyTest {
    @Test
    fun `toggles in place with every permission granted`() {
        assertTrue(
            canStartTileInPlace(
                vpnGranted = true,
                localNetworkGranted = true,
                notificationsGranted = true,
                notificationsRefused = false,
            ),
        )
    }

    @Test
    fun `a recorded notification refusal keeps the tile in place`() {
        assertTrue(
            canStartTileInPlace(
                vpnGranted = true,
                localNetworkGranted = true,
                notificationsGranted = false,
                notificationsRefused = true,
            ),
        )
    }

    @Test
    fun `an undecided notification permission routes through the app`() {
        assertFalse(
            canStartTileInPlace(
                vpnGranted = true,
                localNetworkGranted = true,
                notificationsGranted = false,
                notificationsRefused = false,
            ),
        )
    }

    @Test
    fun `missing VPN or local network consent routes through the app`() {
        assertFalse(
            canStartTileInPlace(
                vpnGranted = false,
                localNetworkGranted = true,
                notificationsGranted = true,
                notificationsRefused = false,
            ),
        )
        assertFalse(
            canStartTileInPlace(
                vpnGranted = true,
                localNetworkGranted = false,
                notificationsGranted = true,
                notificationsRefused = false,
            ),
        )
    }
}
