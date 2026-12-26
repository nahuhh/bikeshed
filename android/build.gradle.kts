allprojects {
    repositories {
        google()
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

// flutter_zxing compiles zxing-cpp itself, for every ABI and with AGP's default
// NDK unless told otherwise. Hand it the app's ABIs and NDK so the build needs
// one NDK and half the native compile.
subprojects {
    plugins.withId("com.android.library") {
        val app = project(":app").extensions
            .getByType<com.android.build.api.dsl.ApplicationExtension>()
        extensions.configure<com.android.build.api.dsl.LibraryExtension> {
            ndkVersion = app.ndkVersion
            defaultConfig.ndk.abiFilters += app.defaultConfig.ndk.abiFilters
            // The build ID varies with the SDK's location, so F-Droid's APK would differ.
            defaultConfig.externalNativeBuild.cmake.arguments +=
                "-DCMAKE_SHARED_LINKER_FLAGS=-Wl,--build-id=none"
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
