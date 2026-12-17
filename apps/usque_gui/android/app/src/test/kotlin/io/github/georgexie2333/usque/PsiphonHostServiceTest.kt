package io.github.georgexie2333.usque

import ca.psiphon.PsiphonTunnel
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** M6-R9 Psiphon HostService: notice handling and the protect() wiring. */
class PsiphonHostServiceTest {
    private fun service(
        protect: (Int) -> Boolean = { true },
        regionStore: PsiphonRegionStore = PsiphonRegionStore(
            File(System.getProperty("java.io.tmpdir"), "psiphon-host-${System.nanoTime()}.json"),
        ),
        onStateChanged: ((PsiphonTunnelState) -> Unit)? = null,
    ): PsiphonHostService =
        PsiphonHostService(
            contextProvider = { throw IllegalStateException("no Android Context on the host JVM") },
            protectSocket = protect,
            regionStore = regionStore,
            onStateChanged = onStateChanged,
        )

    @Test
    fun bindToDeviceProtectsTheSocket() {
        var protectedFd = -1
        val host = service(protect = { fd -> protectedFd = fd; true })
        host.bindToDevice(42L)
        assertEquals(42, protectedFd)
    }

    @Test
    fun bindToDeviceRefusesWhenProtectFails() {
        val host = service(protect = { false })
        assertThrows(PsiphonTunnel.Exception::class.java) { host.bindToDevice(7L) }
    }

    @Test
    fun bindToDeviceRejectsInvalidDescriptors() {
        val host = service()
        assertThrows(PsiphonTunnel.Exception::class.java) { host.bindToDevice(-1L) }
        assertThrows(PsiphonTunnel.Exception::class.java) { host.bindToDevice(Long.MAX_VALUE) }
    }

    @Test
    fun configIsUnavailableUntilStaged() {
        val host = service()
        assertThrows(IllegalStateException::class.java) { host.getPsiphonConfig() }
        host.setPendingConfig("{\"SponsorId\":\"fake\"}")
        assertEquals("{\"SponsorId\":\"fake\"}", host.getPsiphonConfig())
    }

    @Test
    fun socksPortNoticeReleasesTheSocksWait() {
        val host = service()
        host.beginAttempt()
        Thread {
            Thread.sleep(50)
            host.onListeningSocksProxyPort(45123)
        }.start()
        assertTrue(host.awaitSocksPort(5_000))
        assertEquals(45123, host.snapshot().socksPort)
    }

    @Test
    fun socksPortInUseFailsTheSocksWait() {
        val host = service()
        host.beginAttempt()
        Thread {
            Thread.sleep(50)
            host.onSocksProxyPortInUse(45123)
        }.start()
        assertFalse(host.awaitSocksPort(5_000))
        assertTrue(host.snapshot().lastError.contains("45123"))
    }

    @Test
    fun connectedNoticeReleasesTheTunnelWait() {
        val host = service()
        host.beginAttempt()
        Thread {
            Thread.sleep(50)
            host.onConnecting()
            host.onConnected()
        }.start()
        assertTrue(host.awaitConnected(5_000))
        assertTrue(host.snapshot().connected)
        assertFalse(host.snapshot().connecting)
    }

    @Test
    fun regionsNoticeIsNormalisedCachedAndPublished() {
        val dir = File(System.getProperty("java.io.tmpdir"), "psiphon-host-regions-${System.nanoTime()}")
        dir.mkdirs()
        val store = PsiphonRegionStore(File(dir, PsiphonRegions.CACHE_FILE_NAME))
        val host = service(regionStore = store)
        host.onAvailableEgressRegions(listOf("us", " JP ", "DE", "us", "x", "JP"))
        assertEquals(listOf("DE", "JP", "US"), host.snapshot().regions)
        assertEquals(listOf("DE", "JP", "US"), store.load())
    }

    @Test
    fun exitAddressIsKeptOutOfDiagnostics() {
        val host = service()
        host.onClientAddress("203.0.113.7")
        host.onConnectedServerRegion("jp")
        host.onDiagnosticMessage("Tunnels: {\"count\":1}")
        assertEquals("203.0.113.7", host.snapshot().exitAddress)
        assertEquals("JP", host.snapshot().exitRegion)
        assertFalse(host.diagnostics().any { it.contains("203.0.113.7") })
        assertEquals(listOf("Tunnels: {\"count\":1}"), host.diagnostics())
    }

    @Test
    fun diagnosticsAreBounded() {
        val host = service()
        repeat(5) { host.onDiagnosticMessage("message $it") }
        // Default cap is 200; a 3-cap host keeps only the newest three.
        val capped =
            PsiphonHostService(
                contextProvider = { throw IllegalStateException("no Context") },
                protectSocket = { true },
                regionStore = PsiphonRegionStore(
                    File(System.getProperty("java.io.tmpdir"), "psiphon-diag-${System.nanoTime()}.json"),
                ),
                maxDiagnostics = 3,
            )
        repeat(5) { capped.onDiagnosticMessage("message $it") }
        assertEquals(listOf("message 2", "message 3", "message 4"), capped.diagnostics())
        assertEquals("message 4", capped.snapshot().lastDiagnostic)
    }

    @Test
    fun beginAttemptResetsTransientState() {
        val host = service()
        host.onListeningSocksProxyPort(45123)
        host.onConnected()
        host.onClientAddress("203.0.113.7")
        host.beginAttempt()
        val state = host.snapshot()
        assertEquals(0, state.socksPort)
        assertFalse(state.connected)
        assertEquals("", state.exitAddress)
        assertFalse(host.awaitSocksPort(100))
    }

    @Test
    fun protectionFailureEvidenceAndWaitingStateResetForNextAttempt() {
        val host = service(protect = { false })
        host.beginAttempt()
        assertThrows(PsiphonTunnel.Exception::class.java) { host.bindToDevice(7L) }
        assertTrue(host.hasSocketProtectionFailure())
        host.onStartedWaitingForNetworkConnectivity()
        assertTrue(host.snapshot().waitingForNetwork)
        host.beginAttempt()
        assertFalse(host.hasSocketProtectionFailure())
        assertFalse(host.snapshot().waitingForNetwork)
    }

    @Test
    fun stopClearsStagedConfig() {
        val host = service()
        host.setPendingConfig("{}")
        host.markStopped()
        assertThrows(IllegalStateException::class.java) { host.getPsiphonConfig() }
    }

    @Test
    fun exitingClearsConnectedState() {
        val host = service()
        host.onConnected()
        host.onExiting()
        assertFalse(host.snapshot().connected)
    }
}
