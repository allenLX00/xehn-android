package io.github.georgexie2333.usque

import org.json.JSONArray
import org.json.JSONObject

/**
 * M6-R9 Psiphon: renders the runtime config for the official tunnel-core
 * library (ca.psiphon:psiphontunnel:2.0.43) from the official client.config.
 *
 * The base config is the user's own Psiphon credentials file (SponsorId,
 * PropagationChannelId, server-list URLs and signature keys). Rendering
 * overlays only the runtime fields, mirroring the Windows client's
 * buildPsiphonConfig (psiphon.go) — the credentials themselves are never
 * altered, logged, or written anywhere by this code.
 *
 * Verified against the shipped v2.0.43 PsiphonTunnel.java:
 * - The library takes the config from HostService.getPsiphonConfig() and
 *   runs its own buildPsiphonConfig over it. That step only sets
 *   DataRootDirectory when it is ABSENT, so this renderer MUST set it
 *   explicitly: the base file carries a Windows path that would otherwise
 *   survive onto Android and break the tunnel.
 * - The library overwrites DeviceRegion and ClientPlatform itself, so the
 *   base file's values for those keys are left alone (harmless).
 * - The library re-adds Migrate* keys pointing at the app-private filesDir
 *   when they are absent. Rendering deletes the base file's Migrate* keys
 *   (mirroring Windows: never adopt a foreign datastore); the library's
 *   re-added paths point at our own filesDir, which is empty on first run,
 *   so migration is a no-op.
 * - The library only honours a fixed SOCKS port it is told about; the port
 *   is picked per start (see PsiphonTunnelManager.pickFreePort) and baked
 *   in here, so Phase 2 can render its side before Psiphon starts.
 *
 * Pure logic: no Android framework calls, fully unit-testable on the host.
 */
object PsiphonConfig {
    const val ASSET_NAME = "psiphon-client-config.json"

    /**
     * TCP-only tunnel-protocol set, mirroring the Windows V1 list. Only used
     * when the base config carries no LimitTunnelProtocols of its own.
     */
    val defaultTunnelProtocols: List<String> =
        listOf(
            "OSSH",
            "TLS-OSSH",
            "SHADOWSOCKS-OSSH",
            "UNFRONTED-MEEK-OSSH",
            "UNFRONTED-MEEK-HTTPS-OSSH",
            "UNFRONTED-MEEK-SESSION-TICKET-OSSH",
            "FRONTED-MEEK-OSSH",
            "FRONTED-MEEK-HTTP-OSSH",
        )

    private val migrateKeys =
        listOf(
            "MigrateDataStoreDirectory",
            "MigrateObfuscatedServerListDownloadDirectory",
            "MigrateRemoteServerListDownloadFilename",
            "MigrateUpgradeDownloadFilename",
        )

    data class Request(
        val baseConfigJson: String,
        val dataRootDirectory: String,
        val socksPort: Int,
        val egressRegion: String,
        /**
         * Underlay proxy for Psiphon's own dial-out. Empty means direct.
         * Android Phase 1 always passes "" (see PsiphonTunnelManager):
         * the engine exposes no local SOCKS/HTTP proxy Psiphon could dial
         * through, and the base file's localhost SOCKS URL belongs to the
         * Windows install and does not exist here.
         */
        val upstreamProxyUrl: String = "",
    )

    /**
     * Renders the config the library will receive. Throws
     * IllegalArgumentException on a base config that can never establish a
     * tunnel (missing credentials, malformed version/region/port) so the
     * caller fails closed instead of starting a dead tunnel.
     */
    fun render(request: Request): String {
        val json =
            try {
                JSONObject(request.baseConfigJson)
            } catch (error: Exception) {
                throw IllegalArgumentException("psiphon: base config is not valid JSON", error)
            }
        require(request.dataRootDirectory.isNotBlank()) { "psiphon: dataRootDirectory must not be blank" }
        require(request.socksPort in 1..65535) { "psiphon: socksPort ${request.socksPort} is out of range" }
        val region = PsiphonRegions.normalizeRegion(request.egressRegion)

        // Commit() requirements: without these the tunnel discovers zero
        // servers. Authorizations MAY be empty (no validation) — not checked.
        val channelId = json.optString("PropagationChannelId", "").trim()
        require(channelId.isNotEmpty()) { "psiphon: base config has no PropagationChannelId" }
        val sponsorId = json.optString("SponsorId", "").trim()
        require(sponsorId.isNotEmpty()) { "psiphon: base config has no SponsorId" }

        // ClientVersion, when present as a string, must be purely numeric.
        val version = json.opt("ClientVersion")
        if (version is String && version.isNotBlank()) {
            require(version.all { it.isDigit() }) {
                "psiphon: ClientVersion must be a pure numeric string"
            }
        } else if (version != null && version !== JSONObject.NULL && version !is Number) {
            throw IllegalArgumentException("psiphon: ClientVersion must be a numeric string")
        }

        // A non-empty server-list URL set without its signature key cannot
        // be trusted; refuse instead of fetching an unverified list.
        val serverListUrls = json.optJSONArray("RemoteServerListURLs")
        if (serverListUrls != null && serverListUrls.length() > 0) {
            require(json.optString("RemoteServerListSignaturePublicKey", "").isNotBlank()) {
                "psiphon: RemoteServerListURLs is set but RemoteServerListSignaturePublicKey is missing"
            }
        }

        // Runtime overlays (Windows buildPsiphonConfig order).
        json.put("LocalSocksProxyPort", request.socksPort)
        json.put("LocalHttpProxyPort", 0)
        // Port 0 requests an ephemeral listener, not a disabled HTTP proxy.
        // This host only consumes the SOCKS listener.
        json.put("DisableLocalHTTPProxy", true)
        json.put("DataRootDirectory", request.dataRootDirectory)
        for (key in migrateKeys) {
            json.remove(key)
        }
        // Single spelling only: Go's JSON matching is case-insensitive, so
        // keeping both "UpstreamProxyURL" (base file) and "UpstreamProxyUrl"
        // would leave the winner ambiguous. The base file's value points at
        // a Windows-local SOCKS listener that does not exist on Android.
        json.remove("UpstreamProxyURL")
        json.put("UpstreamProxyUrl", request.upstreamProxyUrl)
        json.put("EmitDiagnosticNotices", true)
        json.put("EmitDiagnosticNetworkParameters", false)
        json.put("EgressRegion", region)
        val protocols = json.optJSONArray("LimitTunnelProtocols")
        if (protocols == null || protocols.length() == 0) {
            json.put("LimitTunnelProtocols", JSONArray(defaultTunnelProtocols))
        }
        return json.toString()
    }
}
