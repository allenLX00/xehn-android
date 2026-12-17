package io.github.georgexie2333.usque

import java.io.File

/** Fixed, non-sensitive failure codes shared by cold start and live reconfigure. */
enum class PsiphonStartupFailure(val code: String, val message: String) {
    ALREADY_RUNNING("PSIPHON_START_FAILED", "psiphon: already running; stop first"),
    CONFIG_MISSING("PSIPHON_CONFIG_MISSING", "psiphon: client config asset is missing or unreadable"),
    CONFIG_INVALID("PSIPHON_CONFIG_INVALID", "psiphon: invalid config or region"),
    DATA_ROOT("PSIPHON_DATA_ROOT_FAILED", "psiphon: could not prepare the private data directory"),
    LIBRARY("PSIPHON_LIBRARY_FAILED", "psiphon: could not load or create the tunnel library"),
    START("PSIPHON_START_FAILED", "psiphon: tunnel library start failed"),
    SOCKS_PORT("PSIPHON_SOCKS_FAILED", "psiphon: could not allocate or bind a local SOCKS port"),
    SOCKS_TIMEOUT("PSIPHON_SOCKS_TIMEOUT", "psiphon: SOCKS proxy did not become ready"),
    TUNNEL_TIMEOUT("PSIPHON_TUNNEL_TIMEOUT", "psiphon: tunnel did not establish before the deadline"),
    NETWORK_WAIT("PSIPHON_NETWORK_WAIT", "psiphon: tunnel still waiting for network connectivity"),
    SOCKET_PROTECTION("PSIPHON_SOCKET_PROTECTION_FAILED", "psiphon: socket protection failed during startup"),
    INTERRUPTED("PSIPHON_START_INTERRUPTED", "psiphon: tunnel startup interrupted"),
}

/**
 * The Android wrapper only creates its default directory if DataRootDirectory
 * is absent. Go Config.Commit creates a child with os.Mkdir, not MkdirAll.
 * Because our renderer explicitly supplies the root, prepare it before start.
 * Never delete an existing path or the user's server-list/datastore cache.
 */
internal fun preparePsiphonDataRoot(directory: File): Boolean =
    try {
        if (!directory.isDirectory) directory.mkdirs()
        directory.isDirectory && directory.canWrite()
    } catch (_: SecurityException) {
        false
    }
