package io.github.georgexie2333.usque

import java.io.File
import org.json.JSONArray
import org.json.JSONObject

/**
 * M6-R9 Psiphon: egress-region discovery, cache and guard.
 *
 * There is no pre-connect region-enumeration API. Regions arrive from two
 * sources, mirroring the Windows client (psiphon.go):
 * 1. the AvailableEgressRegions notice, delivered after a tunnel start once
 *    the server list is known;
 * 2. a scan of the library's own datastore (psiphon.boltdb), because the
 *    notice fires before the server list finishes downloading and arrives
 *    empty in current builds.
 *
 * The cache lives in an app-private file so the region picker shows the
 * latest known set even before the first connect of a session.
 */
object PsiphonRegions {
    const val CACHE_FILE_NAME = "psiphon-regions.json"

    /**
     * Shown before any region has ever been discovered. Sorted, uppercase,
     * ISO 3166-1 alpha-2. (Same 12-country set the Windows client uses.)
     */
    val fallbackRegions: List<String> =
        listOf("AU", "CA", "DE", "FR", "GB", "HK", "IN", "JP", "KR", "NL", "SG", "US")

    private val regionPattern = Regex("^[A-Za-z]{2}$")

    /**
     * Matches the plaintext region fields inside Psiphon's bolt datastore:
     * server entries are stored as JSON values ("region":"US"). Same regex
     * as the Windows client.
     */
    private val dataStoreRegionPattern = Regex("\"region\"\\s*:\\s*\"([A-Za-z]{2})\"")

    /**
     * Normalises one region: trim, upper-case. "" means automatic (Psiphon's
     * own default). Throws IllegalArgumentException on anything else, so a
     * bad saved value fails closed instead of being sent to the library.
     */
    fun normalizeRegion(region: String): String {
        val normalized = region.trim().uppercase()
        if (normalized.isEmpty()) return ""
        require(regionPattern.matches(normalized)) {
            "psiphon: region must be an ISO 3166-1 alpha-2 code, got \"$region\""
        }
        return normalized
    }

    /** Lenient list normalisation: trim, upper-case, 2-letter, dedupe, sort. */
    fun normalizeRegions(regions: Iterable<String>): List<String> {
        val seen = LinkedHashSet<String>()
        for (raw in regions) {
            val normalized = raw.trim().uppercase()
            if (regionPattern.matches(normalized)) {
                seen.add(normalized)
            }
        }
        return seen.sorted()
    }

    /** Cached regions, or the fallback set when nothing has been discovered yet. */
    fun effectiveRegions(cached: List<String>): List<String> =
        cached.ifEmpty { fallbackRegions }

    data class GuardedRegion(val region: String, val dropped: Boolean)

    /**
     * Drops a saved region the latest server list no longer offers:
     * Psiphon would silently ignore it anyway, so fall back to automatic.
     * An empty cache (first run / offline) never overrides the pick.
     */
    fun guardRegion(
        savedRegion: String,
        cachedRegions: List<String>,
    ): GuardedRegion {
        val region = normalizeRegion(savedRegion)
        if (region.isEmpty()) return GuardedRegion("", false)
        if (cachedRegions.isEmpty()) return GuardedRegion(region, false)
        if (cachedRegions.contains(region)) return GuardedRegion(region, false)
        return GuardedRegion("", true)
    }

    /** Extracts regions from raw datastore bytes (best effort, never throws). */
    fun regionsFromDataStoreBytes(bytes: ByteArray): List<String> {
        val text = String(bytes, Charsets.UTF_8)
        return normalizeRegions(
            dataStoreRegionPattern.findAll(text).map { it.groupValues[1] }.toList(),
        )
    }
}

/**
 * App-private cache file for the discovered egress regions. Writes are
 * atomic (tmp file + rename) and skipped when the set is unchanged, so the
 * recorded timestamp stays "when the set last changed". All methods are
 * best effort: a missing or unreadable file simply yields an empty list.
 */
class PsiphonRegionStore(private val cacheFile: File) {
    fun load(): List<String> {
        val bytes =
            try {
                if (!cacheFile.isFile) return emptyList()
                cacheFile.readBytes()
            } catch (_: Exception) {
                return emptyList()
            }
        return try {
            val regions = JSONObject(String(bytes, Charsets.UTF_8)).optJSONArray("regions")
                ?: return emptyList()
            val raw = ArrayList<String>(regions.length())
            for (i in 0 until regions.length()) {
                raw.add(regions.optString(i, ""))
            }
            PsiphonRegions.normalizeRegions(raw)
        } catch (_: Exception) {
            emptyList()
        }
    }

    /**
     * Saves the normalised set. Returns true only when the file was
     * actually replaced. Empty input never writes; an unchanged set keeps
     * the old file.
     */
    fun save(regions: List<String>): Boolean {
        val normalized = PsiphonRegions.normalizeRegions(regions)
        if (normalized.isEmpty()) return false
        if (load() == normalized) return false
        val payload =
            JSONObject()
                .put("at", java.time.Instant.now().toString())
                .put("regions", JSONArray(normalized))
                .toString(2)
        val tmp = File(cacheFile.parentFile, cacheFile.name + ".tmp")
        return try {
            cacheFile.parentFile?.mkdirs()
            tmp.writeText(payload, Charsets.UTF_8)
            if (!tmp.renameTo(cacheFile)) {
                tmp.delete()
                false
            } else {
                true
            }
        } catch (_: Exception) {
            try {
                tmp.delete()
            } catch (_: Exception) {
                // Best effort only.
            }
            false
        }
    }

    /**
     * Rebuilds the region cache from the library's own server-list
     * datastore under [dataRootDirectory]. Mirrors the Windows glob
     * `<dataDir>/asterisk/datastore/psiphon.boltdb`, plus the direct
     * `<dataDir>/datastore/psiphon.boltdb` layout in case the library's
     * Android datastore has no extra level. A locked or absent file simply
     * keeps the previous cache. Returns the saved regions, or empty when
     * nothing was found.
     */
    fun refreshFromDataStore(dataRootDirectory: File): List<String> {
        if (!dataRootDirectory.isDirectory) return emptyList()
        val candidates = ArrayList<File>()
        dataRootDirectory.listFiles()?.forEach { child ->
            if (child.isDirectory) {
                val nested = File(child, "datastore/psiphon.boltdb")
                if (nested.isFile) candidates.add(nested)
            }
        }
        val direct = File(dataRootDirectory, "datastore/psiphon.boltdb")
        if (direct.isFile) candidates.add(direct)
        val found = ArrayList<String>()
        for (file in candidates) {
            try {
                found.addAll(PsiphonRegions.regionsFromDataStoreBytes(file.readBytes()))
            } catch (_: Exception) {
                // Best effort: a locked datastore keeps the previous cache.
            }
        }
        val normalized = PsiphonRegions.normalizeRegions(found)
        if (normalized.isEmpty()) return emptyList()
        save(normalized)
        return normalized
    }
}
