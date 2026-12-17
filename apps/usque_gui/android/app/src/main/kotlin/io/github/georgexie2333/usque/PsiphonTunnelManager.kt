package io.github.georgexie2333.usque

import android.content.Context
import ca.psiphon.PsiphonTunnel
import java.io.File
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket

/**
 * Thin seam over the official library so the manager is unit-testable on
 * the host JVM, where libgojni.so cannot load. Production uses
 * [RealPsiphonTunnelControl]; tests inject a fake.
 */
interface PsiphonTunnelControl {
    fun setVpnMode(enabled: Boolean)
    fun startTunneling(embeddedServerEntries: String)
    fun stop()
    fun restartPsiphon()
    fun reconnectPsiphon()
}

/** Production adapter: direct calls into ca.psiphon.PsiphonTunnel. */
class RealPsiphonTunnelControl(private val tunnel: PsiphonTunnel) : PsiphonTunnelControl {
    override fun setVpnMode(enabled: Boolean) {
        tunnel.setVpnMode(enabled)
    }

    override fun startTunneling(embeddedServerEntries: String) {
        tunnel.startTunneling(embeddedServerEntries)
    }

    override fun stop() {
        tunnel.stop()
    }

    override fun restartPsiphon() {
        tunnel.restartPsiphon()
    }

    override fun reconnectPsiphon() {
        tunnel.reconnectPsiphon()
    }
}

/** Result of [PsiphonTunnelManager.start] / [PsiphonTunnelManager.restart]. */
data class PsiphonStartOutcome(
    val started: Boolean,
    val reason: String?,
    val state: PsiphonTunnelState,
    /** The region actually requested after guarding ("" = automatic). */
    val region: String,
    val failure: PsiphonStartupFailure? = null,
)

/**
 * M6-R9 Psiphon: owns the tunnel lifecycle for the Phase-1 foundation.
 *
 * What Phase 2 (method handler + data plane) calls:
 * - [PsiphonTunnelManager.create] to build the manager from a Context.
 * - [start] / [stop] / [restart] / [reconnect] / [snapshot] /
 *   [availableRegions] / [waitForSocks] / [waitForTunnel].
 *
 * Threading (hard rules from the library):
 * - [start], [stop], [restart] and [reconnect] must NEVER be called from a
 *   PsiphonTunnel.HostService callback thread: stop() blocks in Psi.stop()
 *   waiting for the controller, which waits for the notice callback.
 * - [start] blocks the calling thread for up to SOCKS_WAIT_MS +
 *   TUNNEL_WAIT_MS (42s worst case). Call it from a background thread,
 *   never from the platform/UI thread.
 *
 * Underlay decision (Phase 1): DIRECT dial + VpnService.protect().
 * The Rust engine exposes no local SOCKS/HTTP proxy Psiphon could dial out
 * through — its SOCKS5 frontend is an inbound listener whose traffic flows
 * through the tunnel, so using it as Psiphon's underlay would be circular.
 * The Windows underlay (mihomo's local SOCKS) has no Android equivalent.
 * Concretely: UpstreamProxyUrl is rendered as "" and the library is put in
 * VPN mode, so every socket it dials goes through bindToDevice ->
 * VpnService.protect() and bypasses the tunnel. Limitation, stated
 * plainly: on networks that block direct Psiphon protocols, the tunnel may
 * fail to establish (the same caveat the Windows psiphon.go comment records
 * for an empty upstream). Routing Psiphon's dial-out through the WARP
 * tunnel instead would need engine (Rust) work and is out of Phase-1 scope.
 *
 * The library provides ONLY a local SOCKS/HTTP proxy on 127.0.0.1. It does
 * NOT do whole-device routing — that is Phase 2's data-plane wiring, which
 * reads the live port from [snapshot] (never the picked port: the library
 * reports the port it actually bound via onListeningSocksProxyPort).
 *
 * Region changes are Stop + Start with a new config. There is no runtime
 * setEgressRegion; restartPsiphon() would re-read the config, but a full
 * stop/start is used so the SOCKS port is re-picked and the old tunnel is
 * fully torn down first.
 */
class PsiphonTunnelManager(
    contextProvider: () -> Context,
    private val assetReader: () -> String?,
    private val dataRootDirectory: File,
    private val regionStore: PsiphonRegionStore,
    private val protectSocket: (Int) -> Boolean,
    private val controlFactory: (PsiphonTunnel.HostService) -> PsiphonTunnelControl =
        { hostService -> RealPsiphonTunnelControl(PsiphonTunnel.newPsiphonTunnel(hostService)) },
    private val pickPort: () -> Int = { pickFreePort() },
    private val onStateChanged: ((PsiphonTunnelState) -> Unit)? = null,
) {
    companion object {
        /** Mirrors the Windows psiphonSocksWait (connect.go). */
        const val SOCKS_WAIT_MS = 12_000L

        /** Mirrors the Windows psiphonTunnelWait (connect.go). */
        const val TUNNEL_WAIT_MS = 30_000L

        const val ASSET_NAME = PsiphonConfig.ASSET_NAME

        /**
         * Same path the library itself defaults to
         * (PsiphonTunnel.defaultDataRootDirectory): the app-private
         * <files>/ca.psiphon.PsiphonTunnel.tunnel-core. Set explicitly in
         * the rendered config so the base file's Windows path can never
         * survive onto Android.
         */
        fun defaultDataRootDirectory(context: Context): File =
            context.getFileStreamPath("ca.psiphon.PsiphonTunnel.tunnel-core")

        /** Asks the OS for an unused localhost TCP port (Windows pickFreePort). */
        fun pickFreePort(): Int {
            ServerSocket(0, 0, InetAddress.getByName("127.0.0.1")).use { socket ->
                return socket.localPort
            }
        }

        /**
         * Production constructor. [protectSocket] is normally
         * `{ vpnService.protect(it) }` from the live UsqueVpnService; the
         * manager never holds the service itself.
         */
        fun create(
            context: Context,
            protectSocket: (Int) -> Boolean,
            onStateChanged: ((PsiphonTunnelState) -> Unit)? = null,
        ): PsiphonTunnelManager {
            val appContext = context.applicationContext
            val regionStore =
                PsiphonRegionStore(File(appContext.filesDir, PsiphonRegions.CACHE_FILE_NAME))
            return PsiphonTunnelManager(
                contextProvider = { appContext },
                assetReader = {
                    try {
                        appContext.assets.open(ASSET_NAME).bufferedReader().use { it.readText() }
                    } catch (_: IOException) {
                        null
                    }
                },
                dataRootDirectory = defaultDataRootDirectory(appContext),
                regionStore = regionStore,
                protectSocket = protectSocket,
                onStateChanged = onStateChanged,
            )
        }
    }

    private val hostService =
        PsiphonHostService(
            contextProvider = contextProvider,
            protectSocket = protectSocket,
            regionStore = regionStore,
            onStateChanged = onStateChanged,
        )

    private val startLock = Any()

    @Volatile
    private var control: PsiphonTunnelControl? = null

    @Volatile
    private var running = false

    fun snapshot(): PsiphonTunnelState = hostService.snapshot()

    fun diagnostics(): List<String> = hostService.diagnostics()

    fun isRunning(): Boolean = running

    /**
     * Regions the picker can offer: the cached discovered set, or the
     * 12-country fallback before anything has been discovered.
     */
    fun availableRegions(): List<String> =
        PsiphonRegions.effectiveRegions(regionStore.load())

    fun waitForSocks(timeoutMs: Long = SOCKS_WAIT_MS): Boolean =
        hostService.awaitSocksPort(timeoutMs)

    fun waitForTunnel(timeoutMs: Long = TUNNEL_WAIT_MS): Boolean =
        hostService.awaitConnected(timeoutMs)

    /**
     * Starts the tunnel for [region] ("" = automatic). Blocks up to 42s.
     * On any failure the tunnel is stopped again so the caller never
     * believes it is connected on a dead listener.
     */
    fun start(region: String = ""): PsiphonStartOutcome {
        synchronized(startLock) {
            if (running) {
                return failed(PsiphonStartupFailure.ALREADY_RUNNING, region)
            }
            val guarded = PsiphonRegions.guardRegion(region, regionStore.load())
            if (guarded.dropped) {
                hostService.noteError(
                    "psiphon: region ${region.trim().uppercase()} is no longer offered; using automatic",
                )
            }
            val baseConfig = try {
                assetReader()
            } catch (_: Exception) {
                null
            } ?: return failed(PsiphonStartupFailure.CONFIG_MISSING, guarded.region)
            if (!preparePsiphonDataRoot(dataRootDirectory)) {
                return failed(PsiphonStartupFailure.DATA_ROOT, guarded.region)
            }
            val socksPort =
                try {
                    pickPort()
                } catch (_: Exception) {
                    return failed(PsiphonStartupFailure.SOCKS_PORT, guarded.region)
                }
            val rendered =
                try {
                    PsiphonConfig.render(
                        PsiphonConfig.Request(
                            baseConfigJson = baseConfig,
                            dataRootDirectory = dataRootDirectory.absolutePath,
                            socksPort = socksPort,
                            egressRegion = guarded.region,
                            upstreamProxyUrl = "",
                        ),
                    )
                } catch (_: IllegalArgumentException) {
                    return failed(PsiphonStartupFailure.CONFIG_INVALID, guarded.region)
                }
            hostService.beginAttempt()
            hostService.setPendingConfig(rendered)
            val tunnelControl =
                try {
                    controlFactory(hostService).also { control = it }
                } catch (_: Exception) {
                    hostService.markStopped()
                    return failed(PsiphonStartupFailure.LIBRARY, guarded.region)
                } catch (_: LinkageError) {
                    hostService.markStopped()
                    return failed(PsiphonStartupFailure.LIBRARY, guarded.region)
                }
            try {
                // VPN mode FIRST: only then does the library route its own
                // sockets through bindToDevice -> VpnService.protect().
                tunnelControl.setVpnMode(true)
                tunnelControl.startTunneling("")
            } catch (_: Exception) {
                stopLocked()
                return failed(PsiphonStartupFailure.START, guarded.region)
            } catch (_: LinkageError) {
                stopLocked()
                return failed(PsiphonStartupFailure.LIBRARY, guarded.region)
            }
            running = true
            try {
                if (!hostService.awaitSocksPort(SOCKS_WAIT_MS)) {
                    val failure = if (hostService.hasSocksPortConflict()) {
                        PsiphonStartupFailure.SOCKS_PORT
                    } else {
                        PsiphonStartupFailure.SOCKS_TIMEOUT
                    }
                    stopLocked()
                    return failed(failure, guarded.region)
                }
                if (!hostService.awaitConnected(TUNNEL_WAIT_MS)) {
                    // Capture evidence before stop clears the live state. A
                    // rejected socket is evidence, not proof every dial failed.
                    val failure = when {
                        hostService.hasSocketProtectionFailure() -> PsiphonStartupFailure.SOCKET_PROTECTION
                        snapshot().waitingForNetwork -> PsiphonStartupFailure.NETWORK_WAIT
                        else -> PsiphonStartupFailure.TUNNEL_TIMEOUT
                    }
                    stopLocked()
                    return failed(failure, guarded.region)
                }
            } catch (_: InterruptedException) {
                stopLocked()
                Thread.currentThread().interrupt()
                return failed(PsiphonStartupFailure.INTERRUPTED, guarded.region)
            }
            try {
                regionStore.refreshFromDataStore(dataRootDirectory)
            } catch (_: Exception) {
                // Best effort only; the notice path already cached regions.
            }
            return PsiphonStartOutcome(
                started = true,
                reason = null,
                state = snapshot(),
                region = guarded.region,
            )
        }
    }

    fun stop() {
        synchronized(startLock) {
            stopLocked()
        }
    }

    /** Region change = full Stop + Start with a new config. */
    fun restart(region: String = ""): PsiphonStartOutcome {
        stop()
        return start(region)
    }

    /** Asks the live tunnel to reconnect without a full restart. */
    fun reconnect(): Boolean {
        val tunnelControl = control ?: return false
        if (!running) return false
        return try {
            tunnelControl.reconnectPsiphon()
            true
        } catch (_: Exception) {
            hostService.noteError("psiphon: reconnect failed")
            false
        }
    }

    private fun stopLocked() {
        val tunnelControl = control
        control = null
        running = false
        if (tunnelControl != null) {
            try {
                tunnelControl.stop()
            } catch (_: Exception) {
                // Stop is best effort; the state is already "not running".
            } catch (_: LinkageError) {
                // Native linkage failed; do not report a live tunnel.
            }
        }
        hostService.markStopped()
    }

    private fun failed(
        failure: PsiphonStartupFailure,
        region: String,
    ): PsiphonStartOutcome {
        hostService.noteError(failure.message)
        return PsiphonStartOutcome(
            started = false,
            reason = failure.message,
            state = snapshot(),
            region = region,
            failure = failure,
        )
    }
}
