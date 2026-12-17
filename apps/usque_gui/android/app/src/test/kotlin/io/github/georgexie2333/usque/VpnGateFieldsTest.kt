package io.github.georgexie2333.usque

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class VpnGateFieldsTest {
    @Test
    fun qualitySurvivesServiceRoundTripOnlyForAConfirmedExit() {
        val report = JSONObject().put("ipv4", "112.136.1.215").put("ippure_score", 3).put("ping0_shared", "1-10")
        val gate = JSONObject().put("stage", "connected").put("generation", 7).put("exit_quality", report)
        val wire = JSONObject(requireNotNull(VpnGateFields.status(gate))).toString()
        val quality = VpnGateFields.decodeStatus(wire)?.get("exit_quality") as? Map<*, *>
        assertEquals(3, quality?.get("ippure_score"))
        assertEquals("1-10", quality?.get("ping0_shared"))
        assertFalse(requireNotNull(VpnGateFields.stoppedStatus(gate)).contains("exit_quality"))
        gate.put("stage", "reconnecting")
        assertNull(VpnGateFields.status(gate)?.get("exit_quality"))
        gate.put("stage", "connected")
        report.put("ping0_shared", "1000-10000")
        assertNull(VpnGateFields.status(gate)?.get("exit_quality"))
    }

    @Test
    fun regionSelectionOnlyForwardsValidatedMetadata() {
        val id = "v1:" + "a".repeat(64)
        val server = JSONObject().put("id", id).put("openvpn_config_base64", "hidden")
        val row = JSONObject().put("id", id).put("latency_ms", 40).put("server", server)
        val raw = JSONObject().put("probe_path", "warp").put("picking", false).put("probes", JSONArray().put(row))
        val result = VpnGateFields.probes(raw.toString())
        assertFalse(result.toString().contains("hidden"))
        row.put("latency_ms", 0)
        assertTrue(runCatching { VpnGateFields.probes(raw.toString()) }.isFailure)
    }

    @Test
    fun warpProbeOnlyReturnsValidatedMetadata() {
        val id = "v1:" + "a".repeat(64)
        val raw =
            JSONObject()
                .put("probe_path", "warp")
                .put(
                    "probes",
                    JSONArray().put(JSONObject().put("id", id).put("latency_ms", 27).put("config", "hidden")),
                )
        val result = VpnGateFields.probes(raw.toString())
        assertEquals(listOf(mapOf("id" to id, "latency_ms" to 27)), result["probes"])
        assertTrue(runCatching { VpnGateFields.probes(raw.put("probe_path", "physical").toString()) }.isFailure)
    }

    @Test
    fun stoppedFailureCannotKeepThePreviousWarpConnectionOrAssignmentVisible() {
        val source =
            JSONObject()
                .put("stage", "connected")
                .put("warp_stage", "connected")
                .put("generation", 19)
                .put("failure", "authentication")
                .put("current_server", JSONObject().put("id", "saved-node"))
                .put("network", JSONObject().put("ipv4", "10.8.0.2"))
        val stopped = VpnGateFields.decodeStatus(VpnGateFields.stoppedStatus(source))!!
        assertEquals("error", stopped["stage"])
        assertEquals("disconnected", stopped["warp_stage"])
        assertEquals("authentication", stopped["failure"])
        assertEquals("saved-node", (stopped["current_server"] as Map<*, *>)["id"])
        assertNull(stopped["network"])
        assertNull(VpnGateFields.stoppedStatus(JSONObject().put("stage", "disabled")))
    }

    @Test
    fun poolAndFavoriteMetadataAreAllowlistedIndependently() {
        val node =
            JSONObject()
                .put(
                    "id",
                    "node",
                ).put("pool", JSONObject().put("tcp_status", "unknown").put("config", "hidden"))
                .put("favorite", JSONObject().put("config_sha256", "saved-hash").put("openvpn_config_base64", "hidden"))
        val wire =
            VpnGateFields.directory(
                JSONObject()
                    .put("servers", JSONArray().put(node))
                    .put("countries", JSONArray())
                    .put("favorite_count", 1)
                    .put("source_fetched_at", "2026-09-13T00:00:00.000Z")
                    .put(
                        "node_progress",
                        JSONObject().put("operation_id", "operation").put("stage", "preparing").put("config", "hidden"),
                    ).toString(),
            )
        val server = (wire["servers"] as List<*>).single() as Map<*, *>
        assertEquals(mapOf("tcp_status" to "unknown"), server["pool"])
        assertEquals(mapOf("config_sha256" to "saved-hash"), server["favorite"])
        assertEquals(1, wire["favorite_count"])
        assertEquals(mapOf("operation_id" to "operation", "stage" to "preparing"), wire["node_progress"])
    }

    @Test
    fun directoryOnlyExportsMetadataAndRetainsMissingMetrics() {
        val server =
            JSONObject()
                .put("id", "v1:one")
                .put("ip", "203.0.113.1")
                .put("config_sha256", "hash")
                .put("ping_ms", JSONObject.NULL)
                .put("openvpn_config_base64", "must-not-cross-bridge")
        val wire =
            VpnGateFields.directory(
                JSONObject()
                    .put("servers", JSONArray().put(server))
                    .put("countries", JSONArray())
                    .put("saved_server", server)
                    .put("cached", true)
                    .toString(),
            )
        val node = (wire["servers"] as List<*>).single() as Map<*, *>
        assertFalse(node.containsKey("openvpn_config_base64"))
        assertEquals("hash", node["config_sha256"])
        assertNull(node["ping_ms"])
        assertEquals(node, wire["saved_server"])
        assertEquals(true, wire["cached"])
    }

    @Test
    fun tcpProbePortCrossesBridgeOnlyAsValidIntegerMetadata() {
        for (value in listOf(443, 65535, 0, -1, 65536, "443", 443.5, JSONObject.NULL)) {
            val source = JSONObject().put("tcp_probe_port", value).put("openvpn_config_base64", "hidden")
            val wire =
                VpnGateFields.directory(
                    JSONObject().put("servers", JSONArray().put(source)).put("countries", JSONArray()).toString(),
                )
            val node = (wire["servers"] as List<*>).single() as Map<*, *>
            if (value is Int && value in 1..65535) {
                assertEquals(value, node["tcp_probe_port"])
            } else {
                assertFalse(node.containsKey("tcp_probe_port"))
            }
            assertFalse(node.containsKey("openvpn_config_base64"))
        }
    }

    @Test
    fun statusRoundTripKeepsIndependentStagesAndIpv4OnlyNetwork() {
        val raw =
            JSONObject()
                .put("stage", "configuring_network")
                .put("warp_stage", "connected")
                .put("generation", 19)
                .put("secret", "hidden")
                .put(
                    "network",
                    JSONObject()
                        .put("ipv4", "10.8.0.2")
                        .put("ipv6", JSONObject.NULL)
                        .put("mtu", 1400)
                        .put("dns_servers", JSONArray().put("1.1.1.1")),
                )
        val snapshot = ServiceSnapshotState()
        snapshot.applyNativeSnapshot(JSONObject().put("phase", "reconnecting").put("vpn_gate", raw))
        val decoded = VpnGateFields.decodeStatus(snapshot.vpnGateJson)!!
        assertEquals("connected", decoded["warp_stage"])
        assertEquals("configuring_network", decoded["stage"])
        assertEquals(19, decoded["generation"])
        assertFalse(decoded.containsKey("secret"))
        assertNull((decoded["network"] as Map<*, *>)["ipv6"])
        snapshot.reset("disconnected")
        assertNull(snapshot.vpnGateJson)
    }

    @Test
    fun malformedOrOversizedStatusIsRejected() {
        assertNull(VpnGateFields.decodeStatus("{"))
        assertNull(VpnGateFields.decodeStatus(" ".repeat(16 * 1024 + 1)))
        assertTrue(
            runCatching {
                val nodes = JSONArray()
                repeat(101) { nodes.put(JSONObject()) }
                VpnGateFields.directory(JSONObject().put("servers", nodes).put("countries", JSONArray()).toString())
            }.isFailure,
        )
    }

    @Test
    fun protonReasonSurvivesBothBridgeDirectionsWithoutRemoteDescriptions() {
        val reason =
            JSONObject()
                .put(
                    "kind",
                    "certificate",
                ).put("code", 86102)
                .put("http_status", JSONObject.NULL)
                .put("description", "private token")
        val source = JSONObject().put("stage", "error").put("failure", JSONObject().put("proton", reason))
        val bridged = VpnGateFields.status(source)!!
        val restored = VpnGateFields.decodeStatus(JSONObject(bridged).toString())!!
        val publicReason = ((restored["failure"] as Map<*, *>)["proton"] as Map<*, *>)
        assertEquals("certificate", publicReason["kind"])
        assertEquals(86102L, publicReason["code"])
        assertFalse(publicReason.containsKey("description"))
        assertFalse(JSONObject(restored).toString().contains("private token"))
        for (invalid in listOf(-1, 4294967296L, 1.5, "86102")) {
            reason.put("code", invalid)
            assertNull(VpnGateFields.status(source)!!["failure"])
        }
        reason.put("code", 86102).put("http_status", 700)
        assertNull(VpnGateFields.status(source)!!["failure"])
    }
}
