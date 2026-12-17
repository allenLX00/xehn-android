package io.github.georgexie2333.usque

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * M6-R9 Psiphon regions. The notice and datastore shapes mirror the
 * Windows client's psiphon_regions_test.go, including the exact messy
 * payload the Windows test uses.
 */
class PsiphonRegionsTest {
    @Test
    fun noticePayloadIsNormalised() {
        // Same payload shape as the Windows regions test:
        // {"regions":["us"," JP ","DE","us","x","JP"]}
        val regions = PsiphonRegions.normalizeRegions(listOf("us", " JP ", "DE", "us", "x", "JP"))
        assertEquals(listOf("DE", "JP", "US"), regions)
    }

    @Test
    fun malformedEntriesAreDropped() {
        assertEquals(
            listOf("JP"),
            PsiphonRegions.normalizeRegions(listOf("", "JPN", "J1", "12", "jp")),
        )
    }

    @Test
    fun singleRegionIsNormalisedOrRejected() {
        assertEquals("JP", PsiphonRegions.normalizeRegion("jp"))
        assertEquals("", PsiphonRegions.normalizeRegion("  "))
        assertEquals("DE", PsiphonRegions.normalizeRegion(" de "))
        try {
            PsiphonRegions.normalizeRegion("JPN")
            throw AssertionError("expected IllegalArgumentException for JPN")
        } catch (_: IllegalArgumentException) {
            // Expected.
        }
    }

    @Test
    fun fallbackIsUsedBeforeAnyDiscovery() {
        assertEquals(
            listOf("AU", "CA", "DE", "FR", "GB", "HK", "IN", "JP", "KR", "NL", "SG", "US"),
            PsiphonRegions.effectiveRegions(emptyList()),
        )
        assertEquals(
            listOf("JP", "US"),
            PsiphonRegions.effectiveRegions(listOf("JP", "US")),
        )
    }

    @Test
    fun guardKeepsAPickWhenTheCacheIsEmpty() {
        val guarded = PsiphonRegions.guardRegion("jp", emptyList())
        assertEquals("JP", guarded.region)
        assertFalse(guarded.dropped)
    }

    @Test
    fun guardKeepsAListedRegion() {
        val guarded = PsiphonRegions.guardRegion("de", listOf("DE", "JP", "US"))
        assertEquals("DE", guarded.region)
        assertFalse(guarded.dropped)
    }

    @Test
    fun guardDropsAnUnlistedRegion() {
        val guarded = PsiphonRegions.guardRegion("JP", listOf("DE", "FR", "US"))
        assertEquals("", guarded.region)
        assertTrue(guarded.dropped)
    }

    @Test
    fun guardLeavesAutomaticAlone() {
        val guarded = PsiphonRegions.guardRegion("", listOf("DE", "JP"))
        assertEquals("", guarded.region)
        assertFalse(guarded.dropped)
    }

    @Test
    fun datastoreBytesYieldRegions() {
        // Same shape as the Windows datastore test: a bolt blob holding
        // server entries as JSON values with "region" fields.
        val blob =
            ("{\"serverEntry\":{\"region\":\"JP\"}} noise " +
                "{\"region\" : \"us\"} {\"region\":\"DE\"} {\"region\":\"JPN\"}").toByteArray(Charsets.UTF_8)
        assertEquals(
            listOf("DE", "JP", "US"),
            PsiphonRegions.regionsFromDataStoreBytes(blob),
        )
    }

    @Test
    fun storeRoundTripsAndSkipsUnchangedWrites() {
        val dir = createTempDir("psiphon-regions")
        val store = PsiphonRegionStore(File(dir, PsiphonRegions.CACHE_FILE_NAME))
        assertEquals(emptyList<String>(), store.load())
        assertTrue(store.save(listOf("us", "JP", "de")))
        assertEquals(listOf("DE", "JP", "US"), store.load())
        assertFalse(store.save(listOf("US", "JP", "DE")))
        assertFalse(File(dir, PsiphonRegions.CACHE_FILE_NAME + ".tmp").exists())
    }

    @Test
    fun storeIgnoresMalformedFiles() {
        val dir = createTempDir("psiphon-regions-bad")
        val file = File(dir, PsiphonRegions.CACHE_FILE_NAME)
        file.writeText("{not json", Charsets.UTF_8)
        assertEquals(emptyList<String>(), PsiphonRegionStore(file).load())
        assertFalse(PsiphonRegionStore(file).save(emptyList()))
    }

    @Test
    fun refreshFromDataStoreScansTheBoltdb() {
        val dataRoot = createTempDir("psiphon-datastore")
        val nested = File(dataRoot, "network-1/datastore")
        nested.mkdirs()
        File(nested, "psiphon.boltdb").writeText(
            "{\"region\":\"JP\"} {\"region\":\"KR\"}",
            Charsets.UTF_8,
        )
        val store = PsiphonRegionStore(File(dataRoot, PsiphonRegions.CACHE_FILE_NAME))
        assertEquals(listOf("JP", "KR"), store.refreshFromDataStore(dataRoot))
        assertEquals(listOf("JP", "KR"), store.load())
    }

    @Test
    fun refreshFromDataStoreKeepsTheCacheWhenAbsent() {
        val dataRoot = createTempDir("psiphon-datastore-empty")
        val store = PsiphonRegionStore(File(dataRoot, PsiphonRegions.CACHE_FILE_NAME))
        assertTrue(store.save(listOf("JP", "US")))
        assertEquals(emptyList<String>(), store.refreshFromDataStore(dataRoot))
        assertEquals(listOf("JP", "US"), store.load())
    }

    private fun createTempDir(prefix: String): File {
        val dir = File(System.getProperty("java.io.tmpdir"), "$prefix-${System.nanoTime()}")
        dir.mkdirs()
        return dir
    }
}
