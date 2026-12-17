package io.github.georgexie2333.usque

import java.io.File
import java.nio.file.Files
import java.nio.file.NoSuchFileException

/** Standalone JVM check of the real production directory helper; not a tunnel test. */
fun main() {
    val base = Files.createTempDirectory("psiphon-r11-check").toFile()
    var count = 0
    fun verify(name: String, block: () -> Unit) {
        block()
        count++
        println("PASS $name")
    }
    try {
        val root = File(base, "missing/nested-root")
        val child = File(root, "ca.psiphon.PsiphonTunnel.tunnel-core")
        verify("path-only baseline cannot create child directory") {
            check(!root.exists())
            val failed = try {
                Files.createDirectory(child.toPath())
                false
            } catch (_: NoSuchFileException) {
                true
            }
            check(failed)
        }
        verify("production helper creates missing parents and allows single-level mkdir") {
            check(preparePsiphonDataRoot(root))
            check(root.isDirectory)
            Files.createDirectory(child.toPath())
            check(child.isDirectory)
        }
        verify("existing datastore is preserved across repeated preparation") {
            val cached = File(child, "synthetic-cache").apply { writeText("keep") }
            repeat(3) { check(preparePsiphonDataRoot(root)) }
            check(cached.readText() == "keep")
        }
        verify("existing regular file is rejected without deletion") {
            val file = File(base, "occupied").apply { writeText("keep") }
            check(!preparePsiphonDataRoot(file))
            check(file.readText() == "keep")
        }
        verify("parent path occupied by regular file is rejected") {
            val parent = File(base, "parent-file").apply { writeText("keep") }
            check(!preparePsiphonDataRoot(File(parent, "root")))
            check(parent.readText() == "keep")
        }
        verify("failure codes and messages contain only fixed safe identifiers/text") {
            for (failure in PsiphonStartupFailure.values()) {
                check(Regex("PSIPHON_[A-Z_]+").matches(failure.code))
                check(failure.message.startsWith("psiphon: "))
                check(!failure.message.contains('/'))
            }
            check(PsiphonStartupFailure.DATA_ROOT.code == "PSIPHON_DATA_ROOT_FAILED")
        }
        println("R11_HOST_FILESYSTEM_CHECKS=$count")
    } finally {
        base.deleteRecursively()
    }
}
