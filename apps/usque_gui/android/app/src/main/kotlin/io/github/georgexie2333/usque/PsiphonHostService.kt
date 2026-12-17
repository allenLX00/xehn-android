package io.github.georgexie2333.usque

import android.content.Context
import ca.psiphon.PsiphonTunnel
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/** Observable snapshot of the Psiphon tunnel. Exit IP is kept apart from diagnostics. */
data class PsiphonTunnelState(
    val socksPort: Int = 0,
    val httpPort: Int = 0,
    val connecting: Boolean = false,
    val connected: Boolean = false,
    val exitAddress: String = "",
    val exitRegion: String = "",
    val clientRegion: String = "",
    val regions: List<String> = emptyList(),
    val waitingForNetwork: Boolean = false,
    val lastError: String = "",
    val lastDiagnostic: String = "",
)

/**
 * M6-R9 Psiphon: the HostService the official library calls back into.
 *
 * Verified against the shipped v2.0.43 PsiphonTunnel.java:
 * - The library takes its config from [getPsiphonConfig]; the manager stages
 *   one rendered config per start via [setPendingConfig].
 * - The library calls [bindToDevice] for every socket it dials, but ONLY
 *   when VPN mode is on (PsiphonTunnel.setVpnMode(true) before start). The
 *   default implementation throws IllegalStateException, so this override is
 *   the whole anti-loop wiring: the file descriptor is handed to
 *   VpnService.protect() via [protectSocket] and the tunnel is refused when
 *   protection fails, instead of looping Psiphon's dial-out back into its
 *   own SOCKS proxy.
 * - Notices arrive on the library's own threads. Callbacks here only mutate
 *   state and release latches; they NEVER call start/stop/reconnect on the
 *   tunnel — the library deadlocks if a callback thread blocks in Psi.stop().
 * - ClientAddress / Untunneled / UpstreamProxyError / BytesTransferred
 *   notices are excluded from the library's own diagnostic stream because
 *   they may carry private data. This class keeps the same split: the exit
 *   address lives in [PsiphonTunnelState.exitAddress] and is never appended
 *   to the diagnostic log.
 *
 * [contextProvider] is lazy so host-side unit tests can construct this class
 * without an Android Context; it is only invoked when the library asks for
 * the Context.
 */
class PsiphonHostService(
    private val contextProvider: () -> Context,
    private val protectSocket: (Int) -> Boolean,
    private val regionStore: PsiphonRegionStore,
    private val onStateChanged: ((PsiphonTunnelState) -> Unit)? = null,
    private val maxDiagnostics: Int = 200,
) : PsiphonTunnel.HostService {
    private val stateLock = Any()

    private val pendingConfig = AtomicReference<String?>(null)

    @Volatile
    private var state = PsiphonTunnelState()

    private val diagnostics = ArrayDeque<String>()

    @Volatile
    private var socksLatch = CountDownLatch(1)

    @Volatile
    private var tunnelLatch = CountDownLatch(1)

    @Volatile
    private var socksFailed = false

    @Volatile
    private var socketProtectionFailed = false

    fun hasSocksPortConflict(): Boolean = socksFailed

    fun hasSocketProtectionFailure(): Boolean = socketProtectionFailed

    fun snapshot(): PsiphonTunnelState = state

    /** Stages the rendered config the library will read on the next start. */
    fun setPendingConfig(configJson: String) {
        pendingConfig.set(configJson)
    }

    fun diagnostics(): List<String> =
        synchronized(stateLock) { diagnostics.toList() }

    /** Resets the per-attempt latches and transient state before a start. */
    fun beginAttempt() {
        socksLatch = CountDownLatch(1)
        tunnelLatch = CountDownLatch(1)
        socksFailed = false
        socketProtectionFailed = false
        updateState {
            copy(
                socksPort = 0,
                httpPort = 0,
                connecting = false,
                connected = false,
                exitAddress = "",
                exitRegion = "",
                lastError = "",
                waitingForNetwork = false,
            )
        }
    }

    /** Clears the live-tunnel fields after a stop; regions and history stay. */
    fun markStopped() {
        pendingConfig.set(null)
        updateState {
            copy(
                socksPort = 0,
                httpPort = 0,
                connecting = false,
                connected = false,
                exitAddress = "",
                exitRegion = "",
                waitingForNetwork = false,
            )
        }
    }

    fun noteError(message: String) {
        updateState { copy(lastError = message) }
    }

    fun awaitSocksPort(timeoutMs: Long): Boolean {
        if (!socksLatch.await(timeoutMs, TimeUnit.MILLISECONDS)) return false
        return !socksFailed && state.socksPort > 0
    }

    fun awaitConnected(timeoutMs: Long): Boolean {
        if (!tunnelLatch.await(timeoutMs, TimeUnit.MILLISECONDS)) return false
        return state.connected
    }

    override fun getContext(): Context = contextProvider()

    override fun getPsiphonConfig(): String =
        pendingConfig.get()
            ?: throw IllegalStateException("psiphon: no config staged for this start")

    override fun bindToDevice(fileDescriptor: Long) {
        if (fileDescriptor < 0 || fileDescriptor > Int.MAX_VALUE) {
            socketProtectionFailed = true
            throw PsiphonTunnel.Exception("psiphon: bindToDevice got an invalid fd")
        }
        val fd = fileDescriptor.toInt()
        val protected =
            try {
                protectSocket(fd)
            } catch (_: Exception) {
                socketProtectionFailed = true
                throw PsiphonTunnel.Exception("psiphon: VpnService.protect threw")
            }
        if (!protected) {
            socketProtectionFailed = true
            throw PsiphonTunnel.Exception(
                "psiphon: VpnService.protect rejected the tunnel socket; refusing to dial out unprotected",
            )
        }
    }

    override fun onDiagnosticMessage(message: String) {
        synchronized(stateLock) {
            diagnostics.addLast(message)
            while (diagnostics.size > maxDiagnostics) {
                diagnostics.removeFirst()
            }
            state = state.copy(lastDiagnostic = message)
        }
    }

    override fun onAvailableEgressRegions(regions: List<String>) {
        val normalized = PsiphonRegions.normalizeRegions(regions)
        if (normalized.isNotEmpty()) {
            regionStore.save(normalized)
            updateState { copy(regions = normalized) }
        }
    }

    override fun onSocksProxyPortInUse(port: Int) {
        socksFailed = true
        updateState { copy(lastError = "psiphon: SOCKS port $port is already in use") }
        socksLatch.countDown()
    }

    override fun onListeningSocksProxyPort(port: Int) {
        updateState { copy(socksPort = port) }
        socksLatch.countDown()
    }

    override fun onListeningHttpProxyPort(port: Int) {
        updateState { copy(httpPort = port) }
    }

    override fun onConnecting() {
        updateState { copy(connecting = true, connected = false) }
    }

    override fun onConnected() {
        updateState { copy(connected = true, connecting = false) }
        tunnelLatch.countDown()
    }

    override fun onClientAddress(address: String) {
        updateState { copy(exitAddress = address) }
    }

    override fun onConnectedServerRegion(region: String) {
        val normalized =
            try {
                PsiphonRegions.normalizeRegion(region)
            } catch (_: IllegalArgumentException) {
                region.trim().uppercase()
            }
        updateState { copy(exitRegion = normalized) }
    }

    override fun onClientRegion(region: String) {
        updateState { copy(clientRegion = region) }
    }

    override fun onUpstreamProxyError(message: String) {
        updateState { copy(lastError = "psiphon: upstream proxy error") }
    }

    override fun onStartedWaitingForNetworkConnectivity() {
        updateState { copy(waitingForNetwork = true) }
    }

    override fun onStoppedWaitingForNetworkConnectivity() {
        updateState { copy(waitingForNetwork = false) }
    }

    override fun onExiting() {
        updateState { copy(connected = false, connecting = false) }
    }

    private fun updateState(transform: PsiphonTunnelState.() -> PsiphonTunnelState) {
        val next: PsiphonTunnelState
        synchronized(stateLock) {
            state = state.transform()
            next = state
        }
        onStateChanged?.invoke(next)
    }
}
