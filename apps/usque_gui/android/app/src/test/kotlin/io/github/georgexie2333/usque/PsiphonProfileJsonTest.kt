package io.github.georgexie2333.usque

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PsiphonProfileJsonTest {
    private val psiphonProfile = """
        {
          "id": "00000000-0000-4000-8000-000000000001",
          "name": "Psiphon",
          "chain_exit": {
            "enabled": true,
            "source": "psiphon_vpn",
            "psiphon_region_id": "JP"
          }
        }
    """.trimIndent()

    @Test
    fun psiphonChainIsDetectedWithItsSavedRegion() {
        assertTrue(PsiphonProfileJson.isPsiphonChain(psiphonProfile))
        assertEquals("JP", PsiphonProfileJson.regionOf(psiphonProfile))
    }

    @Test
    fun automaticRegionIsAnEmptyStringNotNull() {
        val auto = psiphonProfile.replace("\"JP\"", "\"\"")
        assertTrue(PsiphonProfileJson.isPsiphonChain(auto))
        assertEquals("", PsiphonProfileJson.regionOf(auto))
    }

    @Test
    fun injectAddsTheLivePortAndKeepsEveryOtherField() {
        val injected = PsiphonProfileJson.injectSocksPort(psiphonProfile, 1080)
        val root = JSONObject(injected)
        val chain = root.getJSONObject("chain_exit")
        assertEquals(1080, chain.getInt("psiphon_socks_port"))
        assertEquals("JP", chain.getString("psiphon_region_id"))
        assertEquals("Psiphon", root.getString("name"))
        // The stored profile itself carries no port.
        assertFalse(JSONObject(psiphonProfile).getJSONObject("chain_exit").has("psiphon_socks_port"))
    }

    @Test
    fun nonPsiphonAndDisabledProfilesAreUntouched() {
        val vpnGate = psiphonProfile.replace("psiphon_vpn", "vpn_gate")
        assertFalse(PsiphonProfileJson.isPsiphonChain(vpnGate))
        assertNull(PsiphonProfileJson.regionOf(vpnGate))
        assertEquals(vpnGate, PsiphonProfileJson.injectSocksPort(vpnGate, 1080))

        val disabled = psiphonProfile.replace("\"enabled\": true", "\"enabled\": false")
        assertFalse(PsiphonProfileJson.isPsiphonChain(disabled))
        assertNull(PsiphonProfileJson.regionOf(disabled))
        assertEquals(disabled, PsiphonProfileJson.injectSocksPort(disabled, 1080))
    }

    @Test
    fun malformedJsonFailsClosedWithoutThrowing() {
        assertFalse(PsiphonProfileJson.isPsiphonChain("{not json"))
        assertNull(PsiphonProfileJson.regionOf("{not json"))
        assertEquals("{not json", PsiphonProfileJson.injectSocksPort("{not json", 1080))
        assertFalse(PsiphonProfileJson.isPsiphonChain("{}"))
        assertNull(PsiphonProfileJson.regionOf("{}"))
    }
}
