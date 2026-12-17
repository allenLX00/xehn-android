package io.github.georgexie2333.usque

import ca.psiphon.PsiphonTunnel
import java.io.File
import java.net.ServerSocket
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** M6-R9 Psiphon manager: lifecycle, waits, region guard and protect wiring. */
class PsiphonTunnelManagerTest {
    private enum class Behavior { CONNECT, SOCKS_ONLY, NEVER, START_THROWS, PORT_CONFLICT }

    private class FakeControl(private val behavior: Behavior) : PsiphonTunnelControl {
        val calls = ArrayList<String>()
        var stopCalls = 0
        var reconnectCalls = 0
        var lastConfig: String? = null
        var rootExistedAtStart = false
        private var host: PsiphonTunnel.HostService? = null

        fun attach(hostService: PsiphonTunnel.HostService) {
            host = hostService
        }

        override fun setVpnMode(enabled: Boolean) {
            calls.add("setVpnMode=$enabled")
        }

        override fun startTunneling(embeddedServerEntries: String) {
            calls.add("startTunneling")
            lastConfig = host?.getPsiphonConfig()
            rootExistedAtStart = lastConfig?.let {
                File(JSONObject(it).getString("DataRootDirectory")).isDirectory
            } ?: false
            when (behavior) {
                Behavior.CONNECT -> {
                    Thread {
                        Thread.sleep(50)
                        host?.onListeningSocksProxyPort(45123)
                        host?.onConnected()
                    }.start()
                }
                Behavior.SOCKS_ONLY -> {
                    Thread {
                        Thread.sleep(50)
                        host?.onListeningSocksProxyPort(45123)
                    }.start()
                }
                Behavior.NEVER -> Unit
                Behavior.START_THROWS -> throw IllegalStateException("private synthetic exception")
                Behavior.PORT_CONFLICT -> host?.onSocksProxyPortInUse(45123)
            }
        }

        override fun stop() {
            calls.add("stop")
            stopCalls++
        }

        override fun restartPsiphon() {
            calls.add("restartPsiphon")
        }

        override fun reconnectPsiphon() {
            calls.add("reconnectPsiphon")
            reconnectCalls++
        }
    }

    private fun manager(
        behavior: Behavior = Behavior.CONNECT,
        asset: String? = PsiphonConfigTest.fixtureJson(),
        cachedRegions: List<String> = emptyList(),
        pickPort: () -> Int = { 45678 },
        suppliedRoot: File? = null,
    ): Pair<PsiphonTunnelManager, FakeControl> {
        val dir = File(System.getProperty("java.io.tmpdir"), "psiphon-mgr-${System.nanoTime()}")
        dir.mkdirs()
        // The host must create the root, not the test fixture.
        val dataRoot = suppliedRoot ?: File(dir, "tunnel-core")
        val store = PsiphonRegionStore(File(dir, PsiphonRegions.CACHE_FILE_NAME))
        if (cachedRegions.isNotEmpty()) store.save(cachedRegions)
        val fake = FakeControl(behavior)
        val manager =
            PsiphonTunnelManager(
                contextProvider = { throw IllegalStateException("no Android Context on the host JVM") },
                assetReader = { asset },
                dataRootDirectory = dataRoot,
                regionStore = store,
                protectSocket = { true },
                controlFactory = { host ->
                    fake.attach(host)
                    fake
                },
                pickPort = pickPort,
            )
        return manager to fake
    }

    @Test
    fun startConnectsReportsTheLivePortAndSetsVpnModeFirst() {
        val (manager, fake) = manager()
        val outcome = manager.start("jp")
        assertTrue(outcome.reason ?: "failed", outcome.started)
        assertEquals("JP", outcome.region)
        assertEquals(45123, manager.snapshot().socksPort)
        assertTrue(manager.snapshot().connected)
        assertTrue(manager.isRunning())
        assertTrue(fake.calls.indexOf("setVpnMode=true") < fake.calls.indexOf("startTunneling"))
        val config = JSONObject(requireNotNull(fake.lastConfig))
        assertEquals("JP", config.getString("EgressRegion"))
        assertEquals(45678, config.getInt("LocalSocksProxyPort"))
        assertTrue(config.getString("DataRootDirectory").endsWith("tunnel-core"))
        assertTrue(File(config.getString("DataRootDirectory")).isDirectory)
        manager.stop()
    }

    @Test
    fun startDropsARegionTheServerListNoLongerOffers() {
        val (manager, fake) = manager(cachedRegions = listOf("DE", "FR", "US"))
        val outcome = manager.start("JP")
        assertTrue(outcome.started)
        assertEquals("", outcome.region)
        assertEquals("", JSONObject(requireNotNull(fake.lastConfig)).getString("EgressRegion"))
        manager.stop()
    }

    @Test
    fun startWithoutTheAssetFailsWithoutStarting() {
        val (manager, fake) = manager(asset = null)
        val outcome = manager.start("JP")
        assertFalse(outcome.started)
        assertTrue(outcome.reason.orEmpty().contains("missing"))
        assertEquals(PsiphonStartupFailure.CONFIG_MISSING, outcome.failure)
        assertFalse(fake.calls.contains("startTunneling"))
    }

    @Test
    fun startWithInvalidConfigFailsWithoutStarting() {
        val (manager, fake) = manager(asset = "{}")
        val outcome = manager.start("JP")
        assertFalse(outcome.started)
        assertTrue(outcome.reason.orEmpty().contains("invalid config"))
        assertEquals(PsiphonStartupFailure.CONFIG_INVALID, outcome.failure)
        assertFalse(fake.calls.contains("startTunneling"))
    }

    @Test
    fun socksTimeoutStopsTheTunnel() {
        val (manager, fake) = manager(behavior = Behavior.NEVER)
        val outcome = manager.start("JP")
        assertFalse(outcome.started)
        assertTrue(outcome.reason.orEmpty().contains("SOCKS"))
        assertEquals(PsiphonStartupFailure.SOCKS_TIMEOUT, outcome.failure)
        assertEquals(1, fake.stopCalls)
        assertFalse(manager.isRunning())
    }

    @Test
    fun tunnelTimeoutStopsTheTunnel() {
        val (manager, fake) = manager(behavior = Behavior.SOCKS_ONLY)
        val outcome = manager.start("JP")
        assertFalse(outcome.started)
        assertTrue(outcome.reason.orEmpty().contains("tunnel"))
        assertEquals(PsiphonStartupFailure.TUNNEL_TIMEOUT, outcome.failure)
        assertEquals(1, fake.stopCalls)
        assertFalse(manager.isRunning())
    }

    @Test
    fun secondStartWhileRunningIsRejected() {
        val (manager, _) = manager()
        assertTrue(manager.start("JP").started)
        val second = manager.start("DE")
        assertFalse(second.started)
        assertTrue(second.reason.orEmpty().contains("already running"))
        manager.stop()
    }

    @Test
    fun stopClearsTheLiveState() {
        val (manager, fake) = manager()
        assertTrue(manager.start("JP").started)
        manager.stop()
        assertFalse(manager.isRunning())
        assertEquals(1, fake.stopCalls)
        assertFalse(manager.snapshot().connected)
        assertEquals(0, manager.snapshot().socksPort)
    }

    @Test
    fun restartChangesRegionWithAFullStopAndStart() {
        val (manager, fake) = manager()
        assertTrue(manager.start("JP").started)
        val outcome = manager.restart("DE")
        assertTrue(outcome.started)
        assertEquals("DE", outcome.region)
        assertEquals("DE", JSONObject(requireNotNull(fake.lastConfig)).getString("EgressRegion"))
        assertEquals(2, fake.calls.count { it == "startTunneling" })
        assertTrue(fake.stopCalls >= 1)
        manager.stop()
    }

    @Test
    fun reconnectDelegatesAndRefusesWhenStopped() {
        val (manager, fake) = manager()
        assertFalse(manager.reconnect())
        assertTrue(manager.start("JP").started)
        assertTrue(manager.reconnect())
        assertEquals(1, fake.reconnectCalls)
        manager.stop()
        assertFalse(manager.reconnect())
    }

    @Test
    fun availableRegionsFallBackBeforeDiscovery() {
        val (manager, _) = manager()
        assertEquals(PsiphonRegions.fallbackRegions, manager.availableRegions())
    }

    @Test
    fun coldStartCreatesExplicitDataRootBeforeStartingCore() {
        val dir = java.nio.file.Files.createTempDirectory("psiphon-cold").toFile()
        try {
            val root = File(dir, "missing/tunnel-core")
            val (manager, fake) = manager(suppliedRoot = root)
            assertFalse(root.exists())
            try {
                assertTrue(manager.start().started)
                assertTrue(root.isDirectory)
                assertTrue(fake.rootExistedAtStart)
                assertEquals(
                    root.absolutePath,
                    JSONObject(requireNotNull(fake.lastConfig)).getString("DataRootDirectory"),
                )
            } finally {
                manager.stop()
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun fileAtDataRootFailsClosedBeforeCoreStart() {
        val dir = java.nio.file.Files.createTempDirectory("psiphon-file").toFile()
        try {
            val root = File(dir, "tunnel-core").apply { writeText("keep") }
            val (manager, fake) = manager(suppliedRoot = root)
            val outcome = manager.start()
            assertFalse(outcome.started)
            assertEquals(PsiphonStartupFailure.DATA_ROOT, outcome.failure)
            assertEquals("keep", root.readText())
            assertTrue(fake.calls.isEmpty())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun startExceptionStopsPartialTunnelWithoutExposingExceptionText() {
        val (manager, fake) = manager(behavior = Behavior.START_THROWS)
        val outcome = manager.start()
        assertFalse(outcome.started)
        assertEquals(PsiphonStartupFailure.START, outcome.failure)
        assertEquals(1, fake.stopCalls)
        assertFalse(manager.isRunning())
        assertFalse(outcome.reason.orEmpty().contains("private synthetic exception"))
    }

    @Test
    fun portConflictIsNotReportedAsTunnelTimeout() {
        val (manager, fake) = manager(behavior = Behavior.PORT_CONFLICT)
        val outcome = manager.start()
        assertFalse(outcome.started)
        assertEquals(PsiphonStartupFailure.SOCKS_PORT, outcome.failure)
        assertEquals(1, fake.stopCalls)
    }

    @Test
    fun pickFreePortReturnsABindablePort() {
        val port = PsiphonTunnelManager.pickFreePort()
        assertTrue(port in 1..65535)
        ServerSocket(port).use { /* bindable: the pick really was free */ }
    }
}
