import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreFile = rootProject.file("key.properties")
val keystore = Properties().apply {
    if (keystoreFile.exists()) keystoreFile.inputStream().use { load(it) }
}

val torJniLibs = layout.buildDirectory.dir("tor/jniLibs").get().asFile

val platformAbis = mapOf("android-arm" to "armeabi-v7a", "android-arm64" to "arm64-v8a")
val targetAbis = (findProperty("target-platform") as String?)?.split(",")
    ?.map { platformAbis[it] ?: error("Unsupported target platform $it") }
    ?: platformAbis.values.toList()

android {
    namespace = "blue.bikeshed"
    // flutter_secure_storage 11 needs 37.
    compileSdk = maxOf(flutter.compileSdkVersion, 37)
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "blue.bikeshed"
        minSdk = flutter.minSdkVersion
        ndk { abiFilters += targetAbis }
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (keystoreFile.exists()) {
            create("release") {
                storeFile = file(keystore.getProperty("storeFile"))
                storePassword = keystore.getProperty("storePassword")
                keyAlias = keystore.getProperty("keyAlias")
                keyPassword = keystore.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            // Without android/key.properties a release is signed with the
            // machine's debug key, which cannot update a release-signed install.
            signingConfig = signingConfigs.findByName("release")
                ?: signingConfigs.getByName("debug")
        }
    }

    sourceSets.getByName("main").jniLibs.srcDir(torJniLibs)

    // F-Droid rejects the encrypted dependency list AGP signs into the APK.
    dependenciesInfo {
        includeInApk = false
        includeInBundle = false
    }

    // tor runs as its own process, so libtor.so must be unpacked on install.
    packaging { jniLibs { useLegacyPackaging = true } }
}

val buildTor by tasks.registering(Exec::class) {
    val source = rootProject.file("tor")
    val ndk = androidComponents.sdkComponents.ndkDirectory
    val minSdk = android.defaultConfig.minSdk!!
    val abis = android.defaultConfig.ndk.abiFilters.sorted()
    val work = layout.buildDirectory.dir("tor/work")

    inputs.file(source.resolve("build.sh"))
    inputs.property("sources", providers.exec {
        workingDir = source
        commandLine("git", "submodule", "status", ".")
    }.standardOutput.asText)
    inputs.property("ndk", android.ndkVersion)
    inputs.property("minSdk", minSdk)
    inputs.property("abis", abis)
    outputs.dir(torJniLibs)

    executable = source.resolve("build.sh").path
    argumentProviders.add(CommandLineArgumentProvider {
        listOf(ndk.get().asFile.path, "$minSdk", work.get().asFile.path, torJniLibs.path) + abis
    })
    doFirst { torJniLibs.deleteRecursively() }
}

tasks.named("preBuild") { dependsOn(buildTor) }

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // flutter_local_notifications fails the build without desugaring.
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
