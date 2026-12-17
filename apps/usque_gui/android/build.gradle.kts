import com.android.build.api.variant.LibraryAndroidComponentsExtension

allprojects {
    repositories {
        google()
        // M6-R9 Psiphon: vendored upstream AAR (ca.psiphon:psiphontunnel:2.0.43).
        // In-tree Maven repo so the build resolves it offline; the upstream
        // 44 MB ZIP is NOT in the tree (see apps/usque_gui/android/maven-repo).
        // Listed before mavenCentral so the vendored artifact always wins.
        maven { url = uri(rootProject.file("maven-repo")) }
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

subprojects {
    if (name == "jni") {
        pluginManager.withPlugin("com.android.library") {
            extensions.configure<LibraryAndroidComponentsExtension> {
                // The preferences JNI plugin inherits Flutter's older NDK by
                // default. Keep its native build on Usque's pinned toolchain.
                finalizeDsl {
                    it.ndkVersion = "29.0.14206865"
                    it.externalNativeBuild.cmake.version = "3.22.1"
                }
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
