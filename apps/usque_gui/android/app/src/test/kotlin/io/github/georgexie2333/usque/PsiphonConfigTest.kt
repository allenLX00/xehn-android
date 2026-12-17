package io.github.georgexie2333.usque

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * M6-R9 Psiphon config rendering.
 *
 * The fixture mirrors the REAL client.config schema exactly — same 32 keys,
 * same JSON types (fake values throughout; no real credential is used here).
 * The key-set test guards against schema drift: if the real file gains a
 * key, this test forces the fixture (and the renderer review) to follow.
 */
class PsiphonConfigTest {
    companion object {
        // Fake values, same shapes as the real file. The Windows-style
        // DataRootDirectory and localhost UpstreamProxyURL are deliberate:
        // they are exactly what the renderer must override on Android.
        fun fixtureJson(): String =
            JSONObject()
                .put("Authorizations", JSONArray())
                .put("ClientPlatform", "Windows_FakePlatform")
                .put("ClientVersion", "123")
                .put("DataRootDirectory", "C:\\Fake\\Psiphon\\Data")
                .put("DeviceRegion", "JP")
                .put("EgressRegion", "")
                .put("EmitDiagnosticNetworkParameters", true)
                .put("EmitDiagnosticNotices", true)
                .put("EmitServerAlerts", true)
                .put("EnableFeedbackUpload", true)
                .put("EnableUpgradeDownload", true)
                .put("FeedbackEncryptionPublicKey", "fake-feedback-key")
                .put("FeedbackUploadURLs", JSONArray().put(JSONObject().put("url", "https://example.invalid/feedback")))
                .put("LocalHttpProxyPort", 0)
                .put("LocalSocksProxyPort", 20001)
                .put("MigrateDataStoreDirectory", "")
                .put("MigrateObfuscatedServerListDownloadDirectory", "")
                .put("MigrateRemoteServerListDownloadFilename", "")
                .put("MigrateUpgradeDownloadFilename", "")
                .put("NetworkID", "fake-network-id-0000000000000000")
                .put(
                    "ObfuscatedServerListRootURLs",
                    JSONArray().put(JSONObject().put("url", "https://example.invalid/osl")),
                )
                .put("PropagationChannelId", "fake-channel-0001")
                .put("RemoteServerListSignaturePublicKey", "fake-remote-list-key")
                .put(
                    "RemoteServerListURLs",
                    JSONArray().put(JSONObject().put("url", "https://example.invalid/server-list")),
                )
                .put("ServerEntrySignaturePublicKey", "fake-server-entry-key")
                .put("SponsorId", "fake-sponsor-0001")
                .put("UpgradeDownloadClientVersionHeader", "fake-upgrade-header")
                .put(
                    "UpgradeDownloadURLs",
                    JSONArray().put(JSONObject().put("url", "https://example.invalid/upgrade")),
                )
                .put("UseIndistinguishableTLS", true)
                .put("UpstreamProxyURL", "socks5://127.0.0.1:1080")
                .put(
                    "LimitTunnelProtocols",
                    JSONArray(
                        listOf(
                            "OSSH",
                            "TLS-OSSH",
                            "SHADOWSOCKS-OSSH",
                            "UNFRONTED-MEEK-OSSH",
                            "UNFRONTED-MEEK-HTTPS-OSSH",
                            "UNFRONTED-MEEK-SESSION-TICKET-OSSH",
                            "FRONTED-MEEK-OSSH",
                            "FRONTED-MEEK-HTTP-OSSH",
                        ),
                    ),
                )
                .toString()

        val expectedKeys: Set<String> =
            setOf(
                "Authorizations",
                "ClientPlatform",
                "ClientVersion",
                "DataRootDirectory",
                "DeviceRegion",
                "EgressRegion",
                "EmitDiagnosticNetworkParameters",
                "EmitDiagnosticNotices",
                "EmitServerAlerts",
                "EnableFeedbackUpload",
                "EnableUpgradeDownload",
                "FeedbackEncryptionPublicKey",
                "FeedbackUploadURLs",
                "LocalHttpProxyPort",
                "LocalSocksProxyPort",
                "MigrateDataStoreDirectory",
                "MigrateObfuscatedServerListDownloadDirectory",
                "MigrateRemoteServerListDownloadFilename",
                "MigrateUpgradeDownloadFilename",
                "NetworkID",
                "ObfuscatedServerListRootURLs",
                "PropagationChannelId",
                "RemoteServerListSignaturePublicKey",
                "RemoteServerListURLs",
                "ServerEntrySignaturePublicKey",
                "SponsorId",
                "UpgradeDownloadClientVersionHeader",
                "UpgradeDownloadURLs",
                "UseIndistinguishableTLS",
                "UpstreamProxyURL",
                "LimitTunnelProtocols",
            )

        fun render(
            base: String = fixtureJson(),
            dataRoot: String = "/data/data/io.github.georgexie2333.usque/files/ca.psiphon.PsiphonTunnel.tunnel-core",
            socksPort: Int = 45678,
            region: String = "jp",
        ): JSONObject =
            JSONObject(
                PsiphonConfig.render(
                    PsiphonConfig.Request(
                        baseConfigJson = base,
                        dataRootDirectory = dataRoot,
                        socksPort = socksPort,
                        egressRegion = region,
                    ),
                ),
            )
    }

    @Test
    fun fixtureMatchesTheRealClientConfigKeySet() {
        val keys = JSONObject(fixtureJson()).keys().asSequence().toSet()
        assertEquals(expectedKeys, keys)
    }

    @Test
    fun windowsDataRootDirectoryIsOverriddenWithTheAndroidPath() {
        val rendered = render()
        assertEquals(
            "/data/data/io.github.georgexie2333.usque/files/ca.psiphon.PsiphonTunnel.tunnel-core",
            rendered.getString("DataRootDirectory"),
        )
    }

    @Test
    fun socksPortIsThePickedPortAndHttpProxyIsDisabled() {
        val rendered = render(socksPort = 45678)
        assertEquals(45678, rendered.getInt("LocalSocksProxyPort"))
        assertEquals(0, rendered.getInt("LocalHttpProxyPort"))
        assertTrue(rendered.getBoolean("DisableLocalHTTPProxy"))
    }

    @Test
    fun windowsUpstreamProxyIsClearedAndOnlyOneSpellingRemains() {
        val rendered = render()
        assertFalse(rendered.has("UpstreamProxyURL"))
        assertEquals("", rendered.getString("UpstreamProxyUrl"))
    }

    @Test
    fun migrateKeysAreDeleted() {
        val rendered = render()
        for (key in listOf(
            "MigrateDataStoreDirectory",
            "MigrateObfuscatedServerListDownloadDirectory",
            "MigrateRemoteServerListDownloadFilename",
            "MigrateUpgradeDownloadFilename",
        )) {
            assertFalse(key, rendered.has(key))
        }
    }

    @Test
    fun credentialsAndServerListsSurviveRendering() {
        val rendered = render()
        assertEquals("fake-channel-0001", rendered.getString("PropagationChannelId"))
        assertEquals("fake-sponsor-0001", rendered.getString("SponsorId"))
        assertEquals(1, rendered.getJSONArray("RemoteServerListURLs").length())
        assertEquals("fake-remote-list-key", rendered.getString("RemoteServerListSignaturePublicKey"))
        assertEquals(0, rendered.getJSONArray("Authorizations").length())
    }

    @Test
    fun egressRegionIsUppercasedAndEmptyStaysAutomatic() {
        assertEquals("JP", render(region = "jp").getString("EgressRegion"))
        assertEquals("", render(region = "").getString("EgressRegion"))
        assertEquals("DE", render(region = " DE ").getString("EgressRegion"))
    }

    @Test
    fun diagnosticNoticesAreEnabled() {
        assertTrue(render().getBoolean("EmitDiagnosticNotices"))
        assertFalse(render().getBoolean("EmitDiagnosticNetworkParameters"))
    }

    @Test
    fun configuredProtocolListIsKept() {
        assertEquals(8, render().getJSONArray("LimitTunnelProtocols").length())
    }

    @Test
    fun missingProtocolListFallsBackToTheV1TcpSet() {
        val base = JSONObject(fixtureJson()).apply { remove("LimitTunnelProtocols") }.toString()
        val rendered = render(base = base)
        val protocols = rendered.getJSONArray("LimitTunnelProtocols")
        assertEquals(PsiphonConfig.defaultTunnelProtocols.size, protocols.length())
        for (i in 0 until protocols.length()) {
            assertEquals(PsiphonConfig.defaultTunnelProtocols[i], protocols.getString(i))
        }
    }

    @Test
    fun missingPropagationChannelIdIsRejected() {
        val base = JSONObject(fixtureJson()).apply { remove("PropagationChannelId") }.toString()
        assertThrows(IllegalArgumentException::class.java) { render(base = base) }
    }

    @Test
    fun missingSponsorIdIsRejected() {
        val base = JSONObject(fixtureJson()).apply { put("SponsorId", "   ") }.toString()
        assertThrows(IllegalArgumentException::class.java) { render(base = base) }
    }

    @Test
    fun nonNumericClientVersionIsRejected() {
        val base = JSONObject(fixtureJson()).apply { put("ClientVersion", "1.2.3") }.toString()
        assertThrows(IllegalArgumentException::class.java) { render(base = base) }
    }

    @Test
    fun serverListWithoutSignatureKeyIsRejected() {
        val base =
            JSONObject(fixtureJson()).apply {
                remove("RemoteServerListSignaturePublicKey")
            }.toString()
        assertThrows(IllegalArgumentException::class.java) { render(base = base) }
    }

    @Test
    fun malformedRegionIsRejected() {
        assertThrows(IllegalArgumentException::class.java) { render(region = "JPN") }
        assertThrows(IllegalArgumentException::class.java) { render(region = "J1") }
    }

    @Test
    fun outOfRangeSocksPortIsRejected() {
        assertThrows(IllegalArgumentException::class.java) { render(socksPort = 0) }
        assertThrows(IllegalArgumentException::class.java) { render(socksPort = 70000) }
    }

    @Test
    fun invalidJsonIsRejected() {
        assertThrows(IllegalArgumentException::class.java) { render(base = "{not json") }
    }
}
