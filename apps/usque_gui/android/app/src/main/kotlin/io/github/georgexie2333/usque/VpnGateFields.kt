package io.github.georgexie2333.usque

import org.json.JSONArray
import org.json.JSONObject

/** Metadata-only bridge; OpenVPN configuration bytes never enter Flutter. */
internal object VpnGateFields {
    fun decodeStatus(raw: String?): Map<String, Any?>? =
        raw?.takeIf { it.length <= 16 * 1024 }?.let { runCatching { status(JSONObject(it)) }.getOrNull() }

    fun stoppedStatus(source: JSONObject?): String? =
        status(source)
            ?.takeUnless { it["stage"] == "disabled" }
            ?.toMutableMap()
            ?.apply {
                remove("exit_quality")
                put("stage", "error")
                put("warp_stage", "disconnected")
                put("network", null)
            }?.let { JSONObject(it).toString() }

    private val serverKeys =
        setOf(
            "id",
            "hostname",
            "ip",
            "country_code",
            "country_name",
            "score",
            "ping_ms",
            "speed_bps",
            "num_vpn_sessions",
            "config_sha256",
            "unsupported_reason",
        )

    private fun fields(
        source: JSONObject,
        keys: Set<String>,
    ): Map<String, Any?> =
        source
            .keys()
            .asSequence()
            .filter { it in keys }
            .associateWith { convert(source.opt(it)) }

    private fun server(source: JSONObject): Map<String, Any?> =
        fields(source, serverKeys).toMutableMap().apply {
            // Only expose the validated numeric port, never profile contents.
            val probePort = source.opt("tcp_probe_port")
            if (probePort is Int && probePort in 1..65535) {
                put("tcp_probe_port", probePort)
            }
            put(
                "pool",
                source.optJSONObject("pool")?.let {
                    fields(
                        it,
                        setOf(
                            "first_seen_at",
                            "last_seen_at",
                            "present_in_latest_source",
                            "tcp_status",
                            "tcp_checked_at",
                            "tcp_connect_ms",
                            "in_pool",
                        ),
                    )
                },
            )
            put(
                "favorite",
                source.optJSONObject("favorite")?.let {
                    fields(it, setOf("config_sha256", "saved_at_unix_ms", "latest_config_sha256"))
                },
            )
        }

    private fun exitQuality(gate: JSONObject): Map<String, Any>? {
        if (gate.optString("stage") != "connected" || gate.optLong("generation") <= 0L) return null
        val report = gate.optJSONObject("exit_quality") ?: return null
        val address = report.optString("ipv4")
        val octets = address.split('.')
        if (octets.size != 4 || octets.any { (it.toIntOrNull() ?: -1) !in 0..255 }) return null
        val score = report.opt("ippure_score") as? Int ?: return null
        if (score !in 0..9) return null
        val shared = report.optString("ping0_shared")
        val bounds = shared.split('-')
        if (bounds.size !in 1..2 || bounds.any { it.length !in 1..2 || it.any { c -> c !in '0'..'9' } }) return null
        val lower = bounds.first().toInt()
        val upper = bounds.last().toInt()
        if (lower !in 1..10 || upper !in lower..10) return null
        return mapOf("ipv4" to address, "ippure_score" to score, "ping0_shared" to shared)
    }

    fun status(source: JSONObject?): Map<String, Any?>? =
        source?.let {
            fields(
                it,
                setOf(
                    "stage",
                    "generation",
                    "failure",
                    "warp_stage",
                    "dns_unavailable",
                    "tcp_connect_verified",
                    "proxy_udp",
                    "final_dns_transport",
                    "active_endpoint",
                    "attempt_count",
                    "candidate_count",
                    "attempt_failures",
                ),
            ).toMutableMap().apply {
                put("failure", gateFailure(it.opt("failure")))
                exitQuality(it)?.let { report -> put("exit_quality", report) }
                put("current_server", it.optJSONObject("current_server")?.let { node -> server(node) })
                put("current_profile", ChainProfileFields.summary(it.optJSONObject("current_profile")))
                put(
                    "attempting_endpoint",
                    it.optJSONObject("attempting_endpoint")?.let { endpoint ->
                        fields(endpoint, setOf("host", "port"))
                    },
                )
                put(
                    "network",
                    it.optJSONObject("network")?.let { network ->
                        fields(network, setOf("ipv4", "ipv6", "dns_servers", "mtu"))
                    },
                )
            }
        }

    private fun gateFailure(value: Any?): Any? {
        if (value is String) {
            return value.takeIf {
                it in
                    setOf(
                        "transport",
                        "authentication",
                        "certificate",
                        "configuration",
                        "address_changed",
                        "protocol",
                        "cleanup",
                    )
            }
        }
        val proton = (value as? JSONObject)?.optJSONObject("proton") ?: return null
        val kind = proton.optString("kind")
        if (kind !in
            setOf(
                "authentication",
                "certificate",
                "restricted",
                "max_sessions",
                "key_reused",
                "policy",
                "server",
                "rate_limited",
                "api",
                "protocol",
                "transport",
                "reconnect",
            )
        ) {
            return null
        }

        fun number(
            name: String,
            maximum: Long,
        ): Long? {
            val raw = proton.opt(name)
            val number =
                if (raw is Int) {
                    raw.toLong()
                } else if (raw is Long) {
                    raw
                } else {
                    return null
                }
            return number.takeIf { it in 0..maximum }
        }
        val code = number("code", 0xffff_ffffL)
        val status = number("http_status", 599)?.takeIf { it >= 100 }
        if (!proton.isNull("code") && code == null) return null
        if (!proton.isNull("http_status") && status == null) return null
        return mapOf("proton" to mapOf("kind" to kind, "code" to code, "http_status" to status))
    }

    fun probes(raw: String): Map<String, Any?> {
        require(raw.length <= 65536)
        val source = JSONObject(raw)
        require(source.getString("probe_path") == "warp")
        val picking = source.has("picking")
        val probes = source.getJSONArray("probes")
        require(probes.length() <= (if (picking) 16 else 8))
        require(picking || raw.length <= 8192)
        val rows =
            List(probes.length()) { i ->
                val row = probes.getJSONObject(i)
                val id = row.getString("id")
                require(Regex("v1:[0-9a-f]{64}").matches(id))
                val ms = row.opt("latency_ms")
                require(ms == JSONObject.NULL || (ms is Int && ms in 1..3000))
                buildMap<String, Any?> {
                    put("id", id)
                    put("latency_ms", if (ms == JSONObject.NULL) null else ms)
                    if (picking) {
                        val node = row.getJSONObject("server")
                        require(node.getString("id") == id && ms is Int)
                        put("server", server(node))
                        val fraud = row.opt("fraud")
                        if (fraud is Int && fraud in 0..100) put("fraud", fraud)
                        val level = row.optString("level")
                        if (level in setOf("pristine", "clean", "neutral")) put("level", level)
                    }
                }
            }
        require(rows.map { it["id"] }.distinct().size == rows.size)
        return buildMap {
            put("probe_path", "warp")
            put("probes", rows)
            if (picking) put("picking", source.getBoolean("picking"))
        }
    }

    fun directory(raw: String): Map<String, Any?> {
        require(raw.length <= 512 * 1024)
        val source = JSONObject(raw)
        val servers = source.getJSONArray("servers")
        val countries = source.getJSONArray("countries")
        require(servers.length() <= 100 && countries.length() <= 676)
        return fields(
            source,
            setOf(
                "total",
                "source_server_count",
                "fetched_at_unix_ms",
                "source_url",
                "refresh_stage",
                "refresh_mode",
                "refresh_requested",
                "refresh_failures",
                "refresh_diagnostics",
                "cached",
                "favorite_count",
                "source_fetched_at",
            ),
        ).toMutableMap().apply {
            put("servers", List(servers.length()) { server(servers.getJSONObject(it)) })
            put(
                "countries",
                List(countries.length()) {
                    fields(countries.getJSONObject(it), setOf("country_code", "country_name", "server_count"))
                },
            )
            put("status", status(source.optJSONObject("status")))
            put("saved_server", source.optJSONObject("saved_server")?.let { server(it) })
            put(
                "node_progress",
                source.optJSONObject("node_progress")?.let {
                    fields(it, setOf("operation_id", "server_id", "config_sha256", "stage", "error"))
                },
            )
        }
    }

    private fun convert(value: Any?): Any? =
        when (value) {
            null, JSONObject.NULL -> null
            is JSONArray -> List(value.length()) { convert(value.opt(it)) }
            is String, is Number, is Boolean -> value
            else -> null
        }
}
