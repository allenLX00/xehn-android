package io.github.georgexie2333.usque

import org.json.JSONObject

/**
 * M6-R9 Psiphon: pure profile-JSON helpers for the connect hook in
 * [UsqueVpnService]. Kept separate from the service so the injection shape
 * is unit-testable: the live SOCKS port is injected into `chain_exit` at
 * connect time and never persisted (the stored profile keeps no port).
 */
internal object PsiphonProfileJson {
    /** True when the profile selects an enabled Psiphon chain exit. */
    fun isPsiphonChain(profileJson: String): Boolean {
        val chain = chainExit(profileJson) ?: return false
        return chain.optString("source") == "psiphon_vpn" &&
            chain.optBoolean("enabled")
    }

    /**
     * The saved region ("" = automatic). Null when the profile is not a
     * Psiphon chain. The raw value is returned as-is; callers normalise it
     * with [PsiphonRegions.normalizeRegion] before starting the tunnel.
     */
    fun regionOf(profileJson: String): String? {
        val chain = chainExit(profileJson) ?: return null
        if (chain.optString("source") != "psiphon_vpn" ||
            !chain.optBoolean("enabled")
        ) {
            return null
        }
        return chain.optString("psiphon_region_id", "")
    }

    /**
     * Returns the profile JSON with the live SOCKS port injected into
     * `chain_exit.psiphon_socks_port`. Non-Psiphon profiles and malformed
     * JSON are returned unchanged.
     */
    fun injectSocksPort(profileJson: String, port: Int): String {
        if (!isPsiphonChain(profileJson)) return profileJson
        return try {
            val root = JSONObject(profileJson)
            root.optJSONObject("chain_exit")?.put("psiphon_socks_port", port)
            root.toString()
        } catch (_: Exception) {
            profileJson
        }
    }

    private fun chainExit(profileJson: String): JSONObject? {
        return try {
            JSONObject(profileJson).optJSONObject("chain_exit")
        } catch (_: Exception) {
            null
        }
    }
}
